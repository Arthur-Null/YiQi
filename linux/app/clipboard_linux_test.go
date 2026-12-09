//go:build linux

package main

import (
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

// longClipText 是带换行的几千字中文长文本（C3：单网页级）。
func longClipText() string {
	var b strings.Builder
	for i := 0; b.Len() < 18000; i++ {
		b.WriteString("一炁输入法剪贴板同步长文本测试，第")
		b.WriteString(strings.Repeat("段", i%7+1))
		b.WriteString("：微信输入法级跨端粘贴。\n")
	}
	return b.String()
}

// 模拟 wl-copy / xclip：读完 stdin 后 fork 后台进程持有内容，父进程立即退出。
// 旧实现在 Start 之后马上 cancel，会在读完正文前把工具杀掉。
func TestRunWriteWaitsForToolToReadAllInput(t *testing.T) {
	dir := t.TempDir()
	out := filepath.Join(dir, "clip.txt")
	tool := filepath.Join(dir, "fake-copy")
	script := "#!/bin/sh\ncat > \"$1.part\"\n( sleep 3; : ) &\nmv \"$1.part\" \"$1\"\nexit 0\n"
	if err := os.WriteFile(tool, []byte(script), 0o755); err != nil {
		t.Fatal(err)
	}
	text := longClipText()
	start := time.Now()
	if err := runWrite(text, tool, out); err != nil {
		t.Fatalf("runWrite: %v", err)
	}
	if d := time.Since(start); d > 2*time.Second {
		t.Fatalf("runWrite waited for the background holder: %v", d)
	}
	got, err := os.ReadFile(out)
	if err != nil || string(got) != text {
		t.Fatalf("written %d bytes, want %d (err %v)", len(got), len(text), err)
	}
}

func TestRunWriteTimesOutOnStuckTool(t *testing.T) {
	old := clipboardWriteTimeout
	clipboardWriteTimeout = 300 * time.Millisecond
	defer func() { clipboardWriteTimeout = old }()
	start := time.Now()
	if err := runWrite("x", "sleep", "30"); err == nil {
		t.Fatal("stuck tool should time out")
	}
	if d := time.Since(start); d > 3*time.Second {
		t.Fatalf("timeout took %v", d)
	}
}

// 真实剪贴板往返：会改写当前桌面的剪贴板，只在显式设置 YIQI_CLIPBOARD_REAL_TEST=1 时运行。
func TestLinuxClipboardRoundTrip(t *testing.T) {
	if os.Getenv("YIQI_CLIPBOARD_REAL_TEST") != "1" {
		t.Skip("set YIQI_CLIPBOARD_REAL_TEST=1 to overwrite and read back the real clipboard")
	}
	hasTool := func(n string) bool { _, err := exec.LookPath(n); return err == nil }
	if !(isWayland() && hasTool("wl-copy")) && !(os.Getenv("DISPLAY") != "" && (hasTool("xclip") || hasTool("xsel"))) {
		t.Skip("no usable clipboard tool for this session")
	}
	text := longClipText()
	cb := LinuxClipboard{}
	if err := cb.Write(text); err != nil {
		t.Fatalf("write: %v", err)
	}
	got, err := cb.Read()
	if err != nil {
		t.Fatalf("read: %v", err)
	}
	if got != text {
		t.Fatalf("read back %d bytes, want %d", len(got), len(text))
	}
}
