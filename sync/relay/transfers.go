package relay

import (
	"crypto/sha256"
	"encoding/hex"
	"io"
	"os"
	"path/filepath"
	p "qi/sync/protocol"
	"runtime"
	"sort"
	"time"
)

type batchHash struct {
	Length int64  `json:"length"`
	Digest string `json:"digest"`
}
type record struct {
	p.Transfer
	Hashes []batchHash `json:"hashes,omitempty"`
	Intent string      `json:"intent,omitempty"`
}
type task struct {
	record
	timer  *time.Timer
	stream *stream
}

func (t *task) offset() int64  { return min(t.CipherSize, int64(t.Next)*(p.ChunkSize+16)) }
func (t *task) pending() int64 { return t.CipherSize - t.offset() }
func (d *directory) account(reserved, pending int64) {
	q := &d.s.quota
	q.Lock()
	defer q.Unlock()
	d.reserved += reserved
	q.reserved += reserved
	q.pending += pending
}

// Shared byte or pending-disk pressure can be relieved by retiring deleted
// groups. Dispatch retries once outside both the budget and directory locks.
const retryQuota = -1

func (d *directory) reserve(n int64) int {
	q := &d.s.quota
	q.Lock()
	defer q.Unlock()
	l := d.s.limits
	if n > 0 && n > l.GroupBytes-d.reserved {
		return 507
	}
	if n > 0 && n > l.TotalBytes-q.reserved {
		return retryQuota
	}
	free, err := freeBytes(d.root)
	if err != nil {
		return 500
	}
	if free-q.pending-n < l.ReserveBytes {
		return retryQuota
	}
	d.reserved += n
	q.reserved += n
	q.pending += n
	return 0
}
func (d *directory) persist(r record) bool { return d.save(r, "meta.json", "transfers", r.ID) }
func (d *directory) schedule(t *task, retry bool) {
	if t.timer != nil {
		t.timer.Stop()
	}
	delay := time.Until(time.UnixMilli(t.Expires))
	if retry {
		delay = time.Second
	}
	t.timer = time.AfterFunc(delay, func() {
		d.Lock()
		defer d.unlockAndRetireIfMissing()
		if !d.closed && d.tasks[t.ID] == t {
			d.expire(t)
		}
	})
}
func (d *directory) expire(t *task) bool {
	if t.Intent != "" {
		return d.finish(t, t.Intent)
	}
	if t.Expires > time.Now().UnixMilli() {
		return true
	}
	if t.Payload != nil {
		return d.finish(t, "expired")
	}
	if !d.dirs(false, "transfers") || os.RemoveAll(d.path("transfers", t.ID)) != nil {
		d.schedule(t, true)
		return false
	}
	delete(d.tasks, t.ID)
	t.timer.Stop()
	return true
}
func (d *directory) finish(t *task, state string) bool {
	if t.Intent == "" {
		r := t.record
		r.Intent = state
		if !d.persist(r) {
			if state == "expired" {
				d.stop(t)
			}
			d.schedule(t, true)
			return false
		}
		t.record = r
	}
	d.stop(t)
	if !d.dirs(false, "transfers", t.ID) {
		d.schedule(t, true)
		return false
	}
	dir := d.path("transfers", t.ID)
	entries, err := os.ReadDir(dir)
	if err != nil {
		d.schedule(t, true)
		return false
	}
	for _, item := range entries {
		if item.Name() != "meta.json" && os.RemoveAll(filepath.Join(dir, item.Name())) != nil {
			d.schedule(t, true)
			return false
		}
	}
	now := time.Now().UnixMilli()
	v := t.Transfer
	v.Payload = nil
	v.State = state
	v.Finished = &now
	v.Expires = now + (24 * time.Hour).Milliseconds()
	r := record{Transfer: v}
	if !d.persist(r) {
		d.schedule(t, true)
		return false
	}
	d.account(-t.CipherSize, -t.pending())
	t.record = r
	d.schedule(t, false)
	switch {
	case state == "received":
		d.notify("file-received", t.ID, t.From)
	case t.Committed == nil:
		d.notify("file-cancelled", t.ID, t.From)
	default:
		d.notify("file-cancelled", t.ID, t.From, t.To)
	}
	return true
}
func (d *directory) create(c p.Create, id string) (int, any) {
	if c.Size > p.MaxFileBytes {
		return 413, nil
	}
	if !c.Valid() {
		return 400, nil
	}
	if c.From != id {
		return 403, nil
	}
	if t := d.tasks[c.ID]; t != nil {
		if t.From != id {
			return 409, nil
		}
		if t.Payload == nil {
			return 410, nil
		}
		if t.Create() != c {
			return 409, nil
		}
		return 200, t.Transfer
	}
	if d.devices[id].ID == "" || d.devices[c.To].ID == "" {
		return 404, nil
	}
	if len(d.tasks) >= d.s.limits.Transfers {
		return 429, nil
	}
	if status := d.reserve(c.CipherSize); status != 0 {
		return status, nil
	}
	ok := false
	defer func() {
		if !ok {
			d.account(-c.CipherSize, -c.CipherSize)
		}
	}()
	if !d.dirs(true, "transfers") {
		return 500, nil
	}
	dir := d.path("transfers", c.ID)
	if os.Mkdir(dir, 0700) != nil {
		return 500, nil
	}
	defer func() {
		if !ok && d.dirs(false, "transfers") {
			os.RemoveAll(dir)
		}
	}()
	f, err := os.OpenFile(filepath.Join(dir, "payload.bin"), os.O_CREATE|os.O_EXCL|os.O_WRONLY, 0600)
	if err != nil || f.Close() != nil {
		return 500, nil
	}
	now := time.Now().UnixMilli()
	v := p.Transfer{Route: c.Route, Payload: &p.Payload{Size: c.Size, Count: c.Count, CipherSize: c.CipherSize, EnvelopeCipher: c.EnvelopeCipher}, State: "uploading", Created: now, Expires: now + (30 * time.Minute).Milliseconds()}
	t := &task{record: record{Transfer: v}}
	if !d.persist(t.record) {
		return 500, nil
	}
	ok = true
	d.tasks[c.ID] = t
	d.schedule(t, false)
	return 201, v
}
func (d *directory) commit(t *task) (int, any) {
	if t.Payload == nil {
		return 410, nil
	}
	if t.State == "ready" {
		return 200, t.Transfer
	}
	if t.Next != t.Count || t.stream != nil {
		return 409, nil
	}
	path := d.path("transfers", t.ID, "payload.bin")
	if !d.dirs(false, "transfers", t.ID) || !regular(path) {
		return 409, nil
	}
	f, err := os.OpenFile(path, os.O_RDWR, 0)
	if err != nil {
		return 500, nil
	}
	defer f.Close()
	if st, e := f.Stat(); e != nil || st.Size() != t.CipherSize {
		return 409, nil
	}
	if f.Sync() != nil {
		return 500, nil
	}
	now := time.Now().UnixMilli()
	r := t.record
	r.Committed = &now
	r.State = "ready"
	r.Expires = now + d.s.limits.TTL.Milliseconds()
	if !d.persist(r) {
		return 500, nil
	}
	t.record = r
	d.schedule(t, false)
	d.notify("file-ready", t.ID, t.To)
	return 200, t.Transfer
}
func (d *directory) list(id string) p.Transfers {
	v := p.Transfers{Inbox: []p.Transfer{}, Sent: []p.Transfer{}}
	for _, t := range d.tasks {
		if t.Intent != "" || t.Expires <= time.Now().UnixMilli() {
			continue
		}
		if id == t.From {
			v.Sent = append(v.Sent, t.Transfer)
		}
		if id == t.To && t.Committed != nil {
			v.Inbox = append(v.Inbox, t.Transfer)
		}
	}
	for _, rows := range [][]p.Transfer{v.Inbox, v.Sent} {
		sort.Slice(rows, func(i, j int) bool {
			a, b := rows[i], rows[j]
			return a.Created > b.Created || a.Created == b.Created && a.ID < b.ID
		})
	}
	return v
}

