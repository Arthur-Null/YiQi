package client

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"github.com/coder/websocket"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"os/exec"
	"path/filepath"
	p "qi/sync/protocol"
	"qi/sync/relay"
	"runtime"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

func localDir(t *testing.T) string {
	dir, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	return dir
}
func profile(name string) p.Profile {
	return p.Profile{Name: name, Platform: "linux", FormFactor: "desktop", UpdatedAt: time.Now().UnixMilli()}
}
func must(t *testing.T, err error) {
	t.Helper()
	if err != nil {
		t.Fatal(err)
	}
}
func fileHash(t *testing.T, path string) string {
	f, err := os.Open(path)
	must(t, err)
	defer f.Close()
	h := sha256.New()
	_, err = io.Copy(h, f)
	must(t, err)
	return hex.EncodeToString(h.Sum(nil))
}

// Set YIQI_RELAY_BINARY to also run this scenario against a standalone
// yiqi-relay. The default in-process mode samples both client and server.
func liveRelay(t *testing.T, dir string, key p.Key) string {
	if bin := os.Getenv("YIQI_RELAY_BINARY"); bin != "" {
		deadline := time.Now().Add(15 * time.Second)
		client := &http.Client{Timeout: time.Second}
		for time.Now().Before(deadline) {
			l, err := net.Listen("tcp", "127.0.0.1:0")
			must(t, err)
			addr := l.Addr().String()
			must(t, l.Close())
			cmd := exec.Command(bin, "serve", "-data", dir, "-listen", addr)
			cmd.Stderr = os.Stderr
			must(t, cmd.Start())
			done := make(chan struct{})
			go func() { cmd.Wait(); close(done) }()
			base := "http://" + addr
			// A competing listener cannot authenticate this test's fresh group.
			req, err := http.NewRequest("GET", base+"/v1/capabilities", nil)
			must(t, err)
			req.Header.Set("Authorization", "Bearer "+key.AuthToken())
			req.Header.Set("X-YiQi-Device-ID", "probe")
		probe:
			for time.Now().Before(deadline) {
				if resp, e := client.Do(req); e == nil {
					resp.Body.Close()
					if resp.StatusCode == 200 {
						t.Cleanup(func() { cmd.Process.Kill(); <-done })
						return base
					}
					break
				}
				select {
				case <-done:
					break probe
				case <-time.After(25 * time.Millisecond):
				}
			}
			cmd.Process.Kill()
			<-done
		}
		t.Fatal("standalone relay failed to start")
	}
	s, err := relay.New(dir)
	must(t, err)
	srv := httptest.NewServer(s.Handler())
	t.Cleanup(srv.Close)
	return srv.URL
}
func TestAirDrop100MiB(t *testing.T) {
	dir := localDir(t)
	key, err := p.NewKey()
	must(t, err)
	group := filepath.Join(dir, "groups", p.Verifier(key.AuthToken()))
	must(t, os.MkdirAll(group, 0700))
	pair := p.PairCode("ws"+strings.TrimPrefix(liveRelay(t, dir, key), "http")+"/v1/ws", key)
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Minute)
	defer cancel()
	dest := localDir(t)
	from, err := NewAirDrop(pair, "sender", dir)
	must(t, err)
	to, err := NewAirDrop(pair, "receiver", dir)
	must(t, err)
	must(t, to.Probe(ctx))
	must(t, to.Register(ctx, profile("收件人")))
	must(t, from.Probe(ctx))
	must(t, from.Register(ctx, profile("发件人")))
	peers, err := from.Devices(ctx)
	must(t, err)
	if len(peers) != 2 || peers[1].Online || peers[1].Profile.Name != "收件人" {
		t.Fatal(peers)
	}
	received := make(chan string, 1)
	saved := make(chan string, 1)
	errs := make(chan error, 8)
	online := make(chan struct{}, 1)
	start := func(id string) func() {
		syncer := NewSyncer(id, nil)
		syncer.AirDrop = &Host{Profile: func() p.Profile { return profile(id) }, StateDir: dir, DownloadDir: dest,
			OnChange: func(ev p.Event, peers []Peer, rows p.Transfers) {
				if id == "sender" && len(peers) > 0 && peers[0].Online {
					select {
					case online <- struct{}{}:
					default:
					}
				}
				if ev.T == "file-received" {
					received <- ev.TransferID
				}
			}, OnError: func(e error) {
				select {
				case errs <- e:
				default:
				}
			}, OnSaved: func(id, path string) { saved <- path }}
		syncer.Configure(pair)
		return startSyncer(ctx, syncer)
	}
	stopSender := start("sender")
	defer stopSender()
	select {
	case <-online:
	case err := <-errs:
		t.Fatal(err)
	case <-time.After(15 * time.Second):
		t.Fatal("hello timeout")
	}
	source := filepath.Join(dir, "报告📄.bin")
	f, err := os.Create(source)
	must(t, err)
	must(t, f.Truncate(p.MaxFileBytes+1))
	must(t, f.Close())
	if _, e := from.Send(ctx, "receiver", source, nil); !errors.Is(e, ErrTooLarge) {
		t.Fatal(e)
	}
	must(t, os.Truncate(source, p.MaxFileBytes))
	f, err = os.OpenFile(source, os.O_WRONLY, 0)
	must(t, err)
	for i := 0; i < 200; i++ {
		_, err = f.WriteAt([]byte{byte(i), 253}, int64(i*p.ChunkSize))
		must(t, err)
	}
	must(t, f.Close())
	original := filepath.Join(dest, filepath.Base(source))
	must(t, os.WriteFile(original, []byte("already here"), 0600))
	runtime.GC()
	var stats runtime.MemStats
	runtime.ReadMemStats(&stats)
	base := stats.HeapAlloc
	stop := make(chan struct{})
	peak := make(chan uint64, 1)
	go func(stop <-chan struct{}) {
		var high uint64
		ticker := time.NewTicker(2 * time.Millisecond)
		defer ticker.Stop()
		for {
			select {
			case <-stop:
				peak <- high
				return
			case <-ticker.C:
				runtime.ReadMemStats(&stats)
				high = max(high, stats.HeapAlloc)
			}
		}
	}(stop)
	defer func() {
		if stop != nil {
			close(stop)
		}
	}()
	id, err := from.Send(ctx, "receiver", source, nil)
	must(t, err)
	rows, err := to.Transfers(ctx)
	must(t, err)
	if len(rows.Inbox) != 1 || rows.Inbox[0].State != "ready" || rows.Inbox[0].Next != 200 {
		t.Fatal(rows)
	}
	path := filepath.Join(group, "airdrop", "transfers", id, "payload.bin")
	st, err := os.Stat(path)
	must(t, err)
	if st.Size() != 104860800 {
		t.Fatal(st.Size())
	}
	stopReceiver := start("receiver")
	defer stopReceiver()
	var target string
	select {
	case target = <-saved:
	case e := <-errs:
		t.Fatal(e)
	case <-ctx.Done():
		t.Fatal(ctx.Err())
	}
	close(stop)
	high := <-peak
	stop = nil
	if _, err = os.Stat(path); !os.IsNotExist(err) {
		t.Fatal("payload survived ack", err)
	}
	select {
	case got := <-received:
		if got != id {
			t.Fatal(got)
		}
	case e := <-errs:
		t.Fatal(e)
	case <-time.After(15 * time.Second):
		t.Fatal("missing file-received")
	}
	rows, err = from.Transfers(ctx)
	must(t, err)
	if len(rows.Sent) != 1 || rows.Sent[0].State != "received" || rows.Sent[0].Payload != nil {
		t.Fatal(rows)
	}
	sha := fileHash(t, source)
	if target != filepath.Join(dest, "报告📄 (1).bin") || fileHash(t, target) != sha {
		t.Fatal(target)
	}
	b, err := os.ReadFile(original)
	must(t, err)
	if string(b) != "already here" {
		t.Fatal("overwritten")
	}
	t.Logf("104857600 B SHA256=%s payload=104860800 B ACK deleted, file-received OK, HeapAlloc base=%d peak=%d delta=%d", sha, base, high, high-base)
	if high > base+48<<20 {
		t.Fatal("high heap", high)
	}
}

