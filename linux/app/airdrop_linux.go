package main

import (
	"bufio"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
)

// 隔空传送的 Linux 原生部分：XDG 下载目录、文件管理器定位。
// 文件选择（GtkFileChooserNative）、原生拖放与「已保存」通知在 yiqi-ui 里完成，路径经 airdrop_send 交给守护进程。

// downloadsDir 读 XDG user-dirs（XDG_DOWNLOAD_DIR），没有配置时退回 ~/Downloads。
func downloadsDir() string {
	home, _ := os.UserHomeDir()
	cfg := os.Getenv("XDG_CONFIG_HOME")
	if cfg == "" {
		cfg = filepath.Join(home, ".config")
	}
	if f, err := os.Open(filepath.Join(cfg, "user-dirs.dirs")); err == nil {
		defer f.Close()
		sc := bufio.NewScanner(f)
		for sc.Scan() {
			v, ok := strings.CutPrefix(strings.TrimSpace(sc.Text()), "XDG_DOWNLOAD_DIR=")
			if !ok {
				continue
			}
			v = strings.ReplaceAll(strings.Trim(v, `"`), "$HOME", home)
			// 指向家目录本身表示用户关掉了下载目录，按惯例退回 ~/Downloads
			if filepath.IsAbs(v) && filepath.Clean(v) != filepath.Clean(home) {
				return filepath.Clean(v)
			}
		}
	}
	return filepath.Join(home, "Downloads")
}

// revealInFileManager 优先走 org.freedesktop.FileManager1.ShowItems（Nautilus / Dolphin / Nemo / Thunar 等都支持，会选中文件），
// 不支持时退回用 xdg-open 打开所在文件夹。
func revealInFileManager(path string) error {
	uri := (&url.URL{Scheme: "file", Path: path}).String() // 单引号等字符会被转义成 %xx，可以安全放进 GVariant 文本
	err := exec.Command("gdbus", "call", "--session", "--dest", "org.freedesktop.FileManager1",
		"--object-path", "/org/freedesktop/FileManager1", "--method", "org.freedesktop.FileManager1.ShowItems",
		"['"+uri+"']", "").Run()
	if err == nil {
		return nil
	}
	cmd := exec.Command("xdg-open", filepath.Dir(path))
	if err := cmd.Start(); err != nil {
		return err
	}
	go func() { _ = cmd.Wait() }()
	return nil
}
