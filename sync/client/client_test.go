package client

import (
	"context"
	"errors"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/coder/websocket"

	"qi/sync/protocol"
	"qi/sync/relay"
)

// C3: A slower device must be able to reply after receiving a future timestamp.
func TestLocalCopyAdvancesLogicalClockAfterFutureRemoteTimestamp(t *testing.T) {
	k, err := protocol.NewKey()
	if err != nil {
		t.Fatal(err)
	}
	future := time.Now().Add(time.Hour).UnixMilli()
	s := NewSyncer("slow-device", newMemClip())
	s.hasKey, s.key = true, k
	s.apply(protocol.Clip{From: "fast-device", TS: future, Text: "remote"})
	s.OnLocalCopy("reply")
	if s.pending == nil || s.pending.TS != future+1 {
		t.Fatalf("local reply did not advance clock: %#v", s.pending)
	}
	frame, err := k.Seal(*s.pending)
	if err != nil {
		t.Fatal(err)
	}
	clip, err := k.Open(frame)
	if err != nil {
		t.Fatal(err)
	}
	cb := newMemClip()
	peer := NewSyncer("fast-device", cb)
	peer.lastTS = future
	peer.apply(clip)
	if got, _ := cb.Read(); got != "reply" {
		t.Fatalf("peer rejected reply: %q", got)
	}
}

type memClip struct {
	mu   sync.Mutex
	text string
	ch   chan string
}

func newMemClip() *memClip { return &memClip{ch: make(chan string, 8)} }

func (m *memClip) Read() (string, error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	return m.text, nil
}

func (m *memClip) Write(t string) error {
	m.mu.Lock()
	m.text = t
	m.mu.Unlock()
	select {
	case m.ch <- t:
	default:
	}
	return nil
}

// C7: 服务器地址支持域名和完整 URL。
func TestServerURL(t *testing.T) {
	cases := map[string]string{
		"yiqi.example.com":              "wss://yiqi.example.com/v1/ws",
		"https://yiqi.example.com":      "wss://yiqi.example.com/v1/ws",
		"http://127.0.0.1:8080":         "ws://127.0.0.1:8080/v1/ws",
		"wss://yiqi.example.com/custom": "wss://yiqi.example.com/custom",
	}
	for in, want := range cases {
		got, err := ServerURL(in)
		if err != nil || got != want {
			t.Fatalf("ServerURL(%q) = %q, %v; want %q", in, got, err, want)
		}
	}
	if _, err := ServerURL("   "); err == nil {
		t.Fatal("empty server accepted")
	}
}

// C2: 输入方式与自定义快捷键的持久化格式与 qi_switch.lua 一致。
func TestRimeStateSchemeAndHotkey(t *testing.T) {
	d1 := t.TempDir()
	d2 := t.TempDir()
	r := NewRimeState(d1, d2)
	if got := r.Scheme(); got != SchemeFlypy {
		t.Fatalf("default scheme = %q", got)
	}
	if err := r.RequestScheme(SchemeQuanpin); err != nil {
		t.Fatal(err)
	}
	if got := r.Scheme(); got != SchemeQuanpin {
		t.Fatalf("scheme after request = %q", got)
	}
	for _, d := range []string{d1, d2} {
		b, err := os.ReadFile(filepath.Join(d, "qi_schema.txt"))
		if err != nil || !strings.HasPrefix(string(b), string(SchemeQuanpin)+" ui-") {
			t.Fatalf("unexpected qi_schema.txt in %s: %q %v", d, string(b), err)
		}
	}
	h := Hotkey{Label: "Ctrl + Alt + K", Rime: []string{"Control+Alt+k"}}
	if err := r.SetHotkey(h); err != nil {
		t.Fatal(err)
	}
	if got := r.Hotkey(); !got.Equal(h) {
		t.Fatalf("hotkey = %+v; want %+v", got, h)
	}
}

// Wait for Start (including dictionary writes) before releasing test fixtures.
func startSyncer(ctx context.Context, s *Syncer) func() {
	ctx, cancel := context.WithCancel(ctx)
	done := make(chan struct{})
	go func() { defer close(done); s.Start(ctx) }()
	return func() { cancel(); <-done }
}