func TestSafeName(t *testing.T) {
	id := strings.Repeat("a", 32)
	for _, name := range []string{"CON", "Nul.txt", "PRN. ", "AUX", "com1.foo", "LPT9", "..", "/", "x\\."} {
		if got := SafeName(name, id); got != "YiQi-"+id {
			t.Fatal(name, got)
		}
	}
	if got := SafeName("../x\\foo\u202e:*.txt ", id); got != "foo___.txt" {
		t.Fatal(got)
	}
}
func TestProbe(t *testing.T) {
	key, _ := p.NewKey()
	for _, url := range []string{"ws://example.org", "wss://foo@localhost"} {
		if _, err := NewAirDrop(p.PairCode(url, key), "abc", t.TempDir()); err != ErrHTTPS {
			t.Fatal(err)
		}
	}
	for _, tc := range []struct {
		status int
		body   string
		want   error
	}{
		{404, "", ErrUpgrade}, {405, "", ErrUpgrade}, {200, `{"capabilities":[]}`, ErrUpgrade}, {401, "", ErrPairing}, {200, `{"capabilities":null}`, ErrConnection}, {200, `{"capabilities":["unknown","airdrop-v1"]}`, nil}, {302, "", HTTPError{302}},
	} {
		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			if r.URL.RequestURI() != "/v1/capabilities" || r.UserAgent() != "YiQi" || r.Header.Get("Authorization") != "Bearer "+key.AuthToken() || r.Header.Get("X-YiQi-Device-ID") != "abc" {
				t.Error("bad request")
			}
			w.Header().Set("Content-Type", "application/json")
			w.Header().Set("Location", "/redirect")
			w.WriteHeader(tc.status)
			fmt.Fprint(w, tc.body)
		}))
		a, err := NewAirDrop(p.PairCode("ws"+strings.TrimPrefix(srv.URL, "http")+"/v1/ws?x#y", key), "abc", t.TempDir())
		must(t, err)
		if got := a.Probe(context.Background()); got != tc.want {
			t.Fatal(tc, got)
		}
		srv.Close()
	}
}
func TestNoPublishAndRetryACK(t *testing.T) {
	testRetryACK(t, false)
}

