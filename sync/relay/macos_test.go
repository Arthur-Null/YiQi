//go:build darwin

package relay

import (
	"bufio"
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/coder/websocket"

	"qi/sync/client"
	"qi/sync/protocol"
)

// ADR-003: Compile the unchanged platform harness against the shared Swift core.
func macCoreLinkArgs(t *testing.T, root string) []string {
	t.Helper()
	args := []string{"build", "--package-path", filepath.Join(root, "shared/YiQiCore"), "-c", "release"}
	if out, err := exec.Command("swift", args...).CombinedOutput(); err != nil {
		t.Fatalf("build YiQiCore: %v\n%s", err, out)
	}
	path := exec.Command("swift", append(args, "--show-bin-path")...)
	path.Stderr = os.Stderr
	out, err := path.Output()
	if err != nil {
		t.Fatalf("locate YiQiCore: %v", err)
	}
	bin := strings.TrimSpace(string(out))
	// SwiftPM's Xcode and native build systems use different module locations.
	return []string{"-I", bin, "-I", filepath.Join(bin, "Modules"), "-L", bin, "-lYiQiCore"}
}

// C3, C5, C7: Mac 端（Swift）注册同步组、用临时密码让第二台加入，经中转同步网页级长文本；第三方设备按同一协议解密。
func TestMacClientInterop(t *testing.T) {
	root, _ := filepath.Abs("../..")
	bin := filepath.Join(t.TempDir(), "peer")
	args := append(macCoreLinkArgs(t, root), "-O", "-o", bin,
		filepath.Join(root, "macos/Sources/Sync.swift"), filepath.Join(root, "macos/Sources/DictSync.swift"),
		filepath.Join(root, "macos/Sources/Rime.swift"), filepath.Join(root, "macos/Sources/InputSourceRecovery.swift"), filepath.Join(root, "macos/Sources/GlyphProbe.swift"),
		filepath.Join(root, "tests/macos/main.swift"))
	build := exec.Command("swiftc", args...)
	build.Stderr = os.Stderr
	if err := build.Run(); err != nil {
		t.Fatal(err)
	}

	dir := t.TempDir()
	s := testRelay(t, dir, DefaultLimits())
	srv := httptest.NewServer(s.Handler())
	defer srv.Close()
	wsURL := "ws://" + srv.Listener.Addr().String() + "/v1/ws"

	long := strings.Repeat("这是一段从网页复制的长文本，含 emoji 🎉 与 API key sk-123。\n", 600)
	textFile := filepath.Join(t.TempDir(), "long.txt")
	os.WriteFile(textFile, []byte(long), 0o600)

	ctx, cancel := context.WithTimeout(context.Background(), 60*time.Second)
	defer cancel()
	setup, _ := NewSetupCode(dir, time.Minute, "")
	peer := exec.CommandContext(ctx, bin, wsURL, setup, textFile)
	out, _ := peer.StdoutPipe()
	peer.Stderr = os.Stderr
	if err := peer.Start(); err != nil {
		t.Fatal(err)
	}
	var k protocol.Key
	var other *websocket.Conn
	frames := make(chan protocol.Clip, 8)
	dicts := make(chan []byte, 8)
	sc := bufio.NewScanner(out)
	for sc.Scan() {
		line := sc.Text()
		t.Log(strings.SplitN(line, "&k=", 2)[0])
		if strings.HasPrefix(line, "TIMEOUT") {
			t.Fatal(line)
		}
		if code, ok := strings.CutPrefix(line, "PAIRED "); ok {
			_, k, _ = protocol.ParsePairCode(code)
			var err error
			other, _, err = websocket.Dial(ctx, wsURL, &websocket.DialOptions{HTTPHeader: http.Header{"Authorization": {"Bearer " + k.AuthToken()}}})
			if err != nil {
				t.Fatal(err)
			}
			other.SetReadLimit(protocol.MaxFrame)
			go func() {
				for {
					_, data, err := other.Read(ctx)
					if err != nil {
						return
					}
					var f protocol.Frame
					json.Unmarshal(data, &f)
					if c, err := k.Open(f); err == nil {
						frames <- c
					}
					if f.T == "dict" && f.F == "mac-b" {
						if text, err := k.OpenDict(f); err == nil {
							dicts <- text
						}
					}
				}
			}()
		}
		if line == "READY" {
			select {
			case c := <-frames:
				if c.Text != long || c.From != "mac-a" {
					t.Fatalf("other device got %d bytes from %q", len(c.Text), c.From)
				}
			case <-time.After(15 * time.Second):
				t.Fatal("other device got nothing")
			}
			// A remote clip also tells Swift that its export has reached this peer.
			select {
			case text := <-dicts:
				if string(text) != "# Rime user dictionary\n#@/tick\t1\nni hao\t你好\tc=1\n" {
					t.Fatalf("mac dict snapshot: %q", text)
				}
			case <-time.After(15 * time.Second):
				t.Fatal("mac device sent no dict snapshot")
			}
			fr, _ := k.Seal(protocol.Clip{ID: "o1", From: "phone", TS: time.Now().UnixMilli() + 1000, Text: "来自另一台设备"})
			b, _ := json.Marshal(fr)
			other.Write(ctx, websocket.MessageText, b)
			// C9: 另一台设备的词库快照：Mac 端要放进同步文件夹；Mac 端自己的快照要能被第三方解开
			df, _ := k.SealDict("phone", []byte("wo men\t我们\tc=3\n"))
			db, _ := json.Marshal(df)
			other.Write(ctx, websocket.MessageText, db)
		}
	}
	if err := peer.Wait(); err != nil {
		t.Fatal(err)
	}
}

