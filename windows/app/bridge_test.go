package main

import (
	"encoding/json"
	"strings"
	"testing"

	"qi/sync/client"
)

// C2: 快照字段名必须与 desktop-ui/BRIDGE.md 一致。
func TestUIStateJSONFields(t *testing.T) {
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
	for _, s := range []string{"flypy", "quanpin"} {
		sc, ok := schemeFromUI(s)
		if !ok || uiScheme(sc) != s {
			t.Errorf("scheme round trip %s", s)
		}
	}
	if _, ok := schemeFromUI("rime_frost"); ok {
		t.Error("internal scheme ids must not be accepted from the page")
	}
}

// C7: 配对临时密码与快捷键 code 同名，join / register 时要当作配对密码。
func TestParseUIAction(t *testing.T) {
	a, ok := parseUIAction([]byte(`{"action":"register","server":"yiqi.example.com","code":"482910"}`))
	if !ok || a.Server != "yiqi.example.com" || a.Pair != "482910" || a.Code != "" {
		t.Fatalf("register: %+v %v", a, ok)
	}
	a, ok = parseUIAction([]byte(`{"action":"setHotkey","ctrl":true,"shift":true,"meta":false,"code":"Digit1","key":"!","label":"Ctrl + Shift + 1"}`))
	if !ok || a.Code != "Digit1" || !a.Ctrl || !a.Shift || a.Pair != "" {
		t.Fatalf("setHotkey: %+v %v", a, ok)
	}
	a, ok = parseUIAction([]byte(`{"action":"contentSize","width":560,"height":731.5}`))
	if !ok || a.Height != 731.5 {
		t.Fatalf("contentSize: %+v", a)
	}
	a, ok = parseUIAction([]byte(`{"action":"setBetaUpdates","enabled":true}`))
	if !ok || !a.Enabled {
		t.Fatalf("setBetaUpdates: %+v", a)
	}
	for _, bad := range []string{`{"nope":1}`, `not json`, ``} {
		if _, ok := parseUIAction([]byte(bad)); ok {
			t.Errorf("%q should fail", bad)
		}
	}
}

// 只推送变化字段；页面先行显示过的字段在对应动作后强制重发。
func TestStateDiff(t *testing.T) {
	d := newStateDiff()
	full, _ := json.Marshal(uiState{Scheme: "flypy", HotkeyLabel: "Ctrl + Shift + 1", InviteSecondsLeft: 300})
	first := d.Patch(full, nil)
	var m map[string]any
	_ = json.Unmarshal(first, &m)
	if len(m) != 22 {
		t.Fatalf("first patch should be a full snapshot, got %d fields", len(m))
	}
	if p := d.Patch(full, nil); p != nil {
		t.Fatalf("unchanged state should give no patch, got %s", p)
	}
	next, _ := json.Marshal(uiState{Scheme: "flypy", HotkeyLabel: "Ctrl + Shift + 1", InviteSecondsLeft: 299})
	if p := string(d.Patch(next, nil)); p != `{"inviteSecondsLeft":299}` {
		t.Fatalf("diff = %s", p)
	}
	if p := string(d.Patch(next, forcedKeys("chooseScheme"))); p != `{"scheme":"flypy"}` {
		t.Fatalf("forced = %s", p)
	}
	d.Reset()
	if p := d.Patch(next, nil); len(p) < 100 {
		t.Fatalf("after reset should resend everything, got %s", p)
	}
}

func TestProfileHasYiQi(t *testing.T) {
	if !profileHasYiQi([]string{"0804:{7e2a5c41-8b19-4f3a-9d14-3c7e8a11f901}{7E2A5C42-8B19-4F3A-9D14-3C7E8A11F902}"}) {
		t.Error("YiQi profile (any case) should be found")
	}
	if profileHasYiQi([]string{"0804:{81D4E9C9-1D3B-41BC-9E6C-4B40BF79E35E}{FA550B04-5AD7-411F-A5AC-CA038EC515D7}", "CachedLanguageName"}) {
		t.Error("Microsoft Pinyin must not count as YiQi")
	}
}

func TestThemeAndSize(t *testing.T) {
	if themeFromAppsUseLightTheme(0, true) != "dark" || themeFromAppsUseLightTheme(1, true) != "light" || themeFromAppsUseLightTheme(0, false) != "light" {
		t.Error("theme mapping")
	}
	if w, h := clientSizeFor(731, 96, 2000); w != 560 || h != 731 {
		t.Errorf("100%%: %dx%d", w, h)
	}
	if w, h := clientSizeFor(731, 144, 2000); w != 840 || h != 1097 {
		t.Errorf("150%%: %dx%d", w, h)
	}
	if _, h := clientSizeFor(1800, 192, 1400); h != 1400 {
		t.Errorf("clamped to work area: %d", h)
	}
	if _, h := clientSizeFor(50, 96, 0); h != 200 {
		t.Errorf("min height: %d", h)
	}
	if _, h := clientSizeFor(0, 120, 0); h != 800 {
		t.Errorf("default height at 125%%: %d", h)
	}
}

func TestRenderScriptAndGuide(t *testing.T) {
	if s := renderScript([]byte(`{"scheme":"flypy"}`)); s != `window.yiqiRender && window.yiqiRender({"scheme":"flypy"});` {
		t.Error(s)
	}
	g := windowsGuide()
	if g.Button == "" || len(g.Steps) != 3 {
		t.Errorf("guide: %+v", g)
	}
	for _, brand := range []string{"小狼毫", "Weasel", "Rime", "中州韵"} {
		b, _ := json.Marshal(g)
		if strings.Contains(string(b), brand) {
			t.Errorf("guide must not mention %s (C6)", brand)
		}
	}
	if !strings.Contains(echoFilterScript, "'action' in d") {
		t.Error("echo filter must drop action echoes")
	}
}
