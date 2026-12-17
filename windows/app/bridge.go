package main

import (
	"encoding/json"
	"math"
	"strings"

	"qi/sync/client"
)

// 设置窗口（desktop-ui，ADR-001）运行在独立的 `YiQi.exe --ui` 子进程里：WebView2 出任何问题都只影响这个子进程，
// 托盘、剪贴板与词库同步所在的主进程不受牵连。两个进程之间用 WM_COPYDATA 传 UTF-8 JSON。
// 本文件是与平台无关、可在 macOS / Linux 上单测的部分。

// WM_COPYDATA 的 dwData，区分消息种类。
const (
	copyHello  = 0x59510001 // 子进程 → 主进程：窗口已建好，wParam 为子进程窗口句柄
	copyAction = 0x59510002 // 子进程 → 主进程：页面发来的动作 JSON（BRIDGE.md 第 3 节）
	copyReady  = 0x59510003 // 子进程 → 主进程：页面已加载并发出 ready
	copyPicked = 0x59510004 // 子进程原生代码 → 主进程：文件对话框选中 / WebView2 拖放的文件（隔空传送，页面无法发出）
	copyState  = 0x59510010 // 主进程 → 子进程：完整状态快照 JSON（BRIDGE.md 第 2 节，不含 theme）
	copyShow   = 0x59510011 // 主进程 → 子进程：显示窗口并重发完整快照
	copyQuit   = 0x59510012 // 主进程 → 子进程：主进程退出，子进程一起退出
)

// uiState C2, C3, C6: 下发给共享设置页的状态快照，字段与 desktop-ui/BRIDGE.md 第 2 节一一对应。
// theme 由设置窗口子进程读取系统深浅色后自行下发。
type uiState struct {
	Version           string   `json:"version"`
	Platform          string   `json:"platform"`
	Scheme            string   `json:"scheme"`
	HotkeyLabel       string   `json:"hotkeyLabel"`
	HotkeyIsDefault   bool     `json:"hotkeyIsDefault"`
	HotkeyError       string   `json:"hotkeyError"`
	SchemeNote        string   `json:"schemeNote"`
	IMReady           bool     `json:"imReady"`
	IMGuide           *imGuide `json:"imGuide"`
	Status            string   `json:"status"`
	StatusLabel       string   `json:"statusLabel"`
	ServerHost        string   `json:"serverHost"`
	Paired            bool     `json:"paired"`
	InviteCode        string   `json:"inviteCode"`
	InviteSecondsLeft int      `json:"inviteSecondsLeft"`
	Busy              bool     `json:"busy"`
	Message           string   `json:"message"`
	UpdateVersion     string   `json:"updateVersion"`
	UpdateMessage     string   `json:"updateMessage"`
	UpdateBusy        bool     `json:"updateBusy"`
	CheckMessage      string   `json:"checkMessage"`
	BetaUpdates       bool     `json:"betaUpdates"`
	// AirDrop 是隔空传送页的状态（BRIDGE.md 第 7 节）
	AirDrop *airdropView `json:"airdrop"`
}

type imGuide struct {
	Title  string   `json:"title"`
	Steps  []string `json:"steps"`
	Note   string   `json:"note"`
	Button string   `json:"button"`
}

// uiAction 是设置页发来的语义动作。
type uiAction struct {
	Action  string  `json:"action"`
	Scheme  string  `json:"scheme"`
	Active  bool    `json:"active"`
	Ctrl    bool    `json:"ctrl"`
	Alt     bool    `json:"alt"`
	Shift   bool    `json:"shift"`
	Meta    bool    `json:"meta"`
	Key     string  `json:"key"`
	Code    string  `json:"code"`
	Label   string  `json:"label"`
	Server  string  `json:"server"`
	Pair    string  `json:"-"`
	Enabled bool    `json:"enabled"`
	Width   float64 `json:"width"`
	Height  float64 `json:"height"`
	// 隔空传送：只有 ID、令牌和名称，没有任何本地路径字段
	DeviceID   string `json:"deviceId"`
	TransferID string `json:"transferId"`
	Token      string `json:"token"`
	Name       string `json:"name"`
	Seq        int    `json:"seq"`
}

