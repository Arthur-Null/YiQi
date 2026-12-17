package main

import (
	"context"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"qi/sync/client"
	"qi/sync/protocol"
)

func TestValidDeviceName(t *testing.T) {
	for in, want := range map[string]bool{
		"  我的电脑  ":               true,
		"":                       false,
		"   ":                    false,
		"a\tb":                   false,
		strings.Repeat("一", 42):  true, // 126 字节
		strings.Repeat("一", 43):  false,
		strings.Repeat("a", 128): true,
		strings.Repeat("a", 129): false,
	} {
		if _, ok := validDeviceName(in); ok != want {
			t.Errorf("validDeviceName(%q) = %v, want %v", in, ok, want)
		}
	}
	if n, _ := validDeviceName("  办公室  "); n != "办公室" {
		t.Errorf("trim: %q", n)
	}
	if n := defaultDeviceName(); n == "" || len(n) > 128 {
		t.Errorf("defaultDeviceName = %q", n)
	}
}

func TestCheckSendable(t *testing.T) {
	dir := t.TempDir()
	exact := filepath.Join(dir, "exact.bin")
	over := filepath.Join(dir, "over.bin")
	for name, size := range map[string]int64{exact: protocol.MaxFileBytes, over: protocol.MaxFileBytes + 1} {
		f, err := os.Create(name)
		if err != nil {
			t.Fatal(err)
		}
		if err := f.Truncate(size); err != nil {
			t.Fatal(err)
		}
		f.Close()
	}
	if _, msg := checkSendable(exact); msg != "" {
		t.Errorf("100 MiB 整应允许发送: %q", msg)
	}
	if _, msg := checkSendable(over); msg != "文件超过 100 MiB，无法发送" {
		t.Errorf("超过 100 MiB: %q", msg)
	}
	if _, msg := checkSendable(dir); msg != "一次只能发送一个文件" {
		t.Errorf("文件夹: %q", msg)
	}
}

func testKeyCode(t *testing.T) string {
	k, err := protocol.NewKey()
	if err != nil {
		t.Fatal(err)
	}
	return protocol.PairCode("https://relay.example.com", k)
}

func TestAirdropViewPhasesAndIsolation(t *testing.T) {
	dir := t.TempDir()
	self := strings.Repeat("a", 32)
	h := newAirdropHost(context.Background(), "windows", dir, filepath.Join(dir, "dl"), self)
	if v := h.view(false, false); v.Phase != "unpaired" || v.Self != nil {
		t.Fatalf("未入组: %+v", v)
	}
	codeA := testKeyCode(t)
	h.setPairing(codeA)
	if v := h.view(true, false); v.Phase != "checking" || v.Self == nil || v.Self.ID != self {
		t.Fatalf("刚入组: %+v", v)
	}
	h.fail(client.ErrUpgrade)
	if v := h.view(true, true); v.Phase != "upgrade" {
		t.Fatalf("旧服务器: %+v", v)
	}
	h.fail(client.ErrPairing)
	if v := h.view(true, true); v.Phase != "auth" {
		t.Fatalf("认证失效: %+v", v)
	}

	// 本地记录按同步组隔离
	peer := strings.Repeat("b", 32)
	h.mu.Lock()
	h.remember(airdropRecord{ID: strings.Repeat("c", 32), Dir: "out", PeerID: peer, Peer: "手机", Name: "a.txt", Size: 3, Time: 1})
	h.mu.Unlock()
	h.setPairing(testKeyCode(t))
	if len(h.records) != 0 {
		t.Fatalf("换组后不应看到旧组记录: %+v", h.records)
	}
	h.setPairing(codeA)
	if len(h.records) != 1 || h.records[0].Name != "a.txt" {
		t.Fatalf("回到原组应恢复记录: %+v", h.records)
	}
}

func TestAirdropDropNeedsKnownDevice(t *testing.T) {
	dir := t.TempDir()
	self := strings.Repeat("a", 32)
	h := newAirdropHost(context.Background(), "linux", dir, filepath.Join(dir, "dl"), self)
	h.setPairing(testKeyCode(t))
	f := filepath.Join(dir, "x.txt")
	if err := os.WriteFile(f, []byte("hi"), 0o600); err != nil {
		t.Fatal(err)
	}
	h.prepareDrop(self, f) // 不能发给自己
	if v := h.view(true, true); v.Pending != nil || v.Message == "" {
		t.Fatalf("发给自己应被拒: %+v", v)
	}
	peer := strings.Repeat("b", 32)
	h.mu.Lock()
	h.peers = []client.Peer{{Device: protocol.Device{DeviceID: peer, Online: true}, Profile: &protocol.Profile{Name: "手机", Platform: "android", FormFactor: "mobile"}}}
	h.mu.Unlock()
	h.prepareDrop(peer, f)
	v := h.view(true, true)
	if v.Pending == nil || v.Pending.DeviceName != "手机" || v.Pending.FileName != "x.txt" || v.Pending.Size != 2 {
		t.Fatalf("拖放确认: %+v", v.Pending)
	}
	// 令牌不对的确认不生效；取消后清掉待确认
	h.confirmDrop("wrong", true)
	if h.view(true, true).Pending == nil {
		t.Fatal("错误令牌不应清掉待确认")
	}
	h.confirmDrop(v.Pending.Token, false)
	if h.view(true, true).Pending != nil {
		t.Fatal("取消后应清掉待确认")
	}
	if !h.handleAction("airdropOpen", "", "", "", "", 0) || h.handleAction("airdropPick", peer, "", "", "", 0) {
		t.Fatal("airdropPick 只能由原生宿主处理，不应在主进程按页面动作执行")
	}
}
