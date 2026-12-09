package main

import (
	"testing"

	"qi/sync/client"
)

// C2: 设置页按物理键位 code 上报快捷键，换算成 Rime 写法；规则与 Linux 版一致，Ctrl + Shift + Digit1 等于默认快捷键。
func TestHotkeyFromCode(t *testing.T) {
	cases := []struct {
		code                   string
		ctrl, alt, shift, meta bool
		label                  string
		rime                   []string
	}{
		{"Digit1", true, false, true, false, "Ctrl + Shift + 1", []string{"Control+Shift+1", "Control+Shift+exclam"}},
		{"KeyK", true, true, false, false, "Ctrl + Alt + K", []string{"Control+Alt+k"}},
		{"F9", false, false, false, false, "F9", []string{"F9"}},
		{"F12", false, false, true, false, "Shift + F12", []string{"Shift+F12"}},
		{"Backquote", false, true, false, false, "Alt + `", []string{"Alt+grave"}},
		{"Quote", true, false, true, false, "Ctrl + Shift + '", []string{"Control+Shift+apostrophe", "Control+Shift+quotedbl"}},
		{"Numpad3", true, false, false, false, "Ctrl + Num 3", []string{"Control+KP_3"}},
		{"Space", true, false, false, false, "Ctrl + Space", []string{"Control+space"}},
	}
	for _, c := range cases {
		h, reason := HotkeyFromCode(c.code, c.ctrl, c.alt, c.shift, c.meta)
		if reason != "" || !h.Equal(client.Hotkey{Label: c.label, Rime: c.rime}) {
			t.Errorf("%s: got %+v (%q), want %s %v", c.code, h, reason, c.label, c.rime)
		}
	}
	if h, _ := HotkeyFromCode("Digit1", true, false, true, false); !h.Equal(client.DefaultHotkey) {
		t.Errorf("Ctrl+Shift+1 should equal default, got %+v", h)
	}
	rejects := []struct {
		code                   string
		ctrl, alt, shift, meta bool
		want                   string
	}{
		{"KeyA", false, false, true, false, hotkeyRule},
		{"KeyA", false, false, false, false, hotkeyRule},
		{"KeyA", true, false, false, true, hotkeyNoWinKey},
		{"ArrowUp", true, false, false, false, hotkeyUnsupport},
		{"F25", false, false, false, false, hotkeyUnsupport},
		{"", true, false, false, false, hotkeyUnsupport},
	}
	for _, r := range rejects {
		if _, reason := HotkeyFromCode(r.code, r.ctrl, r.alt, r.shift, r.meta); reason != r.want {
			t.Errorf("%s ctrl=%v alt=%v meta=%v: got %q, want %q", r.code, r.ctrl, r.alt, r.meta, reason, r.want)
		}
	}
}