// C2: 升级到新版时清理旧版复制的词库副本，保留用户改过的文件（tests/macos/install_data.swift）。
func TestMacCleansLegacyCopies(t *testing.T) {
	root, _ := filepath.Abs("../..")
	dir := t.TempDir()
	main := filepath.Join(dir, "main.swift")
	b, _ := os.ReadFile(filepath.Join(root, "tests/macos/install_data.swift"))
	os.WriteFile(main, b, 0o644)
	bin := filepath.Join(dir, "t")
	args := append(macCoreLinkArgs(t, root), "-O", "-o", bin, filepath.Join(root, "macos/Sources/Rime.swift"),
		filepath.Join(root, "macos/Sources/InputSourceRecovery.swift"), filepath.Join(root, "macos/Sources/GlyphProbe.swift"),
		filepath.Join(root, "macos/Sources/Sync.swift"), filepath.Join(root, "macos/Sources/DictSync.swift"), main)
	build := exec.Command("swiftc", args...)
	build.Stderr = os.Stderr
	if err := build.Run(); err != nil {
		t.Fatal(err)
	}
	out, err := exec.Command(bin).CombinedOutput()
	t.Log(string(out))
	if err != nil {
		t.Fatal(err)
	}
}

// The relay removes an invitation when its owning socket disconnects.
// Force a transport failure and require the same code to work on a new socket.
func TestSwiftInviteSurvivesReconnect(t *testing.T) {
	root, _ := filepath.Abs("../..")
	dir := t.TempDir()
	src, bin := filepath.Join(dir, "main.swift"), filepath.Join(dir, "inviter")
	if err := os.WriteFile(src, []byte(`
import Foundation
import YiQiCore
final class Board: QiClipboardAdapter {
    var changeCount = 0
    func readText() -> String? { nil }
    func writeText(_ text: String) {}
}
final class Storage: QiSyncStorage {
    let directory = FileManager.default.temporaryDirectory
    let deviceID = "swift-inviter"
    var latestClip: QiCachedText?
}
let syncer = QiClipboardSync(clipboard: Board(), storage: Storage())
syncer.onStatus = { status in
    if status == .connected, syncer.inviteCode == nil {
        guard let code = syncer.startInvite() else { exit(1) }
        print(code)
        fflush(stdout)
    }
}
syncer.configure(QiKey(pairCode: CommandLine.arguments[1])!)
RunLoop.main.run()
`), 0600); err != nil {
		t.Fatal(err)
	}
	args := append(macCoreLinkArgs(t, root), "-O", "-o", bin, src)
	if out, err := exec.Command("swiftc", args...).CombinedOutput(); err != nil {
		t.Fatalf("%v: %s", err, out)
	}
	s := testRelay(t, dir, DefaultLimits())
	srv := httptest.NewServer(s.Handler())
	defer srv.Close()
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()
	setup, err := NewSetupCode(dir, time.Minute, "")
	if err != nil {
		t.Fatal(err)
	}
	pair, err := client.Register(ctx, srv.Client(), srv.URL, setup)
	if err != nil {
		t.Fatal(err)
	}
	peer := exec.CommandContext(ctx, bin, pair)
	peer.Stderr = os.Stderr
	out, err := peer.StdoutPipe()
	if err != nil {
		t.Fatal(err)
	}
	if err := peer.Start(); err != nil {
		t.Fatal(err)
	}
	defer func() { cancel(); _ = peer.Wait() }()
	sc := bufio.NewScanner(out)
	if !sc.Scan() || len(sc.Text()) != 6 {
		t.Fatal("Swift did not issue an invitation")
	}
	code := sc.Text()
	var previous *websocket.Conn
	for round := 0; round < 2; round++ {
		var active *websocket.Conn
		for active == nil {
			s.mu.Lock()
			for _, g := range s.groups {
				if g.invite != nil && g.invite.conn != previous {
					active = g.invite.conn
				}
			}
			s.mu.Unlock()
			select {
			case <-ctx.Done():
				t.Fatalf("no invitation in round %d", round)
			case <-time.After(10 * time.Millisecond):
			}
		}
		joined, err := client.Join(ctx, srv.Client(), srv.URL, code)
		if err != nil || joined != pair {
			t.Fatalf("round %d: group mismatch or join error %v", round, err)
		}
		if round == 0 {
			previous = active
			_ = active.CloseNow()
		}
	}
}