// C3, C4, C5, C7: 注册同步组、邀请第二台设备加入、同步单网页级长文本，以及重置后旧设备进入 Invalid 状态。
func TestSyncerEndToEnd(t *testing.T) {
	dir := t.TempDir()
	srvImpl, err := relay.New(dir)
	if err != nil {
		t.Fatal(err)
	}
	srv := httptest.NewServer(srvImpl.Handler())
	defer srv.Close()

	setupCode, err := relay.NewSetupCode(dir, time.Minute, "g1")
	if err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 60*time.Second)
	defer cancel()

	pairA, err := Register(ctx, srv.Client(), srv.URL, setupCode)
	if err != nil {
		t.Fatal(err)
	}
	cbA, cbB := newMemClip(), newMemClip()
	a := NewSyncer("dev-win", cbA)
	a.HTTPClient = srv.Client()
	invalid := make(chan struct{}, 1)
	connectedA := make(chan struct{}, 1)
	a.OnStatus = func(st Status) {
		if st == StatusInvalid {
			select {
			case invalid <- struct{}{}:
			default:
			}
		}
		if st == StatusConnected {
			select {
			case connectedA <- struct{}{}:
			default:
			}
		}
	}
	stopA := startSyncer(ctx, a)
	defer stopA()
	a.Configure(pairA)
	select {
	case <-connectedA:
	case <-ctx.Done():
		t.Fatal("device A failed to connect")
	}

	inviteCode, _, err := a.StartInvite()
	if err != nil {
		t.Fatal(err)
	}
	// The relay reads control frames in order, so pong fences the invite write.
	a.mu.Lock()
	conn := a.conn
	a.mu.Unlock()
	if conn == nil {
		t.Fatal("inviter disconnected")
	}
	if err := conn.Ping(ctx); err != nil {
		t.Fatal(err)
	}

	pairB, err := Join(ctx, srv.Client(), srv.URL, inviteCode)
	if err != nil {
		t.Fatal(err)
	}
	a.StopInvite()

	b := NewSyncer("dev-linux", cbB)
	b.HTTPClient = srv.Client()
	connectedB := make(chan struct{}, 1)
	b.OnStatus = func(st Status) {
		if st == StatusConnected {
			select {
			case connectedB <- struct{}{}:
			default:
			}
		}
	}
	stopB := startSyncer(ctx, b)
	defer stopB()
	b.Configure(pairB)
	select {
	case <-connectedB:
	case <-ctx.Done():
		t.Fatal("device B failed to connect")
	}

	long := strings.Repeat("单网页级别长文本，包含密码与 sk-api-key-123456。\n", 1500)
	a.OnLocalCopy(long)
	select {
	case got := <-cbB.ch:
		if got != long {
			t.Fatalf("len mismatch: %d vs %d", len(got), len(long))
		}
	case <-time.After(15 * time.Second):
		t.Fatal("device B did not receive long text")
	}

	b.OnLocalCopy("来自 Linux 的短文本")
	select {
	case got := <-cbA.ch:
		if got != "来自 Linux 的短文本" {
			t.Fatalf("unexpected text: %q", got)
		}
	case <-time.After(15 * time.Second):
		t.Fatal("device A did not receive reply")
	}

	// C5: 服务器重置同步组后旧设备不再被认可。
	if err := relay.Reset(dir, "g1"); err != nil {
		t.Fatal(err)
	}
	select {
	case <-invalid:
	case <-time.After(15 * time.Second):
		t.Fatalf("expected StatusInvalid after reset, got %s", a.Status())
	}
}