func TestRetryACKAfterDownloadsMigration(t *testing.T) {
	testRetryACK(t, true)
}

func testRetryACK(t *testing.T, migrate bool) {
	key, _ := p.NewKey()
	r := p.Route{ID: strings.Repeat("b", 32), From: "F", To: "D"}
	hash := sha256.Sum256([]byte{1})
	e := p.Envelope{FileName: "x", MIME: "text/plain", Size: 1, SHA256: hex.EncodeToString(hash[:]), ChunkSize: p.ChunkSize, Count: 1, Prefix: "AAAAAAAAAAA=", FileKey: strings.Repeat("A", 43) + "="}
	c, err := key.SealEnvelope(r, e)
	must(t, err)
	b, _ := p.NewBlocks(r, e)
	block, _ := b.Seal(0, []byte{1})
	var acks, downloads atomic.Int32
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method == "POST" {
			if acks.Add(1) == 1 {
				w.WriteHeader(500)
			} else {
				w.WriteHeader(204)
			}
			return
		}
		w.Header().Set("Content-Type", "application/octet-stream")
		raw := append([]byte{}, block...)
		if downloads.Add(1) == 1 {
			raw[0] ^= 1
		}
		w.Write(raw)
	}))
	defer srv.Close()
	a, err := NewAirDrop(p.PairCode("ws"+strings.TrimPrefix(srv.URL, "http"), key), "D", localDir(t))
	must(t, err)
	a.enabled.Store(true)
	now := time.Now().UnixMilli()
	row := p.Transfer{Route: r, State: "ready", Committed: &now, Payload: &p.Payload{Size: 1, Count: 1, Next: 1, CipherSize: 17, EnvelopeCipher: c.EnvelopeCipher}}
	dest := localDir(t)
	if migrate {
		dest = filepath.Join(dest, "YiQi")
	}
	if _, err = a.Receive(context.Background(), row, dest); err == nil {
		t.Fatal("corruption accepted")
	}
	if files, _ := os.ReadDir(dest); len(files) != 0 || acks.Load() != 0 {
		t.Fatal("published or acked")
	}
	path, err := a.Receive(context.Background(), row, dest)
	if err == nil || path == "" {
		t.Fatal(path, err)
	}
	if migrate {
		dest = filepath.Dir(dest)
	}
	again, err := a.Receive(context.Background(), row, dest)
	must(t, err)
	if again != path || downloads.Load() != 2 || acks.Load() != 2 {
		t.Fatal(again)
	}
}

