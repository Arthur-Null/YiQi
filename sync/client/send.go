package client

import (
	"context"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	p "qi/sync/protocol"
	"time"
)

type Progress func(id string, bytes, total int64)

type contextReader struct {
	ctx context.Context
	r   io.Reader
}

func (c contextReader) Read(buf []byte) (int, error) {
	if err := c.ctx.Err(); err != nil {
		return 0, err
	}
	return c.r.Read(buf)
}

// Send snapshots a regular file before reserving space. The returned ID can
// be used to reconcile an ambiguous response or cancel a pending delivery.
func (a *AirDrop) Send(ctx context.Context, to, path string, progress Progress) (string, error) {
	before, err := os.Lstat(path)
	if err != nil {
		return "", err
	}
	if !before.Mode().IsRegular() || reparse(before) {
		return "", errors.New("一次只能发送一个文件")
	}
	if before.Size() > p.MaxFileBytes {
		return "", ErrTooLarge
	}
	if to == a.id || !p.DeviceID.MatchString(to) {
		return "", p.ErrInvalid
	}
	peers, err := a.Devices(ctx)
	if err != nil {
		return "", err
	}
	valid := false
	for _, peer := range peers {
		if peer.DeviceID == to && peer.Profile != nil {
			valid = true
		}
	}
	if !valid {
		return "", p.ErrInvalid
	}
	src, err := os.Open(path)
	if err != nil {
		return "", err
	}
	defer src.Close()
	if opened, e := src.Stat(); e != nil || !os.SameFile(before, opened) {
		return "", p.ErrInvalid
	}
	f, err := os.CreateTemp("", ".yiqi-send-*")
	if err != nil {
		return "", err
	}
	defer os.Remove(f.Name())
	defer f.Close()
	buf := make([]byte, p.ChunkSize+16)
	h := sha256.New()
	size, err := io.CopyBuffer(io.MultiWriter(f, h), io.LimitReader(contextReader{ctx, src}, p.MaxFileBytes+1), buf[:p.ChunkSize])
	if err != nil {
		return "", err
	}
	if size > p.MaxFileBytes {
		return "", ErrTooLarge
	}
	after, err := os.Lstat(path)
	if err != nil || !os.SameFile(before, after) || !before.ModTime().Equal(after.ModTime()) || size != before.Size() {
		return "", errors.New("源文件已更改，请重新发送")
	}
	var raw [56]byte
	if _, err = rand.Read(raw[:]); err != nil {
		return "", err
	}
	route := p.Route{ID: hex.EncodeToString(raw[:16]), From: a.id, To: to}
	e := p.Envelope{FileName: filepath.Base(path), MIME: "application/octet-stream", Size: size, SHA256: hex.EncodeToString(h.Sum(nil)), ChunkSize: p.ChunkSize, Count: p.Chunks(size), Prefix: base64.StdEncoding.EncodeToString(raw[16:24]), FileKey: base64.StdEncoding.EncodeToString(raw[24:])}
	create, err := a.key.SealEnvelope(route, e)
	if err != nil {
		return "", err
	}
	blocks, err := p.NewBlocks(route, e)
	if err != nil {
		return "", err
	}
	var row p.Transfer
	const root = "/v1/transfers"
	url := root + "/" + route.ID
	if progress != nil {
		progress(route.ID, 0, size)
	}
	for attempt := 0; ; {
		switch {
		case row.ID == "":
			err = a.json(ctx, "POST", root, create, &row)
		case row.Payload == nil:
			if row.State == "received" {
				return route.ID, nil
			}
			return route.ID, p.ErrInvalid
		case row.Create() != create || row.Next < 0 || row.Next > e.Count:
			return route.ID, p.ErrInvalid
		case row.State == "ready":
			return route.ID, nil
		case row.State != "uploading":
			return route.ID, p.ErrInvalid
		case row.Next == e.Count:
			var committed p.Transfer
			err = a.json(ctx, "POST", url+"/commit", nil, &committed)
			if err == nil {
				if committed.Payload == nil || committed.Create() != create || committed.Next != e.Count || committed.Committed == nil || committed.State != "ready" {
					return route.ID, p.ErrInvalid
				}
				return route.ID, nil
			}
		default:
			var next int
			next, err = a.upload(ctx, url, f, buf, blocks, size, row.Next)
			if err == nil {
				row.Next = next
				if progress != nil {
					progress(route.ID, min(size, int64(next)*p.ChunkSize), size)
				}
			}
		}
		if err == nil {
			attempt = 0
			if row.ID != route.ID {
				return route.ID, p.ErrInvalid
			}
			continue
		}
		if attempt >= 3 || ctx.Err() != nil || err == ErrPairing {
			return route.ID, err
		}
		if e, ok := err.(HTTPError); ok && e.Status < 500 && e.Status != 429 && e.Status != 409 {
			return route.ID, err
		}
		select {
		case <-ctx.Done():
			return route.ID, ctx.Err()
		case <-time.After(time.Second << attempt):
		}
		attempt++
		rows, recheck := a.Transfers(ctx)
		if recheck != nil {
			return route.ID, recheck
		}
		row = p.Transfer{}
		for _, r := range rows.Sent {
			if r.ID == route.ID {
				row = r
				break
			}
		}
		// Never recreate an absent task after losing contact.
		if row.ID == "" {
			return route.ID, err
		}
	}
}

func (a *AirDrop) upload(ctx context.Context, url string, f *os.File, buf []byte, b *p.Blocks, size int64, start int) (int, error) {
	end, length := p.Batch(size, start)
	reader, writer := io.Pipe()
	done := make(chan struct{})
	go func() {
		defer close(done)
		var err error
		defer func() { writer.CloseWithError(err) }()
		for i := start; i < end; i++ {
			plain := buf[:p.PlainLen(size, i)]
			if _, err = f.ReadAt(plain, int64(i)*p.ChunkSize); err != nil {
				return
			}
			var block []byte
			block, err = b.Seal(i, plain)
			if err != nil {
				return
			}
			if _, err = writer.Write(block); err != nil {
				return
			}
		}
	}()
	resp, err := a.request(ctx, "PUT", fmt.Sprintf("%s/chunks?startChunk=%d", url, start), reader, int64(length))
	reader.Close()
	<-done
	if err != nil {
		return 0, err
	}
	var cursor struct {
		Next int `json:"nextChunk"`
	}
	if resp.StatusCode != 200 {
		resp.Body.Close()
		return 0, ErrConnection
	}
	if err = decodeResponse(resp, &cursor, 16384); err != nil {
		return 0, err
	}
	if cursor.Next != end {
		return 0, p.ErrInvalid
	}
	return end, nil
}
