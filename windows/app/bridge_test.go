package main

import (
	"encoding/json"
	"math"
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
	if len(m) != 23 { // 含隔空传送的 airdrop 字段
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
	if w, h := clientSizeFor(731, pageScale(96, 1), 2000); w != 560 || h != 731 {
		t.Errorf("100%%: %dx%d", w, h)
	}
	if w, h := clientSizeFor(731, pageScale(144, 1), 2000); w != 840 || h != 1097 {
		t.Errorf("150%%: %dx%d", w, h)
	}
	if _, h := clientSizeFor(1800, pageScale(192, 1), 1400); h != 1400 {
		t.Errorf("clamped to work area: %d", h)
	}
	if _, h := clientSizeFor(50, 1, 0); h != 200 {
		t.Errorf("min height: %d", h)
	}
	if _, h := clientSizeFor(0, pageScale(120, 1), 0); h != 800 {
		t.Errorf("default height at 125%%: %d", h)
	}
	if w, _ := clientSizeFor(0, 0, 0); w != 560 {
		t.Errorf("zero scale must not collapse the window: %d", w)
	}
}

// F10: 窗口按「显示器 DPI × 文本大小」开；RasterizationScale 异常值（旧版 PutRasterizationScale 传错寄存器读到的近 0 垃圾）不得把窗口或页面缩小。
func TestPageScale(t *testing.T) {
	for _, c := range []struct {
		raster float64
		dpi    uint32
		want   float64
	}{
		{1, 96, 1}, {1.25, 120, 1}, {2, 192, 1}, {2.5, 240, 1}, {2.01, 192, 1},
		{2.25, 192, 1.125}, // 200% 显示器 + 文本大小 112.5%
		{1.5, 96, 1.5},
		{0, 192, 1}, {4.9e-312, 192, 1}, {math.NaN(), 144, 1}, {-1, 96, 1}, {1e9, 96, 1}, {1.5, 0, 1.5},
	} {
		if got := textScaleFactor(c.raster, c.dpi); math.Abs(got-c.want) > 1e-9 {
			t.Errorf("textScaleFactor(%v, %d) = %v, want %v", c.raster, c.dpi, got, c.want)
		}
	}
	for _, c := range []struct {
		dpi  uint32
		text float64
		want float64
	}{
		{96, 1, 1}, {120, 1, 1.25}, {144, 1, 1.5}, {168, 1, 1.75}, {192, 1, 2}, {240, 1, 2.5},
		{0, 1, 1}, {192, 1.125, 2.25}, {144, 0, 1.5}, {144, math.NaN(), 1.5},
	} {
		if got := pageScale(c.dpi, c.text); math.Abs(got-c.want) > 1e-9 {
			t.Errorf("pageScale(%d, %v) = %v, want %v", c.dpi, c.text, got, c.want)
		}
	}
	// 100%–250% 下窗口客户区换算回 CSS 像素必须正好是设计宽 560、内容高，网页 1:1 铺满、无留白
	for _, dpi := range []uint32{96, 120, 144, 168, 192, 240} {
		s := pageScale(dpi, 1)
		w, h := clientSizeFor(640, s, 0)
		if css := float64(w) / s; math.Abs(css-uiWidthCSS) > 0.5 {
			t.Errorf("dpi %d: page width %.2f css px, want %d", dpi, css, uiWidthCSS)
		}
		if css := float64(h) / s; math.Abs(css-640) > 0.5 {
			t.Errorf("dpi %d: page height %.2f css px", dpi, css)
		}
	}
	// RDP 重连从 100% 变 200%：文本倍数不变，窗口直接按新 DPI 开
	text := textScaleFactor(1.125, 96)
	if w, _ := clientSizeFor(0, pageScale(192, text), 0); w != 1260 {
		t.Errorf("rescaled width %d", w)
	}
}

func TestClampSpan(t *testing.T) {
	if x := clampSpan(1800, 560, 0, 1920); x != 1360 {
		t.Errorf("right edge: %d", x)
	}
	if x := clampSpan(-300, 560, 0, 1920); x != 0 {
		t.Errorf("left edge: %d", x)
	}
	if y := clampSpan(100, 3000, 0, 1040); y != 0 {
		t.Errorf("taller than work area keeps title bar visible: %d", y)
	}
	if x := clampSpan(200, 560, 0, 1920); x != 200 {
		t.Errorf("inside: %d", x)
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
