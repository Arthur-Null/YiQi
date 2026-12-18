package relay

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"github.com/coder/websocket"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	p "qi/sync/protocol"
	"strings"
	"testing"
	"time"
)

type testGroup struct {
	t    *testing.T
	s    *Server
	srv  *httptest.Server
	root string
	key  p.Key
}

func environment(t *testing.T, l Limits) (testGroup, testGroup) {
	dir := t.TempDir()
	s := testRelay(t, dir, l)
	srv := httptest.NewTLSServer(s.Handler())
	t.Cleanup(srv.Close)
	group := func() testGroup {
		k, _ := p.NewKey()
		code, _ := NewSetupCode(dir, time.Minute, "")
		if claim(t, srv, code, k) != 200 {
			t.Fatal("claim")
		}
		g := testGroup{t, s, srv, filepath.Join(groupsDir(dir), p.Verifier(k.AuthToken())), k}
		for _, id := range []string{"F", "D"} {
			g.put(id)
		}
		return g
	}
	return group(), group()
}
func (g testGroup) put(id string) {
	g.call(id, "PUT", "devices/me", map[string]string{"profileCipher": base64.StdEncoding.EncodeToString(make([]byte, 28))}, 200)
}
func (g testGroup) req(id, method, path string, body io.Reader) *http.Request {
	req, _ := http.NewRequest(method, g.srv.URL+"/v1/"+path, body)
	req.Header.Set("Authorization", "Bearer "+g.key.AuthToken())
	req.Header.Set("X-YiQi-Device-ID", id)
	if strings.Contains(path, "chunks") {
		req.Header.Set("Content-Type", "application/octet-stream")
	} else if body != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	return req
}
func (g testGroup) call(id, method, path string, in any, want int) []byte {
	g.t.Helper()
	var r io.Reader
	if raw, ok := in.([]byte); ok {
		r = bytes.NewReader(raw)
	} else if in != nil {
		b, _ := json.Marshal(in)
		r = bytes.NewReader(b)
	}
	resp, err := g.srv.Client().Do(g.req(id, method, path, r))
	if err != nil {
		g.t.Fatal(err)
	}
	defer resp.Body.Close()
	var b bytes.Buffer
	io.Copy(&b, io.LimitReader(resp.Body, 65536))
	if resp.Header.Get("Cache-Control") != "no-store" || resp.StatusCode != want {
		g.t.Fatalf("%s %s got %d want %d %s", method, path, resp.StatusCode, want, b.String())
	}
	return b.Bytes()
}
func (g testGroup) ws() *websocket.Conn {
	c, _, err := dial(g.t, g.srv, g.key.AuthToken())
	if err != nil {
		g.t.Fatal(err)
	}
	g.t.Cleanup(func() { c.CloseNow() })
	return c
}
func makeCreate(i int) p.Create {
	return p.Create{Route: p.Route{ID: fmt.Sprintf("%032x", i), From: "F", To: "D"}, Count: 1, CipherSize: 16, EnvelopeCipher: base64.StdEncoding.EncodeToString(make([]byte, 28))}
}
func (g testGroup) ready(i int) string {
	c := makeCreate(i)
	path := "transfers/" + c.ID
	g.call("F", "POST", "transfers", c, 201)
	g.call("F", "PUT", path+"/chunks?startChunk=0", make([]byte, 16), 200)
	g.call("F", "POST", path+"/commit", nil, 200)
	return path
}
func (g testGroup) usage() (int64, int64, int) {
	q := &g.s.quota
	q.Lock()
	defer q.Unlock()
	return q.reserved, q.pending, q.streams
}
func until(t *testing.T, fn func() bool) {
	t.Helper()
	for deadline := time.Now().Add(15 * time.Second); time.Now().Before(deadline); time.Sleep(5 * time.Millisecond) {
		if fn() {
			return
		}
	}
	t.Fatal("timeout")
}
func TestAirDropDevicesLegacy(t *testing.T) {
	g, _ := environment(t, DefaultLimits())
	legacy := g.ws()
	kb := g.ws()
	hello := func(c *websocket.Conn, role string) {
		b, _ := json.Marshal(p.Hello{T: "hello", Role: role, DeviceID: "D", Capabilities: []string{p.AirDrop}})
		if err := c.Write(context.Background(), websocket.MessageText, b); err != nil {
			t.Fatal(err)
		}
	}
	online := func() bool { return bytes.Contains(g.call("F", "GET", "devices", nil, 200), []byte(`"online":true`)) }
	hello(kb, "keyboard")
	hello(kb, "host")
	send(t, kb, g.key, "keyboard")
	if recv(t, legacy, g.key).Text != "keyboard" || online() {
		t.Fatal("keyboard host")
	}
	host := g.ws()
	hello(host, "bad")
	hello(host, "host")
	until(t, online)
	g.call("F", "DELETE", "devices/F", nil, 400)
	g.call("F", "DELETE", "devices/D", nil, 204)
	g.call("F", "DELETE", "devices/D", nil, 204)
	if online() {
		t.Fatal("removed")
	}
	g.put("D")
	if !online() {
		t.Fatal("missing host")
	}
	send(t, host, g.key, "legacy")
	if recv(t, legacy, g.key).Text != "legacy" {
		t.Fatal("legacy received new event")
	}
	host.CloseNow()
	until(t, func() bool { return !online() })
}
func TestAirDropTransitions(t *testing.T) {
	l := DefaultLimits()
	l.GroupBytes = 16
	l.TotalBytes = 32
	g, other := environment(t, l)
	c := makeCreate(1)
	path := "transfers/" + c.ID
	g.call("F", "POST", "transfers", c, 201)
	g.call("F", "POST", "transfers", c, 200)
	g.call("F", "POST", "transfers", makeCreate(2), 507)
	other.call("F", "GET", path+"/content", nil, 404)
	g.call("D", "GET", path+"/content", nil, 404)
	g.call("F", "POST", path+"/commit", nil, 409)
	for _, tc := range []struct {
		query     string
		n, status int
	}{{"00", 16, 400}, {"1", 16, 409}, {"0&x=1", 16, 400}, {"0", 15, 400}, {"0", 16, 200}, {"0", 16, 409}} {
		raw := g.call("F", "PUT", path+"/chunks?startChunk="+tc.query, make([]byte, tc.n), tc.status)
		if tc.status == 409 && !bytes.Contains(raw, []byte("chunk_conflict")) {
			t.Fatal(string(raw))
		}
	}
	r1 := g.call("F", "POST", path+"/commit", nil, 200)
	r2 := g.call("F", "POST", path+"/commit", nil, 200)
	if !bytes.Equal(r1, r2) {
		t.Fatal("non-idempotent commit")
	}
	g.call("F", "GET", path+"/content", nil, 403)
	g.call("D", "GET", path+"/content", nil, 200)
	result := make(chan int, 2)
	for _, req := range []*http.Request{g.req("D", "POST", path+"/ack", nil), g.req("F", "DELETE", path, nil)} {
		go func() {
			resp, e := g.srv.Client().Do(req)
			if e != nil {
				result <- 0
				return
			}
			resp.Body.Close()
			result <- resp.StatusCode
		}()
	}
	a, b := <-result, <-result
	if !(a == 204 && b == 409 || a == 409 && b == 204) {
		t.Fatal(a, b)
	}
	g.call("D", "GET", path+"/content", nil, 410)
	g.call("F", "POST", "transfers", c, 410)
	if reserved, pending, _ := g.usage(); reserved != 0 || pending != 0 {
		t.Fatal(reserved, pending)
	}
	meta, err := os.ReadFile(filepath.Join(g.root, "airdrop", path, "meta.json"))
	var receipt map[string]any
	if err != nil || json.Unmarshal(meta, &receipt) != nil || len(receipt) != 8 {
		t.Fatal(err, string(meta))
	}
	path = g.ready(2)
	g.call("D", "DELETE", path, nil, 204)
	g.call("D", "DELETE", path, nil, 204)
	g.call("D", "POST", path+"/ack", nil, 409)
}
func TestAirDropTTL(t *testing.T) {
	l := DefaultLimits()
	l.TotalBytes = 16
	g, b := environment(t, l)
	path := g.ready(1)
	b.call("F", "POST", "transfers", makeCreate(1), 507)
	g.s.mu.Lock()
	d := g.s.groups[filepath.Base(g.root)].drop
	g.s.mu.Unlock()
	d.Lock()
	task := d.tasks[makeCreate(1).ID]
	if task == nil {
		d.Unlock()
		t.Fatal("missing ready transfer")
	}
	task.Expires = time.Now().Add(-time.Second).UnixMilli()
	expired := d.expire(task)
	d.Unlock()
	if r, pending, _ := g.usage(); !expired || r != 0 || pending != 0 {
		t.Fatal("quota not released", r, pending)
	}
	if !bytes.Contains(g.call("F", "GET", "transfers", nil, 200), []byte("expired")) {
		t.Fatal("missing receipt")
	}
	g.call("D", "GET", path+"/content", nil, 410)
	b.call("F", "POST", "transfers", makeCreate(1), 201)
}
func TestAirDropRecovery(t *testing.T) {
	g, _ := environment(t, DefaultLimits())
	ready := g.ready(1)
	damaged := g.ready(2)
	c := makeCreate(3)
	g.call("F", "POST", "transfers", c, 201)
	root := filepath.Join(g.root, "airdrop")
	file := func(path string) string { return filepath.Join(root, path, "payload.bin") }
	os.WriteFile(file(damaged), bytes.Repeat([]byte{1}, 16), 0600)
	tail := file("transfers/" + c.ID)
	os.WriteFile(tail, make([]byte, 8), 0600)
	orphan := filepath.Join(root, "transfers", "orphan")
	os.Mkdir(orphan, 0700)
	tmp := filepath.Join(root, ready, ".tmp-x")
	os.WriteFile(tmp, nil, 0600)
	fresh := &Server{limits: DefaultLimits()}
	d := fresh.openDirectory(g.root)
	defer d.shutdown()
	if len(d.tasks) != 2 || len(d.devices) != 2 || fresh.quota.reserved != 32 || fresh.quota.pending != 16 {
		t.Fatal("recovery", len(d.tasks), fresh.quota.reserved)
	}
	for _, path := range []string{file(damaged), orphan, tmp} {
		if _, e := os.Stat(path); !os.IsNotExist(e) {
			t.Fatal(path)
		}
	}
	if st, e := os.Stat(tail); e != nil || st.Size() != 0 {
		t.Fatal("tail")
	}
}
func TestAirDropC8(t *testing.T) {
	a, b := environment(t, DefaultLimits())
	x, y := b.ws(), b.ws()
	c := makeCreate(1)
	a.call("F", "POST", "transfers", c, 201)
	reader, writer := io.Pipe()
	defer writer.Close()
	req := a.req("F", "PUT", "transfers/"+c.ID+"/chunks?startChunk=0", reader)
	req.ContentLength = 16
	done := make(chan struct{})
	go func() {
		defer close(done)
		resp, _ := a.srv.Client().Do(req)
		if resp != nil {
			resp.Body.Close()
		}
	}()
	writer.Write([]byte{1})
	until(t, func() bool { _, _, n := a.usage(); return n == 1 })
	a.call("F", "PUT", "transfers/"+c.ID+"/chunks?startChunk=0", make([]byte, 16), 429)
	if err := Reset(a.s.dataDir, filepath.Base(a.root)); err != nil {
		t.Fatal(err)
	}
	path := b.ready(1)
	send(t, x, b.key, "B")
	if recv(t, y, b.key).Text != "B" {
		t.Fatal("B clipboard")
	}
	until(t, func() bool { r, pending, n := a.usage(); return n == 0 && r == 16 && pending == 0 })
	writer.Close()
	select {
	case <-done:
	case <-time.After(15 * time.Second):
		t.Fatal("A upload still active")
	}
	a.call("F", "POST", "transfers", c, 401)
	if _, e := os.Stat(a.root); !os.IsNotExist(e) {
		t.Fatal("resurrected")
	}
	b.call("D", "GET", path+"/content", nil, 200)
	b.call("D", "POST", path+"/ack", nil, 204)
}

