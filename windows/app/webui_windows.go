//go:build windows

package main

import (
	"os"
	"path/filepath"
	"strconv"
	"syscall"
	"unsafe"

	"github.com/wailsapp/go-webview2/pkg/edge"
	"github.com/wailsapp/go-webview2/webviewloader"
)

// 设置窗口子进程（`YiQi.exe --ui <主进程窗口句柄>`）：WebView2 承载共享设置页 desktop-ui（ADR-001，契约见 desktop-ui/BRIDGE.md）。
// 页面动作经 WM_COPYDATA 转给主进程；主进程回发的完整快照在这里做字段级比较，只把变化的字段交给 window.yiqiRender。
// WebView2 封装库遇到错误会直接结束进程，所以它只在这个子进程里运行，绝不影响主进程的托盘与同步。

const (
	uiClassName   = "YiQiSettingsUI"
	uiVirtualHost = "yiqi-settings.example" // 保留顶级域，不会与真实网站冲突，也不发起任何网络请求
	uiStyle       = wsOverlapped | wsCaption | wsSysMenu | wsMinimizeBox
	timerHostLive = 1
)

type webUI struct {
	host      uintptr
	hwnd      uintptr
	chromium  *edge.Chromium
	pageReady bool
	theme     string
	bgBrush   uintptr

	diff         *stateDiff
	pendingState []byte
	pendingForce []string
	outbox       []string // 页面发来、待转给主进程的动作（不在 WebView2 事件回调里直接跨进程发送）
	contentCSS   float64
	debug        bool
	startURL     string
}

var theUI *webUI

func runSettingsUI(hostArg string) {
	host, _ := strconv.ParseUint(hostArg, 10, 64)
	if host == 0 {
		os.Exit(2)
	}
	initDPIAware()

	// 没有 WebView2 运行时：退出码告诉主进程，由主进程弹出安装指引（托盘与同步不受影响）
	if v, err := webviewloader.GetAvailableCoreWebView2BrowserVersionString(""); err != nil || v == "" {
		os.Exit(uiExitNoRuntime)
	}
	uiDir := findUIDir()
	if uiDir == "" {
		os.Exit(uiExitNoPage)
	}

	ui := &webUI{host: uintptr(host), diff: newStateDiff(), debug: os.Getenv("YIQI_UI_DEBUG") != ""}
	theUI = ui
	ui.theme = readAppsTheme()
	ui.bgBrush = createBrush(canvasColor(ui.theme))

	hInstance := getModuleHandle()
	icon := loadAppIcon(hInstance)
	cursor, _, _ := procLoadCursorW.Call(0, idcArrow)
	className := u16(uiClassName)
	wc := wndClassExW{
		cbSize:        uint32(unsafe.Sizeof(wndClassExW{})),
		lpfnWndProc:   syscall.NewCallback(uiWndProc),
		hInstance:     hInstance,
		hIcon:         icon,
		hIconSm:       icon,
		hCursor:       cursor,
		lpszClassName: className,
	}
	procRegisterClassExW.Call(uintptr(unsafe.Pointer(&wc)))

	// 先按默认高度建在主显示器工作区中央，页面发来 contentSize 后再按内容调整
	dpi := systemDPI()
	work := primaryWorkArea()
	cw, ch := clientSizeFor(uiDefaultCSS, dpi, work.bottom-work.top-dpiOf(80, dpi))
	ww, wh := outerSize(cw, ch, dpi)
	x := work.left + (work.right-work.left-ww)/2
	y := work.top + max(0, (work.bottom-work.top-wh)/2)
	ui.hwnd, _, _ = procCreateWindowExW.Call(
		0, uintptr(unsafe.Pointer(className)), uintptr(unsafe.Pointer(u16("一炁输入法"))),
		uiStyle, uintptr(x), uintptr(y), uintptr(ww), uintptr(wh), 0, 0, hInstance, 0,
	)
	if ui.hwnd == 0 {
		os.Exit(1)
	}
	ui.applyTitleBarTheme()
	sendCopyData(ui.host, ui.hwnd, copyHello, nil, 2000)
	procShowWindow.Call(ui.hwnd, swShow)
	procSetForegroundWindow.Call(ui.hwnd)
	procSetTimer.Call(ui.hwnd, timerHostLive, 2000, 0)

	ui.embed(uiDir)

	var m msg
	for {
		r, _, _ := procGetMessageW.Call(uintptr(unsafe.Pointer(&m)), 0, 0, 0)
		if int32(r) <= 0 {
			break
		}
		procTranslateMessage.Call(uintptr(unsafe.Pointer(&m)))
		procDispatchMessageW.Call(uintptr(unsafe.Pointer(&m)))
	}
	os.Exit(0)
}