// parseUIAction 解析页面动作；配对临时密码与快捷键 code 同名，join / register 时单独放进 Pair。
func parseUIAction(raw []byte) (uiAction, bool) {
	var a uiAction
	if json.Unmarshal(raw, &a) != nil || a.Action == "" {
		return uiAction{}, false
	}
	if a.Action == "join" || a.Action == "register" {
		a.Pair, a.Code = a.Code, ""
	}
	return a, true
}

const windowsSchemeNote = hotkeyRule + "也可以点候选框右侧的「双拼 / 全拼」按钮，或点任务栏的一炁图标切换。"

// yiqiTextServiceCLSID 是定制 Weasel 的 TSF 文本服务 CLSID（windows/inputmethod/yiqi.patch），
// 用户在系统里加过一炁键盘时，HKCU\Control Panel\International\User Profile 下会有带它的条目。
const yiqiTextServiceCLSID = "{7E2A5C41-8B19-4F3A-9D14-3C7E8A11F901}"

// profileHasYiQi 判断语言配置里的键盘条目名（形如 0804:{CLSID}{Profile}）是否包含一炁。
func profileHasYiQi(valueNames []string) bool {
	for _, n := range valueNames {
		if strings.Contains(strings.ToUpper(n), yiqiTextServiceCLSID) {
			return true
		}
	}
	return false
}

// windowsGuide C1, C6: 一炁还没加进系统键盘时给普通用户看的步骤。
func windowsGuide() *imGuide {
	return &imGuide{
		Title: "还差一步：把一炁添加到系统键盘",
		Steps: []string{
			"点下面的「打开输入法设置」",
			"在「语言」里找到「中文（简体，中国）」，点「…」→「语言选项」",
			"在「键盘」一栏点「添加键盘」，选「一炁输入法」",
		},
		Note:   "添加好后这里会自动消失；之后按 Win + 空格 即可切换到一炁。",
		Button: "打开输入法设置",
	}
}

func uiScheme(s client.Scheme) string {
	if s == client.SchemeQuanpin {
		return "quanpin"
	}
	return "flypy"
}

func schemeFromUI(s string) (client.Scheme, bool) {
	switch s {
	case "quanpin":
		return client.SchemeQuanpin, true
	case "flypy":
		return client.SchemeFlypy, true
	}
	return "", false
}

// forcedKeys 是页面对某些动作做了先行显示的字段：宿主回包时无论是否变化都重发，以主进程结果为准。
func forcedKeys(action string) []string {
	switch action {
	case "chooseScheme":
		return []string{"scheme"}
	case "setHotkey", "resetHotkey", "recordHotkey":
		return []string{"hotkeyLabel", "hotkeyIsDefault", "hotkeyError"}
	case "setBetaUpdates":
		return []string{"betaUpdates"}
	}
	return nil
}

// stateDiff 只把与上次已渲染值不同的字段（及 force 指定的字段）挑出来，避免每秒整份覆盖页面上的本地提示。
// rendered 会被更新为渲染后的值；没有变化时返回 nil。
type stateDiff struct {
	rendered map[string]string
}

func newStateDiff() *stateDiff { return &stateDiff{rendered: map[string]string{}} }

func (d *stateDiff) Reset() { d.rendered = map[string]string{} }

func (d *stateDiff) Patch(full []byte, force []string) []byte {
	var fields map[string]json.RawMessage
	if json.Unmarshal(full, &fields) != nil {
		return nil
	}
	patch := map[string]json.RawMessage{}
	for k, v := range fields {
		forced := false
		for _, f := range force {
			if f == k {
				forced = true
			}
		}
		if s := string(v); forced || d.rendered[k] != s {
			patch[k] = v
			d.rendered[k] = s
		}
	}
	if len(patch) == 0 {
		return nil
	}
	b, _ := json.Marshal(patch)
	return b
}

