package relay

import (
	"crypto/sha256"
	"encoding/hex"
	"io"
	"net/http"
	"os"
	p "qi/sync/protocol"
	"strconv"
	"strings"
	"sync"
	"time"
)

var buffers = sync.Pool{New: func() any { return new([64 << 10]byte) }}

type stream struct {
	sync.Mutex
	file            *os.File
	control         *http.ResponseController
	upload, stopped bool
	idle            time.Duration
}

func (x *stream) deadline(at time.Time) {
	if x.upload {
		x.control.SetReadDeadline(at)
		if at.After(time.Now()) {
			x.control.SetWriteDeadline(at)
		}
	} else {
		x.control.SetWriteDeadline(at)
	}
}
func (x *stream) progress() bool {
	x.Lock()
	defer x.Unlock()
	if x.stopped {
		return false
	}
	x.deadline(time.Now().Add(x.idle))
	return true
}
func (d *directory) stop(t *task) {
	x := t.stream
	if x == nil {
		return
	}
	x.Lock()
	defer x.Unlock()
	x.stopped = true
	x.deadline(time.Now().Add(-time.Second))
	x.file.Close()
	d.release(t)
}
func (d *directory) release(t *task) {
	t.stream = nil
	d.streams--
	q := &d.s.quota
	q.Lock()
	q.streams--
	q.Unlock()
}
func batch(r *http.Request, t *task) (int, int) {
	if r.ContentLength < 0 || r.ContentLength == 0 && r.Header.Get("Content-Length") == "" {
		return 0, 411
	}
	if r.ContentLength > p.BatchBytes {
		return 0, 413
	}
	if len(r.Header.Values("Content-Type")) != 1 || r.Header.Get("Content-Type") != "application/octet-stream" || len(r.Header.Values("Content-Encoding")) != 0 {
		return 0, 415
	}
	raw, ok := strings.CutPrefix(r.URL.RawQuery, "startChunk=")
	start, err := strconv.ParseUint(raw, 10, 53)
	if !ok || err != nil || strconv.FormatUint(start, 10) != raw {
		return 0, 400
	}
	if start != uint64(t.Next) || start >= uint64(t.Count) {
		return 0, 409
	}
	var n int64
	for i := t.Next; i < t.Count && i < t.Next+8; i++ {
		n += int64(p.PlainLen(t.Size, i) + 16)
		if n == r.ContentLength {
			return i + 1, 0
		}
		if n > r.ContentLength {
			return 0, 400
		}
	}
	return 0, 409
}

// Called with the directory locked. Only the file handle and immutable
// lengths leave the lock. A terminal transition may revoke this handle.
func (d *directory) transfer(w http.ResponseWriter, r *http.Request, t *task, upload bool) (int, any) {
	if upload != (t.State == "uploading") {
		return 409, nil
	}
	var next, status int
	if upload {
		next, status = batch(r, t)
		if status == 409 {
			return 409, map[string]any{"nextChunk": t.Next, "error": "chunk_conflict"}
		}
		if status != 0 {
			return status, nil
		}
		if status = d.reserve(0); status != 0 {
			return status, nil
		}
	}
	q := &d.s.quota
	l := d.s.limits
	q.Lock()
	if t.stream != nil || d.streams >= l.GroupStreams || q.streams >= l.TotalStreams {
		q.Unlock()
		return 429, nil
	}
	d.streams++
	q.streams++
	q.Unlock()
	path := d.path("transfers", t.ID, "payload.bin")
	if !d.dirs(false, "transfers", t.ID) || !regular(path) {
		d.release(t)
		return 500, nil
	}
	flags := os.O_RDONLY
	if upload {
		flags = os.O_RDWR
	}
	f, err := os.OpenFile(path, flags, 0)
	if err != nil {
		d.release(t)
		return 500, nil
	}
	offset := t.offset()
	if st, e := f.Stat(); e != nil || st.Size() != offset {
		f.Close()
		d.release(t)
		return 500, nil
	}
	x := &stream{file: f, control: http.NewResponseController(w), upload: upload, idle: l.StreamIdle}
	t.stream = x
	var h batchHash
	func() {
		d.Unlock()
		defer d.Lock()
		buf := buffers.Get().(*[64 << 10]byte)
		defer buffers.Put(buf)
		if upload {
			h, status = x.writeBatch(r, offset, buf[:])
		} else {
			x.download(w, offset, buf[:])
		}
	}()
	if t.stream != x {
		if upload {
			return 410, nil
		}
		return 0, nil
	}
	x.deadline(time.Time{})
	defer d.release(t)
	defer f.Close()
	if !upload {
		return 0, nil
	}
	if status == 0 && (!d.validLocked() || t.Expires <= time.Now().UnixMilli() || r.Context().Err() != nil) {
		status = 410
	}
	if status == 0 {
		v := t.record
		body := *v.Payload
		body.Next = next
		v.Payload = &body
		v.Hashes = append(v.Hashes, h)
		if d.persist(v) {
			d.account(0, -h.Length)
			t.record = v
			return 200, map[string]int{"nextChunk": next}
		}
		status = 500
	}
	if f.Truncate(offset) != nil || f.Sync() != nil {
		return 500, nil
	}
	return status, nil
}
func (x *stream) writeBatch(r *http.Request, offset int64, buf []byte) (batchHash, int) {
	var b batchHash
	h := sha256.New()
	for b.Length < r.ContentLength {
		if !x.progress() {
			return b, 410
		}
		n, err := r.Body.Read(buf[:min(int64(len(buf)), r.ContentLength-b.Length)])
		if n > 0 {
			if _, e := x.file.WriteAt(buf[:n], offset+b.Length); e != nil {
				return b, 500
			}
			h.Write(buf[:n])
			b.Length += int64(n)
		}
		if err != nil {
			if err == io.EOF && b.Length == r.ContentLength {
				break
			}
			return b, 400
		}
		if n == 0 {
			return b, 400
		}
	}
	if !x.progress() {
		return b, 410
	}
	if n, e := r.Body.Read(buf[:1]); n != 0 || e != io.EOF {
		return b, 400
	}
	if x.file.Sync() != nil {
		return b, 500
	}
	b.Digest = hex.EncodeToString(h.Sum(nil))
	return b, 0
}
func (x *stream) download(w http.ResponseWriter, size int64, buf []byte) {
	w.Header().Set("Content-Type", "application/octet-stream")
	w.Header().Set("Content-Length", strconv.FormatInt(size, 10))
	w.WriteHeader(200)
	for size > 0 && x.progress() {
		n, err := x.file.Read(buf[:min(size, int64(len(buf)))])
		if err != nil || n == 0 {
			return
		}
		if _, err = w.Write(buf[:n]); err != nil {
			return
		}
		size -= int64(n)
	}
}