// findUIDir 依次找：YIQI_UI_DIR → 安装目录 desktop-ui → 源码树（开发时从 windows/app 运行）。
func findUIDir() string {
	cands := []string{os.Getenv("YIQI_UI_DIR"), filepath.Join(exeDir(), "desktop-ui"),
		filepath.Join(exeDir(), "..", "desktop-ui"), filepath.Join(exeDir(), "..", "..", "desktop-ui")}
	for _, d := range cands {
		if d == "" {
			continue
		}
		if st, err := os.Stat(filepath.Join(d, "index.html")); err == nil && !st.IsDir() {
			abs, _ := filepath.Abs(d)
			return abs
		}
	}
	return ""
}

func webViewDataDir() string {
	base := os.Getenv("LOCALAPPDATA")
	if base == "" {
		home, _ := os.UserHomeDir()
		base = filepath.Join(home, "AppData", "Local")
	}
	return filepath.Join(base, "YiQi", "WebView2")
}

func (ui *webUI) embed(uiDir string) {
	c := edge.NewChromium()
	ui.chromium = c
	c.DataPath = webViewDataDir() // 不能写在只读的 Program Files 安装目录下
	c.SetErrorCallback(func(error) {})
	c.MessageCallback = func(message string, _ *edge.ICoreWebView2, _ *edge.ICoreWebView2WebMessageReceivedEventArgs) {
		ui.outbox = append(ui.outbox, message)
		procPostMessageW.Call(ui.hwnd, wmUIDispatch, 0, 0)
	}
	// 页面进程崩溃：重新加载设置页，页面会再发 ready 拿完整快照
	c.ProcessFailedCallback = func(*edge.ICoreWebView2, *edge.ICoreWebView2ProcessFailedEventArgs) {
		ui.pageReady = false
		procPostMessageW.Call(ui.hwnd, wmUIReload, 0, 0)
	}
	if !c.Embed(ui.hwnd) {
		os.Exit(1)
	}

	if s, err := c.GetSettings(); err == nil && s != nil {
		_ = s.PutAreDefaultContextMenusEnabled(ui.debug)
		_ = s.PutAreDevToolsEnabled(ui.debug)
		_ = s.PutIsStatusBarEnabled(false)
		_ = s.PutIsZoomControlEnabled(false) // Ctrl + 滚轮缩放会打乱按内容调整的窗口高度
		_ = s.PutIsPinchZoomEnabled(false)
		_ = s.PutIsSwipeNavigationEnabled(false)
		_ = s.PutAreDefaultScriptDialogsEnabled(false)
		// 关闭浏览器快捷键（F5、Ctrl+F、Ctrl+P…），快捷键录制时组合键能完整交给页面
		_ = s.PutAreBrowserAcceleratorKeysEnabled(false)
	}
	if ctl3 := c.GetController().GetICoreWebView2Controller3(); ctl3 != nil {
		_ = ctl3.PutRasterizationScale(float64(windowDPI(ui.hwnd)) / 96)
	}
	ui.applyWebBackground()
	c.Init(echoFilterScript)
	c.Resize()

	if wv3 := c.GetICoreWebView2_3(); wv3 != nil &&
		wv3.SetVirtualHostNameToFolderMapping(uiVirtualHost, uiDir, edge.COREWEBVIEW2_HOST_RESOURCE_ACCESS_KIND_DENY_CORS) == nil {
		ui.startURL = "https://" + uiVirtualHost + "/index.html"
	} else {
		ui.startURL = fileURL(filepath.Join(uiDir, "index.html"))
	}
	c.Navigate(ui.startURL)
	c.Focus()
}

func fileURL(p string) string {
	return "file:///" + filepath.ToSlash(p)
}