// C9: 两台设备各自学到的词，经服务器加密中转后合并到对方的词库（这里用文件模拟 Rime 的导出与合并）。
func TestDictSyncBetweenDevices(t *testing.T) {
	oldFirst, oldDebounce := dictFirst, dictDebounce
	defer func() { dictFirst, dictDebounce = oldFirst, oldDebounce }()
	dictFirst, dictDebounce = 50*time.Millisecond, 50*time.Millisecond
	dir := t.TempDir()
	srvImpl, _ := relay.New(dir)
	srv := httptest.NewServer(srvImpl.Handler())
	defer srv.Close()
	code, _ := relay.NewSetupCode(dir, time.Minute, "")
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	pair, err := Register(ctx, srv.Client(), srv.URL, code)
	if err != nil {
		t.Fatal(err)
	}

	// 模拟 Rime：本机词条在 own 文件里，同步时写出快照，并把其他设备快照里的词条并入本机。
	type fake struct {
		dir, id string
		words   map[string]bool
	}
	newFake := func(id string) *fake {
		f := &fake{dir: t.TempDir(), id: id, words: map[string]bool{}}
		os.WriteFile(filepath.Join(f.dir, "installation.yaml"), []byte("installation_id: \""+id+"\"\n"), 0o644)
		if err := writeAtomic(filepath.Join(f.dir, "rime_frost.userdb", "0001.log"), []byte("db")); err != nil {
			t.Fatal(err)
		}
		return f
	}
	run := func(f *fake) error {
		others, _ := filepath.Glob(filepath.Join(f.dir, "sync", "*", DictFile))
		for _, p := range others {
			if strings.Contains(p, f.id) {
				continue
			}
			b, _ := os.ReadFile(p)
			for _, l := range strings.Split(string(b), "\n") {
				if l != "" && !strings.HasPrefix(l, "#") {
					f.words[l] = true
				}
			}
		}
		var sb strings.Builder
		sb.WriteString("# Rime user dictionary\n#@/tick\t1\n")
		for w := range f.words {
			sb.WriteString(w + "\n")
		}
		return writeAtomic(filepath.Join(f.dir, "sync", f.id, DictFile), []byte(sb.String()))
	}
	start := func(devID string, f *fake) func() {
		s := NewSyncer(devID, newMemClip())
		s.HTTPClient = srv.Client()
		s.Dict = &DictSync{Dirs: []string{f.dir}, Trigger: func() error { return run(f) }}
		stop := startSyncer(ctx, s)
		s.Configure(pair)
		return stop
	}
	a, b := newFake("install-a"), newFake("install-b")
	a.words["wo men\t我们\tc=3"] = true
	b.words["ni hao\t你好\tc=2"] = true
	stopA := start("dev-a", a)
	defer stopA()
	stopB := start("dev-b", b)
	defer stopB()
	has := func(f *fake, w string) bool {
		snapshot, _ := os.ReadFile(filepath.Join(f.dir, "sync", f.id, DictFile))
		return strings.Contains(string(snapshot), w)
	}
	deadline := time.Now().Add(15 * time.Second)
	for time.Now().Before(deadline) {
		if has(a, "ni hao\t你好\tc=2") && has(b, "wo men\t我们\tc=3") {
			return
		}
		time.Sleep(200 * time.Millisecond)
	}
	t.Fatal("words not merged by scheduler")
}

func TestStaleClipSendCannotCancelReplacementOrOverwritePending(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		conn, err := websocket.Accept(w, r, nil)
		if err != nil {
			t.Error(err)
			return
		}
		defer conn.CloseNow()
		<-conn.CloseRead(r.Context()).Done()
	}))
	defer srv.Close()
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	dial := func() *websocket.Conn {
		conn, _, err := websocket.Dial(ctx, "ws"+strings.TrimPrefix(srv.URL, "http"), nil)
		if err != nil {
			t.Fatal(err)
		}
		return conn
	}
	stale := dial()
	_ = stale.CloseNow()
	current := dial()
	defer current.CloseNow()
	key, err := protocol.NewKey()
	if err != nil {
		t.Fatal(err)
	}
	s := NewSyncer("local", nil)
	s.generation, s.conn, s.connCtx, s.connCancel = 2, current, ctx, cancel
	old := protocol.Clip{ID: "old", TS: 1, Text: "old"}
	latest := protocol.Clip{ID: "latest", TS: 2, Text: "latest"}
	s.pending = &latest
	s.sendClip(ctx, 1, stale, key, old)
	s.finishClipSend(1, current, old, context.Canceled)
	s.finishClipSend(2, stale, old, context.Canceled)
	if ctx.Err() != nil || s.pending != &latest {
		t.Fatal("stale failure changed replacement")
	}
	s.finishClipSend(2, current, old, context.Canceled)
	if ctx.Err() == nil || s.pending != &latest {
		t.Fatal("current failure must cancel but preserve latest copy")
	}
	s.finishClipSend(2, current, latest, nil)
	if s.pending != nil {
		t.Fatal("successful retry left pending copy")
	}
}