func TestAirDropC8ImmediateQuota(t *testing.T) {
	for _, probe := range []bool{true, false} {
		t.Run(fmt.Sprintf("deletedGroupRequestsAgain=%t", probe), func(t *testing.T) {
			l := DefaultLimits()
			l.TotalBytes, l.ReserveBytes = 104860816, 0
			a, b := environment(t, l)
			// Exclude periodic discovery so only the request paths can release A.
			a.s.scan.Lock()
			defer a.s.scan.Unlock()
			empty := b.ready(1)
			c := makeCreate(2)
			c.Size, c.Count, c.CipherSize = 100<<20, 200, 104860800
			path := "transfers/" + c.ID
			a.call("F", "POST", "transfers", c, 201)
			batch := make([]byte, p.BatchBytes)
			a.call("F", "PUT", path+"/chunks?startChunk=0", batch[:7*(p.ChunkSize+16)], 200)
			if r, pending, _ := a.usage(); r != l.TotalBytes || pending != c.CipherSize-7*(p.ChunkSize+16) {
				t.Fatal(r, pending)
			}
			b.call("F", "POST", "transfers", c, 507)
			if err := Reset(a.s.dataDir, filepath.Base(a.root)); err != nil {
				t.Fatal(err)
			}
			if probe {
				a.call("F", "PUT", path+"/chunks?startChunk=7", batch[:7*(p.ChunkSize+16)], 401)
				if r, pending, n := a.usage(); r != 16 || pending != 0 || n != 0 {
					t.Errorf("after 401: %d reserved, %d pending, %d streams", r, pending, n)
				}
			}
			if got := b.call("D", "GET", empty+"/content", nil, 200); !bytes.Equal(got, make([]byte, 16)) {
				t.Fatal("empty file corrupted")
			}
			b.call("D", "POST", empty+"/ack", nil, 204)
			b.call("F", "POST", "transfers", c, 201)
			if r, pending, _ := b.usage(); r != c.CipherSize || pending != c.CipherSize {
				t.Fatal(r, pending)
			}
			if !probe {
				return
			}
			want := sha256.New()
			for i := 0; i < c.Count; {
				end, n := p.Batch(c.Size, i)
				batch[0] = byte(i)
				want.Write(batch[:n])
				b.call("F", "PUT", fmt.Sprintf("%s/chunks?startChunk=%d", path, i), batch[:n], 200)
				i = end
			}
			b.call("F", "POST", path+"/commit", nil, 200)
			resp, err := b.srv.Client().Do(b.req("D", "GET", path+"/content", nil))
			if err != nil {
				t.Fatal(err)
			}
			defer resp.Body.Close()
			got := sha256.New()
			if n, err := io.Copy(got, resp.Body); err != nil || resp.StatusCode != 200 || n != c.CipherSize || !bytes.Equal(got.Sum(nil), want.Sum(nil)) {
				t.Fatalf("B download: status=%d bytes=%d err=%v SHA-256=%x want=%x", resp.StatusCode, n, err, got.Sum(nil), want.Sum(nil))
			}
			b.call("D", "POST", path+"/ack", nil, 204)
			if r, pending, n := b.usage(); r != 0 || pending != 0 || n != 0 {
				t.Fatal(r, pending, n)
			}
		})
	}
}

