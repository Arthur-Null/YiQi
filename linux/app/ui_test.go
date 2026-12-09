package main

import (
	"encoding/json"
	"testing"

	"qi/sync/client"
)

// C2: 设置页按物理键位 code 上报快捷键，守护进程换算成 Rime 写法；Ctrl + Shift + Digit1 必须等于默认快捷键。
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
		{"Backquote", false, true, false, false, "Alt + `", []string{"Alt+grave"}},
		{"Quote", true, false, true, false, "Ctrl + Shift + '", []string{"Control+Shift+apostrophe", "Control+Shift+quotedbl"}},
		{"Numpad3", true, false, false, false, "Ctrl + Num 3", []string{"Control+KP_3"}},
		{"Space", false, false, false, true, "Super + Space", []string{"Super+space"}},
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
	if _, reason := HotkeyFromCode("KeyA", false, false, true, false); reason != hotkeyRule {
		t.Errorf("Shift+A should be rejected with rule, got %q", reason)
	}
	if _, reason := HotkeyFromCode("ArrowUp", true, false, false, false); reason == "" {
		t.Error("ArrowUp should be unsupported")
	}
}

// C7: 设置页的配对密码与快捷键 code 同名，join / register 时要当作配对密码。
func TestParseUIAction(t *testing.T) {
	a, ok := parseUIAction(json.RawMessage(`{"action":"join","server":"yiqi.example.com","code":"482910"}`))
	if !ok || a.Server != "yiqi.example.com" || a.Pair != "482910" || a.Code != "" {
		t.Fatalf("join: %+v %v", a, ok)
	}
	a, ok = parseUIAction(json.RawMessage(`{"action":"setHotkey","ctrl":true,"shift":true,"code":"Digit1","key":"!","label":"Ctrl + Shift + 1"}`))
	if !ok || a.Code != "Digit1" || !a.Ctrl || !a.Shift || a.Pair != "" {
		t.Fatalf("setHotkey: %+v %v", a, ok)
	}
	if _, ok := parseUIAction(json.RawMessage(`{"nope":1}`)); ok {
		t.Fatal("missing action should fail")
	}
}

// C2: 快照字段名必须与 desktop-ui/BRIDGE.md 一致。
func TestUIStateJSON(t *testing.T) {
	b, _ := json.Marshal(uiState{Scheme: uiScheme(client.SchemeQuanpin), IMReady: true})
	var m map[string]any
	_ = json.Unmarshal(b, &m)
	for _, k := range []string{"version", "platform", "scheme", "hotkeyLabel", "hotkeyIsDefault", "hotkeyError", "schemeNote",
		"imReady", "imGuide", "status", "statusLabel", "serverHost", "paired", "inviteCode", "inviteSecondsLeft", "busy",
		"message", "updateVersion", "updateMessage", "updateBusy", "checkMessage", "betaUpdates"} {
		if _, ok := m[k]; !ok {
			t.Errorf("missing %s", k)
		}
	}
	if m["scheme"] != "quanpin" {
		t.Errorf("scheme = %v", m["scheme"])
	}
	if sc, ok := schemeFromUI("flypy"); !ok || sc != client.SchemeFlypy {
		t.Error("flypy mapping")
	}
}

func TestFcitxProfileHasRime(t *testing.T) {
	on := "[Groups/0]\nName=Default\nDefault Layout=us\n\n[Groups/0/Items/0]\nName=keyboard-us\n\n[Groups/0/Items/1]\nName=rime\n"
	if !fcitxProfileHasRime(on) {
		t.Error("rime item not found")
	}
	if fcitxProfileHasRime("[Groups/0]\nName=rime\n\n[Groups/0/Items/0]\nName=keyboard-us\n") {
		t.Error("group name must not count")
	}
}

// C3: 远端正文写入本机剪贴板生效之前，轮询读到的旧内容不能当成本机新复制回传。
func TestNoteClipIgnoresStaleAfterRemoteWrite(t *testing.T) {
	last, stale := "旧内容", ""
	// syncClipboard.Write：远端正文到达
	stale, last = last, "远端长文"
	if noteClip(&last, &stale, "旧内容") {
		t.Fatal("stale clipboard must not be re-sent")
	}
	if noteClip(&last, &stale, "远端长文") || stale != "" {
		t.Fatalf("remote text echo must not be sent, stale=%q", stale)
	}
	if !noteClip(&last, &stale, "旧内容") {
		t.Fatal("after the write took effect, copying the old text again is a real local copy")
	}
	if !noteClip(&last, &stale, "新复制") || last != "新复制" {
		t.Fatal("new local copy must be sent")
	}
}
