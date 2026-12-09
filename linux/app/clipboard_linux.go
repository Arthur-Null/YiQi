//go:build linux

package main

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"strings"
	"time"
)

// LinuxClipboard C3: 兼容 Wayland（wl-paste/wl-copy）与 X11（xclip/xsel）的剪贴板读写，支持几千字长文本。
type LinuxClipboard struct{}

func isWayland() bool {
	return os.Getenv("WAYLAND_DISPLAY") != ""
}

func runRead(name string, args ...string) (string, error) {
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	cmd := exec.CommandContext(ctx, name, args...)
	var out bytes.Buffer
	cmd.Stdout = &out
	if err := cmd.Run(); err != nil {
		return "", err
	}
	return out.String(), nil
}

// clipboardWriteTimeout 是等剪贴板工具读完正文并退出的上限；测试里会调小。
var clipboardWriteTimeout = 5 * time.Second

// runWrite C3: 把正文交给 wl-copy / xclip / xsel。这些工具读完 stdin 后会 fork 一个后台进程持有剪贴板、父进程随即退出，
// 所以这里等父进程正常退出即可。不能用「返回就 cancel」的 CommandContext：那会在工具读完正文之前把它杀掉。
// stdout / stderr 置空（指向 /dev/null），不给后台持有进程留管道，Wait 不会被它拖住；超时只杀父进程本身。
func runWrite(text, name string, args ...string) error {
	cmd := exec.Command(name, args...)
	cmd.Stdin = strings.NewReader(text)
	cmd.Stdout = nil
	cmd.Stderr = nil
	if err := cmd.Start(); err != nil {
		return err
	}
	done := make(chan error, 1)
	go func() { done <- cmd.Wait() }()
	select {
	case err := <-done:
		return err
	case <-time.After(clipboardWriteTimeout):
		_ = cmd.Process.Kill()
		<-done
		return fmt.Errorf("%s 写入剪贴板超时", name)
	}
}

func (LinuxClipboard) Read() (string, error) {
	if isWayland() {
		if _, err := exec.LookPath("wl-paste"); err == nil {
			s, err := runRead("wl-paste", "--no-newline", "--type", "text/plain;charset=utf-8")
			if err == nil {
				return s, nil
			}
			return runRead("wl-paste", "--no-newline")
		}
	}
	if _, err := exec.LookPath("xclip"); err == nil {
		return runRead("xclip", "-selection", "clipboard", "-out")
	}
	if _, err := exec.LookPath("xsel"); err == nil {
		return runRead("xsel", "--clipboard", "--output")
	}
	return "", errors.New("no clipboard tool found")
}

func (LinuxClipboard) Write(text string) error {
	if isWayland() {
		if _, err := exec.LookPath("wl-copy"); err == nil {
			return runWrite(text, "wl-copy", "--type", "text/plain;charset=utf-8")
		}
	}
	if _, err := exec.LookPath("xclip"); err == nil {
		return runWrite(text, "xclip", "-selection", "clipboard", "-in")
	}
	if _, err := exec.LookPath("xsel"); err == nil {
		return runWrite(text, "xsel", "--clipboard", "--input")
	}
	return errors.New("no clipboard tool found")
}