func TestDictCheckpoints(t *testing.T) {
	key, err := protocol.NewKey()
	if err != nil {
		t.Fatal(err)
	}
	fixture := func(t *testing.T) (*Syncer, string, string) {
		dir := t.TempDir()
		db := filepath.Join(dir, "rime_frost.userdb", "0001.log")
		for path, value := range map[string]string{db: "learned", filepath.Join(dir, "installation.yaml"): "installation_id: local"} {
			if err := writeAtomic(path, []byte(value)); err != nil {
				t.Fatal(err)
			}
		}
		s := NewSyncer("desktop", nil)
		s.Dict = &DictSync{Dirs: []string{dir}}
		own := s.Dict.ownSnapshot(dir)
		stamp := time.Now().Truncate(time.Second)
		s.Dict.Trigger = func() error {
			if err := writeAtomic(own, []byte("fresh")); err != nil {
				return err
			}
			stamp = stamp.Add(2 * time.Second)
			return os.Chtimes(own, stamp, stamp)
		}
		return s, own, db
	}
	send := func(b []byte) error {
		if string(b) != "fresh" {
			return errors.New("unexpected snapshot")
		}
		return nil
	}
	remote, err := key.SealDict("phone", []byte("remote"))
	if err != nil {
		t.Fatal(err)
	}
	t.Run("twenty reconnects and local throttle", func(t *testing.T) {
		s, _, db := fixture(t)
		if err := s.openDict(key).check(send); err != nil {
			t.Fatal(err)
		}
		calls := 0
		export := s.Dict.Trigger
		s.Dict.Trigger = func() error { calls++; return export() }
		for i := 0; i < 20; i++ {
			if err := s.openDict(key).check(func([]byte) error { return errors.New("duplicate upload") }); err != nil {
				t.Fatal(err)
			}
		}
		if err := os.WriteFile(db, []byte("more learning"), 0600); err != nil {
			t.Fatal(err)
		}
		ds := s.openDict(key)
		if err := ds.check(send); err != nil {
			t.Fatal(err)
		}
		if calls != 0 || !ds.dirs[0].LocalDirty {
			t.Fatalf("calls=%d state=%+v", calls, ds.dirs[0])
		}
		ds.dirs[0].LastSuccessfulMaintenanceAt = time.Now().Add(-31 * time.Minute)
		if err := ds.check(send); err != nil || calls != 1 {
			t.Fatalf("calls=%d error=%v", calls, err)
		}
	})
	t.Run("restart and replay", func(t *testing.T) {
		s, _, _ := fixture(t)
		ds := s.openDict(key)
		if err := ds.check(send); err != nil {
			t.Fatal(err)
		}
		ds.receive(key, remote)
		// 模拟快照已落盘、写检查点前崩溃。
		c := ds.dirs[0]
		delete(c.RemotePending, "phone")
		if err := c.save(); err != nil {
			t.Fatal(err)
		}
		ds = s.openDict(key)
		c = ds.dirs[0]
		if c.RemotePending["phone"] != digest([]byte("remote")) {
			t.Fatal("missing disk reconciliation")
		}
		ds.receive(key, remote)
		if len(c.RemotePending) != 1 {
			t.Fatal("duplicate lost pending work")
		}
		if err := ds.check(send); err != nil {
			t.Fatal(err)
		}
		ds = s.openDict(key)
		ds.receive(key, remote)
		c = ds.dirs[0]
		if len(c.RemotePending) != 0 || c.RemoteApplied["phone"] != digest([]byte("remote")) {
			t.Fatal(c)
		}
	})
	t.Run("remote replacement during maintenance", func(t *testing.T) {
		s, _, _ := fixture(t)
		ds := s.openDict(key)
		ds.receive(key, remote)
		if err := ds.check(send); err != nil {
			t.Fatal(err)
		}
		replacement, err := key.SealDict("phone", []byte("# header only change\nremote"))
		if err != nil {
			t.Fatal(err)
		}
		ds.receive(key, replacement)
		export := s.Dict.Trigger
		s.Dict.Trigger = func() error {
			ds.receive(key, remote)
			return export()
		}
		if err := ds.check(send); err != nil {
			t.Fatal(err)
		}
		c := s.openDict(key).dirs[0]
		if c.RemoteApplied["phone"] != digest([]byte("# header only change\nremote")) || c.RemotePending["phone"] != digest([]byte("remote")) {
			t.Fatal(c)
		}
	})
	t.Run("busy failure timeout and stale success", func(t *testing.T) {
		s, own, _ := fixture(t)
		if err := writeAtomic(own, []byte("stale")); err != nil {
			t.Fatal(err)
		}
		s.openDict(key).receive(key, remote)
		for _, failure := range []error{ErrDictBusy, os.ErrInvalid, ErrDictTimeout, nil} {
			s.Dict.Trigger = func() error { return failure }
			ds := s.openDict(key)
			err := ds.check(func([]byte) error { t.Fatal("uploaded stale file"); return nil })
			if err == nil || (failure != nil && !errors.Is(err, failure)) {
				t.Fatal(err)
			}
			c := s.openDict(key).dirs[0]
			if c.BootstrapCompleted || !c.LastSuccessfulMaintenanceAt.IsZero() || len(c.RemotePending) != 1 || len(c.RemoteApplied) > 0 {
				t.Fatal(c)
			}
		}
	})
	t.Run("retry upload only", func(t *testing.T) {
		s, _, _ := fixture(t)
		if err := s.openDict(key).check(func([]byte) error { return os.ErrClosed }); !errors.Is(err, os.ErrClosed) {
			t.Fatal(err)
		}
		s.Dict.Trigger = func() error { t.Fatal("repeated export"); return nil }
		ds := s.openDict(key)
		if err := ds.check(send); err != nil || ds.dirs[0].LastUploadedFingerprint == "" {
			t.Fatal(err)
		}
	})
	t.Run("group rotation", func(t *testing.T) {
		s, own, db := fixture(t)
		ds := s.openDict(key)
		ds.receive(key, remote)
		if err := ds.check(send); err != nil {
			t.Fatal(err)
		}
		other, err := protocol.NewKey()
		if err != nil {
			t.Fatal(err)
		}
		c := s.openDict(other).dirs[0]
		if c.BootstrapCompleted || len(c.RemotePending)+len(c.RemoteApplied) != 0 || c.LastUploadedFingerprint != "" {
			t.Fatal(c)
		}
		for _, p := range []string{own, filepath.Join(c.dir, "sync", "phone", DictFile)} {
			if _, err := os.Stat(p); !os.IsNotExist(err) {
				t.Fatal(p, err)
			}
		}
		if b, err := os.ReadFile(db); err != nil || string(b) != "learned" {
			t.Fatal("lost local db")
		}
	})
	t.Run("empty device and Linux manual sync", func(t *testing.T) {
		s, own, db := fixture(t)
		if err := os.Remove(db); err != nil {
			t.Fatal(err)
		}
		s.Dict.Trigger = func() error { t.Fatal("empty device"); return nil }
		ds := s.openDict(key)
		if err := ds.check(send); err != nil || ds.dirs[0].BootstrapCompleted {
			t.Fatal(err)
		}
		s.Dict.Trigger = nil
		if err := writeAtomic(own, []byte("fresh")); err != nil {
			t.Fatal(err)
		}
		ds = s.openDict(key)
		ds.receive(key, remote)
		c := ds.dirs[0]
		if b, err := os.ReadFile(filepath.Join(c.dir, "sync", "phone", DictFile)); err != nil || string(b) != "remote" {
			t.Fatal(err)
		}
		if err := ds.check(send); err != nil || c.LastUploadedFingerprint == "" || len(c.RemoteApplied) > 0 {
			t.Fatal(c, err)
		}
	})
}