// themeFromAppsUseLightTheme 把注册表 AppsUseLightTheme（0 = 深色）换成页面的 theme 值；读不到时按浅色。
func themeFromAppsUseLightTheme(value uint32, ok bool) string {
	if ok && value == 0 {
		return "dark"
	}
	return "light"
}

const (
	uiWidthCSS     = 560 // 设置页设计宽度（CSS 像素）
	uiMinHeightCSS = 200
	uiDefaultCSS   = 640
)

// textScaleFactor 从 WebView2 的 RasterizationScale（= 显示器缩放 × 系统「文本大小」）里拆出文本大小倍数。
// 只在 RasterizationScale 刚确认是最新值时调用（嵌入完成、RasterizationScaleChanged 事件），
// 之后显示器 DPI 变化时窗口按「新 DPI × 文本倍数」开，不必等 WebView2 异步更新，也不会先缩回旧尺寸再放大。
// 读不到或数值异常（0、旧版 PutRasterizationScale 传错寄存器读到的近 0 垃圾、NaN）时按 1。
func textScaleFactor(raster float64, dpi uint32) float64 {
	if dpi == 0 {
		dpi = 96
	}
	f := raster / (float64(dpi) / 96)
	if math.IsNaN(f) || f < 0.9 || f > 3.5 || math.Abs(f-1) < 0.02 {
		return 1
	}
	return f
}

// pageScale 给出页面 1 个 CSS 像素对应的物理像素数：窗口所在显示器 DPI / 96 × 文本大小倍数。
func pageScale(dpi uint32, text float64) float64 {
	if dpi == 0 {
		dpi = 96
	}
	if math.IsNaN(text) || text <= 0 {
		text = 1
	}
	return float64(dpi) / 96 * text
}

// clientSizeFor 按页面缩放把页面尺寸（CSS 像素）换成窗口客户区的物理像素，高度不超过 maxClientH（工作区可用高度）。
func clientSizeFor(cssHeight float64, scale float64, maxClientH int32) (int32, int32) {
	if math.IsNaN(scale) || scale <= 0 {
		scale = 1
	}
	w := int32(math.Round(uiWidthCSS * scale))
	if cssHeight <= 0 {
		cssHeight = uiDefaultCSS
	}
	h := int32(math.Round(math.Max(cssHeight, uiMinHeightCSS) * scale))
	if maxClientH > 0 && h > maxClientH {
		h = maxClientH
	}
	return w, h
}

// clampSpan 把一段 [pos, pos+size) 推回 [lo, hi) 之内；放不下时贴住 lo（标题栏永远可见）。
func clampSpan(pos, size, lo, hi int32) int32 {
	if pos+size > hi {
		pos = hi - size
	}
	if pos < lo {
		pos = lo
	}
	return pos
}

// echoFilterScript 在页面脚本之前注入：WebView2 封装库会把页面发出的每条消息原样回发给页面，
// 这里把带 action 字段的回声挡掉，免得被 app.js 当成状态合并。宿主下发状态走 window.yiqiRender，不走 message。
const echoFilterScript = `(() => {
  const wv = window.chrome && window.chrome.webview;
  if (!wv) return;
  const add = wv.addEventListener.bind(wv);
  wv.addEventListener = (type, fn, opts) => {
    if (type !== 'message') return add(type, fn, opts);
    return add(type, (e) => {
      let d = e.data;
      if (typeof d === 'string') { try { d = JSON.parse(d); } catch (_) { d = null; } }
      if (d && typeof d === 'object' && 'action' in d) return;
      fn(e);
    }, opts);
  };
})();`

// renderScript 生成交给 ExecuteScript 的脚本；patch 必须是 encoding/json 生成的合法 JSON。
func renderScript(patch []byte) string {
	return "window.yiqiRender && window.yiqiRender(" + string(patch) + ");"
}