func loadRecord(path string, v any) bool {
	st, err := os.Lstat(path)
	if err != nil || !st.Mode().IsRegular() || st.Size() > 65536 {
		return false
	}
	b, err := os.ReadFile(path)
	return err == nil && p.DecodeJSON(b, v) == nil
}
func (s *Server) openDirectory(root string) *directory {
	st, _ := os.Lstat(root)
	d := &directory{s: s, root: root, identity: st, devices: map[string]device{}, peers: newPeers(), tasks: map[string]*task{}}
	d.Lock()
	defer d.Unlock()
	// Keep the old inode allocated until the group is retired. Immediate
	// delete/recreate of the same verifier must invalidate existing requests.
	if runtime.GOOS != "windows" && d.same() {
		d.pin, _ = os.Open(root)
	}
	if d.dirs(false, "devices") {
		entries, _ := os.ReadDir(d.path("devices"))
		for _, item := range entries {
			path := d.path("devices", item.Name())
			var v device
			if loadRecord(path, &v) && p.DeviceID.MatchString(v.ID) && v.name() == item.Name() && p.ValidCipher(v.Cipher) {
				d.devices[v.ID] = v
			} else {
				os.RemoveAll(path)
			}
		}
	}
	if !d.dirs(false, "transfers") {
		return d
	}
	entries, _ := os.ReadDir(d.path("transfers"))
	for _, item := range entries {
		dir := d.path("transfers", item.Name())
		t := new(task)
		if !item.IsDir() || !p.TransferID.MatchString(item.Name()) || !loadRecord(filepath.Join(dir, "meta.json"), &t.record) || item.Name() != t.ID || !t.Route.Valid() || !recoverTask(t, dir) {
			os.RemoveAll(dir)
			continue
		}
		d.tasks[t.ID] = t
		if t.Payload != nil {
			d.account(t.CipherSize, t.pending())
		}
		d.schedule(t, false)
		d.expire(t)
	}
	return d
}
func recoverTask(t *task, dir string) bool {
	entries, err := os.ReadDir(dir)
	if err != nil {
		return false
	}
	for _, e := range entries {
		if e.Name() != "meta.json" && (e.Name() != "payload.bin" || t.Payload == nil) {
			os.RemoveAll(filepath.Join(dir, e.Name()))
		}
	}
	if t.Payload == nil {
		return t.Finished != nil && (t.State == "received" || t.State == "rejected" || t.State == "expired" || t.State == "cancelled")
	}
	if !t.Create().Valid() || t.Next < 0 || t.Next > t.Count || t.Finished != nil {
		return false
	}
	if t.Intent != "" {
		return t.Intent == "received" || t.Intent == "cancelled" || t.Intent == "expired" || t.Intent == "rejected"
	}
	if t.State != "uploading" && t.State != "ready" || t.State == "ready" && (t.Next != t.Count || t.Committed == nil) || t.State == "uploading" && t.Committed != nil {
		return false
	}
	path := filepath.Join(dir, "payload.bin")
	if !regular(path) {
		return false
	}
	f, err := os.OpenFile(path, os.O_RDWR, 0)
	if err != nil {
		return false
	}
	defer f.Close()
	st, err := f.Stat()
	if err != nil || st.Size() < t.offset() {
		return false
	}
	if st.Size() > t.offset() && (t.State != "uploading" || f.Truncate(t.offset()) != nil) {
		return false
	}
	var total int64
	for _, b := range t.Hashes {
		h := sha256.New()
		if b.Length <= 0 || b.Length > p.BatchBytes {
			return false
		}
		if _, err := io.CopyN(h, f, b.Length); err != nil || hex.EncodeToString(h.Sum(nil)) != b.Digest {
			return false
		}
		total += b.Length
	}
	return total == t.offset()
}