func TestAirDropRollbackAndValidation(t *testing.T) {
	g, _ := environment(t, DefaultLimits())
	c := makeCreate(1)
	oversized := c
	oversized.Size = p.MaxFileBytes + 1
	g.call("F", "POST", "transfers", oversized, 413)
	g.call("F", "POST", "transfers", c, 201)
	path := "transfers/" + c.ID + "/chunks?startChunk=0"
	for _, tc := range []struct {
		size   int
		length int64
		status int
	}{{8, 16, 400}, {17, 16, 400}, {0, -1, 411}, {0, p.BatchBytes + 1, 413}} {
		req := g.req("F", "PUT", path, bytes.NewReader(make([]byte, tc.size)))
		req.ContentLength = tc.length
		w := httptest.NewRecorder()
		g.s.Handler().ServeHTTP(w, req)
		if w.Code != tc.status {
			t.Fatal(tc, w.Code)
		}
		st, err := os.Stat(filepath.Join(g.root, "airdrop", "transfers", c.ID, "payload.bin"))
		if err != nil || st.Size() != 0 {
			t.Fatal("rollback", err)
		}
	}
	g.call("F", "PUT", path, make([]byte, 16), 200)
	for _, h := range []string{"Authorization", "X-YiQi-Device-ID"} {
		req := g.req("F", "GET", "capabilities", nil)
		req.Header.Add(h, req.Header.Get(h))
		w := httptest.NewRecorder()
		g.s.Handler().ServeHTTP(w, req)
		if w.Code != 401 && w.Code != 400 {
			t.Fatal(h, w.Code)
		}
	}
	g.call("F", "PUT", "devices/me", []byte(`{"profileCipher":"A","profileCipher":"AAAA"}`), 400)
	g.call("F", "PUT", "devices/me", make([]byte, 16385), 413)
}
func TestAirDropPendingTerminationAndExpiry(t *testing.T) {
	g, _ := environment(t, DefaultLimits())
	ready := g.ready(1)
	c := makeCreate(2)
	g.call("F", "POST", "transfers", c, 201)
	root := filepath.Join(g.root, "airdrop")
	change := func(path string, edit func(*record)) {
		file := filepath.Join(root, path, "meta.json")
		var r record
		if !loadRecord(file, &r) {
			t.Fatal("read")
		}
		edit(&r)
		b, _ := json.Marshal(r)
		if err := os.WriteFile(file, b, 0600); err != nil {
			t.Fatal(err)
		}
	}
	change(ready, func(r *record) { r.Intent = "received" })
	change("transfers/"+c.ID, func(r *record) { r.Expires = 1 })
	fresh := &Server{limits: DefaultLimits()}
	d := fresh.openDirectory(g.root)
	defer d.shutdown()
	if len(d.tasks) != 2 || fresh.quota.reserved != 0 || fresh.quota.pending != 0 {
		t.Fatal("pending recovery")
	}
	for _, task := range d.tasks {
		if task.Payload != nil || task.Intent != "" || task.State != "received" && task.State != "expired" {
			t.Fatal(task)
		}
		if _, err := os.Stat(filepath.Join(root, "transfers", task.ID, "payload.bin")); !os.IsNotExist(err) {
			t.Fatal(err)
		}
	}
}
func TestAirDropLimits(t *testing.T) {
	l := DefaultLimits()
	l.Devices = 2
	l.Transfers = 1
	g, _ := environment(t, l)
	g.call("C", "PUT", "devices/me", map[string]string{"profileCipher": makeCreate(1).EnvelopeCipher}, 429)
	path := g.ready(1)
	g.call("D", "POST", path+"/ack", nil, 204)
	g.call("D", "POST", path+"/ack", nil, 204)
	g.call("F", "POST", "transfers", makeCreate(2), 429)
	l.ReserveBytes = 1 << 62
	b, _ := environment(t, l)
	b.call("F", "POST", "transfers", makeCreate(1), 507)
}
