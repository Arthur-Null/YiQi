//go:build linux

package main

import (
	"bytes"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
)

func configDir() string {
	if d := os.Getenv("XDG_CONFIG_HOME"); d != "" {
		return filepath.Join(d, "yiqi")
	}
	home, _ := os.UserHomeDir()
	return filepath.Join(home, ".config", "yiqi")
}

func dataDir() string {
	if d := os.Getenv("XDG_DATA_HOME"); d != "" {
		return filepath.Join(d, "yiqi")
	}
	home, _ := os.UserHomeDir()
	return filepath.Join(home, ".local", "share", "yiqi")
}

func socketPath() string {
	if d := os.Getenv("XDG_RUNTIME_DIR"); d != "" {
		return filepath.Join(d, "yiqi.sock")
	}
	return filepath.Join(os.TempDir(), "yiqi.sock")
}

// C1: 自动检测 Fcitx5 与 IBus 的 Rime 用户目录，保持 qi_schema.txt 与 qi_hotkey.txt 同步。
func detectRimeDirs() ([]string, string) {
	home, _ := os.UserHomeDir()
	fcitxDir := filepath.Join(home, ".local", "share", "fcitx5", "rime")
	ibusDir := filepath.Join(home, ".config", "ibus", "rime")

	hasFcitx := commandExists("fcitx5") || dirExists(fcitxDir)
	hasIbus := commandExists("ibus") || dirExists(ibusDir)

	var dirs []string
	framework := ""
	if hasFcitx {
		dirs = append(dirs, fcitxDir)
		framework = "fcitx5"
	}
	if hasIbus {
		dirs = append(dirs, ibusDir)
		if framework == "" {
			framework = "ibus"
		}
	}
	if len(dirs) == 0 {
		dirs = append(dirs, fcitxDir)
	}
	return dirs, framework
}

func commandExists(name string) bool {
	_, err := exec.LookPath(name)
	return err == nil
}

func dirExists(path string) bool {
	st, err := os.Stat(path)
	return err == nil && st.IsDir()
}

func reloadInputMethod(framework string) {
	if framework == "fcitx5" && commandExists("fcitx5-remote") {
		_ = exec.Command("fcitx5-remote", "-r").Start()
		return
	}
	if framework == "ibus" && commandExists("ibus") {
		_ = exec.Command("ibus", "engine", "rime").Start()
	}
}

// imEnabled C1: 判断一炁（Rime 引擎）是否已加进当前输入法框架；读不到配置时按未就绪处理，引导卡片会给出步骤。
func imEnabled(framework string) bool {
	home, _ := os.UserHomeDir()
	switch framework {
	case "fcitx5":
		cfg := os.Getenv("XDG_CONFIG_HOME")
		if cfg == "" {
			cfg = filepath.Join(home, ".config")
		}
		b, err := os.ReadFile(filepath.Join(cfg, "fcitx5", "profile"))
		if err != nil {
			return false
		}
		return fcitxProfileHasRime(string(b))
	case "ibus":
		// GNOME 用自己的输入源列表，其他桌面看 IBus 预载引擎
		for _, args := range [][]string{
			{"get", "org.gnome.desktop.input-sources", "sources"},
			{"get", "org.freedesktop.ibus.general", "preload-engines"},
		} {
			if out, err := runRead("gsettings", args...); err == nil && strings.Contains(out, "'rime'") {
				return true
			}
		}
		return false
	}
	return false
}

// openIMSettings 打开当前桌面的输入法设置程序（引导卡片按钮）。
func openIMSettings(framework string) {
	var cands [][]string
	switch framework {
	case "fcitx5":
		cands = [][]string{{"fcitx5-configtool"}, {"kcmshell6", "kcm_fcitx5"}, {"kcmshell5", "kcm_fcitx5"}}
	case "ibus":
		if strings.Contains(strings.ToUpper(os.Getenv("XDG_CURRENT_DESKTOP")), "GNOME") {
			cands = append(cands, []string{"gnome-control-center", "keyboard"})
		}
		cands = append(cands, []string{"ibus-setup"})
	}
	for _, c := range cands {
		if commandExists(c[0]) {
			_ = exec.Command(c[0], c[1:]...).Start()
			return
		}
	}
}

const packagedRimeDir = "/usr/share/yiqi/rime-data"

// Run as the desktop user, including on first login after a graphical .deb
// installation where postinst had no SUDO_USER. Publish the version last.
func installPackagedRime(dirs []string) error {
	const marker = "qi_data_version.txt"
	version, err := os.ReadFile(filepath.Join(packagedRimeDir, marker))
	if err != nil {
		return err
	}
	var failures []error
	for _, dir := range dirs {
		target := filepath.Join(dir, marker)
		if current, err := os.ReadFile(target); err == nil && bytes.Equal(current, version) {
			continue
		}
		if err := os.MkdirAll(dir, 0755); err != nil {
			failures = append(failures, err)
			continue
		}
		cmd := exec.Command("rsync", "-ac", "--exclude="+marker, "--exclude=*.userdb*", "--exclude=*.custom.yaml",
			"--exclude=installation.yaml", "--exclude=user.yaml", "--exclude=qi_schema.txt",
			"--exclude=qi_hotkey.txt", "--exclude=qi_local", packagedRimeDir+"/", dir+"/")
		if out, err := cmd.CombinedOutput(); err != nil {
			failures = append(failures, fmt.Errorf("install Rime data in %s: %w %s", dir, err, out))
			continue
		}
		if err := os.WriteFile(target, version, 0644); err != nil {
			failures = append(failures, err)
		}
	}
	return errors.Join(failures...)
}