// ---------- 页面 → 主进程 ----------

func (ui *webUI) dispatchOutbox() {
	msgs := ui.outbox
	ui.outbox = nil
	for _, m := range msgs {
		act, ok := parseUIAction([]byte(m))
		if !ok {
			continue
		}
		switch act.Action {
		case "ready":
			ui.pageReady = true
			ui.diff.Reset()
			ui.pushTheme()
			sendCopyData(ui.host, ui.hwnd, copyReady, nil, 3000)
		case "contentSize":
			ui.contentCSS = act.Height
			ui.fitContent()
		default:
			ui.pendingForce = append(ui.pendingForce, forcedKeys(act.Action)...)
			sendCopyData(ui.host, ui.hwnd, copyAction, []byte(m), 5000)
		}
	}
}

// ---------- 主进程 → 页面 ----------

func (ui *webUI) applyPendingState() {
	if ui.pendingState == nil || !ui.pageReady || ui.chromium == nil {
		return
	}
	patch := ui.diff.Patch(ui.pendingState, ui.pendingForce)
	ui.pendingState, ui.pendingForce = nil, nil
	if patch != nil {
		ui.chromium.Eval(renderScript(patch))
	}
}

func (ui *webUI) pushTheme() {
	if ui.pageReady && ui.chromium != nil {
		ui.chromium.Eval(renderScript([]byte(`{"theme":"` + ui.theme + `"}`)))
	}
}

// ---------- 深浅色 ----------

func canvasColor(theme string) (r, g, b uint8) {
	if theme == "dark" {
		return 0x12, 0x12, 0x14
	}
	return 0xF2, 0xF3, 0xF7
}

func (ui *webUI) applyTitleBarTheme() {
	setDarkTitleBar(ui.hwnd, ui.theme == "dark")
}

func (ui *webUI) applyWebBackground() {
	if ui.chromium == nil || ui.chromium.GetController() == nil {
		return
	}
	if ctl2 := ui.chromium.GetController().GetICoreWebView2Controller2(); ctl2 != nil {
		r, g, b := canvasColor(ui.theme)
		_ = ctl2.PutDefaultBackgroundColor(edge.COREWEBVIEW2_COLOR{A: 255, R: r, G: g, B: b})
	}
}

func (ui *webUI) onThemeMaybeChanged() {
	t := readAppsTheme()
	if t == ui.theme {
		return
	}
	ui.theme = t
	if ui.bgBrush != 0 {
		procDeleteObject.Call(ui.bgBrush)
	}
	ui.bgBrush = createBrush(canvasColor(t))
	ui.applyTitleBarTheme()
	ui.applyWebBackground()
	procInvalidateRect.Call(ui.hwnd, 0, 1)
	ui.pushTheme()
}

// ---------- 尺寸 ----------

// fitContent 按页面内容高度与窗口所在显示器的 DPI 双向调整窗口：宽 560 逻辑像素，高跟随内容，最高不超过工作区。
func (ui *webUI) fitContent() {
	dpi := windowDPI(ui.hwnd)
	work := monitorWorkArea(ui.hwnd)
	_, frameH := outerSize(0, 0, dpi)
	cw, ch := clientSizeFor(ui.contentCSS, dpi, work.bottom-work.top-frameH)
	ww, wh := outerSize(cw, ch, dpi)
	var r rect
	procGetWindowRect.Call(ui.hwnd, uintptr(unsafe.Pointer(&r)))
	x, y := r.left, r.top
	if y+wh > work.bottom {
		y = max(work.top, work.bottom-wh)
	}
	procSetWindowPos.Call(ui.hwnd, 0, uintptr(x), uintptr(y), uintptr(ww), uintptr(wh), swpNoZOrder|swpNoActivate)
}

func outerSize(cw, ch int32, dpi uint32) (int32, int32) {
	r := rect{0, 0, cw, ch}
	if procAdjustWindowRectExForDpi.Find() == nil {
		procAdjustWindowRectExForDpi.Call(uintptr(unsafe.Pointer(&r)), uiStyle, 0, 0, uintptr(dpi))
	} else {
		procAdjustWindowRectEx.Call(uintptr(unsafe.Pointer(&r)), uiStyle, 0, 0)
	}
	return r.right - r.left, r.bottom - r.top
}