func TestAirDropLostCursor(t *testing.T) {
	dir := localDir(t)
	k, _ := p.NewKey()
	must(t, os.MkdirAll(filepath.Join(dir, "groups", p.Verifier(k.AuthToken())), 0700))
	s, err := relay.New(dir)
	must(t, err)
	handler := s.Handler()
	var batches atomic.Int32
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if strings.HasSuffix(r.URL.Path, "/chunks") && batches.Add(1) == 1 {
			discard := httptest.NewRecorder()
			handler.ServeHTTP(discard, r)
			if discard.Code != 200 {
				t.Error(discard.Code)
			}
			w.WriteHeader(502)
			return
		}
		handler.ServeHTTP(w, r)
	}))
	defer srv.Close()
	pair := p.PairCode("ws"+strings.TrimPrefix(srv.URL, "http"), k)
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	f, err := NewAirDrop(pair, "from", dir)
	must(t, err)
	d, err := NewAirDrop(pair, "to", dir)
	must(t, err)
	for _, a := range []*AirDrop{f, d} {
		must(t, a.Probe(ctx))
		must(t, a.Register(ctx, profile(a.id)))
	}
	path := filepath.Join(dir, "empty.txt")
	must(t, os.WriteFile(path, nil, 0600))
	_, err = f.Send(ctx, "to", path, nil)
	must(t, err)
	if batches.Load() != 1 {
		t.Fatal("duplicate upload")
	}
	rows, err := d.Transfers(ctx)
	must(t, err)
	if len(rows.Inbox) != 1 {
		t.Fatal(rows)
	}
	dest := localDir(t)
	_, err = d.Receive(ctx, rows.Inbox[0], dest)
	must(t, err)
	if st, err := os.Stat(filepath.Join(dest, "empty.txt")); err != nil || st.Size() != 0 {
		t.Fatal(err)
	}
}

func TestAirDropOldRelay(t *testing.T) {
	frames := make(chan string, 2)
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/v1/ws" {
			http.NotFound(w, r)
			return
		}
		c, err := websocket.Accept(w, r, nil)
		if err != nil {
			return
		}
		defer c.CloseNow()
		for {
			_, data, err := c.Read(r.Context())
			if err != nil {
				return
			}
			var frame p.Frame
			json.Unmarshal(data, &frame)
			frames <- frame.T
		}
	}))
	defer srv.Close()
	k, _ := p.NewKey()
	pair := p.PairCode("ws"+strings.TrimPrefix(srv.URL, "http")+"/v1/ws", k)
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	unsupported := make(chan error, 1)
	s := NewSyncer("pc", nil)
	s.AirDrop = &Host{StateDir: localDir(t), OnError: func(e error) { unsupported <- e }}
	s.Configure(pair)
	go s.Start(ctx)
	select {
	case err := <-unsupported:
		if err != ErrUpgrade {
			t.Fatal(err)
		}
	case <-ctx.Done():
		t.Fatal("probe")
	}
	s.OnLocalCopy("still works")
	select {
	case kind := <-frames:
		if kind != "clip" {
			t.Fatal(kind)
		}
	case <-ctx.Done():
		t.Fatal("clipboard")
	}
}