func dpiOf(px int32, dpi uint32) int32 { return px * int32(dpi) / 96 }

// ---------- 窗口过程 ----------

func uiWndProc(hwnd uintptr, umsg uint32, wParam, lParam uintptr) uintptr {
	ui := theUI
	if ui == nil || ui.hwnd == 0 {
		r, _, _ := procDefWindowProcW.Call(hwnd, uintptr(umsg), wParam, lParam)
		return r
	}
	switch umsg {
	case wmCopyData:
		kind, data := readCopyData(lParam)
		switch kind {
		case copyState:
			// 只记下来，消息返回后再交给页面，主进程不必等 WebView2
			ui.pendingState = data
			procPostMessageW.Call(hwnd, wmUIApplyState, 0, 0)
		case copyShow:
			ui.diff.Reset() // 重新打开：下一份快照完整重发
			ui.pushTheme()
			procShowWindow.Call(hwnd, swShow)
			if iconic, _, _ := procIsIconic.Call(hwnd); iconic != 0 {
				procShowWindow.Call(hwnd, swRestore)
			}
			procSetForegroundWindow.Call(hwnd)
			if ui.chromium != nil {
				ui.chromium.Focus()
			}
		case copyQuit:
			procDestroyWindow.Call(hwnd)
		}
		return 1
	case wmUIDispatch:
		ui.dispatchOutbox()
		return 0
	case wmUIApplyState:
		ui.applyPendingState()
		return 0
	case wmUIReload:
		if ui.chromium != nil && ui.startURL != "" {
			ui.chromium.Navigate(ui.startURL)
		}
		return 0
	case wmSize:
		if ui.chromium != nil {
			ui.chromium.Resize()
		}
		return 0
	case wmMove:
		if ui.chromium != nil {
			_ = ui.chromium.NotifyParentWindowPositionChanged()
		}
		return 0
	case wmSetFocus:
		if ui.chromium != nil && ui.chromium.GetController() != nil {
			ui.chromium.Focus() // 键盘焦点交给页面，快捷键录制才能收到按键
		}
		return 0
	case wmDpiChanged:
		// 拖到不同缩放的显示器：采用系统建议的位置，再按新 DPI 重算尺寸与页面缩放
		sug := (*rect)(sysPtr(lParam))
		procSetWindowPos.Call(hwnd, 0, uintptr(sug.left), uintptr(sug.top),
			uintptr(sug.right-sug.left), uintptr(sug.bottom-sug.top), swpNoZOrder|swpNoActivate)
		if ui.chromium != nil && ui.chromium.GetController() != nil {
			if ctl3 := ui.chromium.GetController().GetICoreWebView2Controller3(); ctl3 != nil {
				_ = ctl3.PutRasterizationScale(float64(uint16(wParam)) / 96)
			}
		}
		if ui.contentCSS > 0 {
			ui.fitContent()
		}
		return 0
	case wmSettingChange:
		if utf16PtrString(lParam, 64) == "ImmersiveColorSet" {
			ui.onThemeMaybeChanged()
		}
		return 0
	case wmEraseBkgnd:
		var r rect
		procGetClientRect.Call(hwnd, uintptr(unsafe.Pointer(&r)))
		procFillRect.Call(wParam, uintptr(unsafe.Pointer(&r)), ui.bgBrush)
		return 1
	case wmTimer:
		if wParam == timerHostLive {
			if alive, _, _ := procIsWindow.Call(ui.host); alive == 0 {
				procDestroyWindow.Call(hwnd) // 主进程已退出
			}
		}
		return 0
	case wmClose:
		// 关窗只隐藏：WebView2 保留，下次打开立即显示；同时结束正在进行的邀请
		procShowWindow.Call(hwnd, swHide)
		sendCopyData(ui.host, ui.hwnd, copyAction, []byte(`{"action":"stopInvite"}`), 2000)
		return 0
	case wmDestroy:
		if ui.chromium != nil {
			ui.chromium.ShuttingDown()
		}
		procPostQuitMessage.Call(0)
		return 0
	}
	r, _, _ := procDefWindowProcW.Call(hwnd, uintptr(umsg), wParam, lParam)
	return r
}
