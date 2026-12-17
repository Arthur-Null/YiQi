//go:build windows

package main

import (
	"fmt"
	"os"
	"path/filepath"
	"strconv"
	"syscall"
	"time"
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
	nativeOutbox [][]byte // 原生拖放取得的文件，待转给主进程（copyPicked）
	contentCSS   float64
	debug        bool
	startURL     string

	hInstance    uintptr
	icons        appIcons
	iconDPI      uint32
	textScale    float64 // 系统「文本大小」倍数，从 WebView2 的 RasterizationScale 拆出（见 textScaleFactor）
	scaleHandler *edge.ICoreWebView2RasterizationScaleChangedEventHandler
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

	ui := &webUI{host: uintptr(host), diff: newStateDiff(), debug: os.Getenv("YIQI_UI_DEBUG") != "", textScale: 1}
	theUI = ui
	ui.theme = readAppsTheme()
	ui.bgBrush = createBrush(canvasColor(ui.theme))

	hInstance := getModuleHandle()
	ui.hInstance = hInstance
	ui.icons = loadAppIcons(hInstance, systemDPI())
	ui.iconDPI = systemDPI()
	cursor, _, _ := procLoadCursorW.Call(0, idcArrow)
	className := u16(uiClassName)
	wc := wndClassExW{
		cbSize:        uint32(unsafe.Sizeof(wndClassExW{})),
		lpfnWndProc:   syscall.NewCallback(uiWndProc),
		hInstance:     hInstance,
		hIcon:         ui.icons.big,
		hIconSm:       ui.icons.small,
		hCursor:       cursor,
		lpszClassName: className,
	}
	procRegisterClassExW.Call(uintptr(unsafe.Pointer(&wc)))

	// 先按主显示器 DPI 建在主显示器工作区中央；建好后按窗口实际所在显示器的 DPI 重算尺寸并居中，
	// 页面发来 contentSize 后再按内容高度调整
	dpi := systemDPI()
	work := primaryWorkArea()
	cw, ch := clientSizeFor(uiDefaultCSS, pageScale(dpi, 1), work.bottom-work.top-dpiOf(80, dpi))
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
	ui.updateIcons(windowDPI(ui.hwnd))
	ui.fitContent()
	ui.centerOnMonitor()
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
	onMessage := func(message string, _ *edge.ICoreWebView2, _ *edge.ICoreWebView2WebMessageReceivedEventArgs) {
		ui.outbox = append(ui.outbox, message)
		procPostMessageW.Call(ui.hwnd, wmUIDispatch, 0, 0)
	}
	c.MessageCallback = onMessage
	// 隔空传送拖放：页面用 postMessageWithAdditionalObjects 把 File 对象交给 WebView2，路径由运行时给出。
	// 新版运行时对普通 postMessage 也可能带一个空的附加对象集合并走到这里，所以只有 airdropDrop 走拖放，其余照常转发。
	c.MessageWithAdditionalObjectsCallback = func(message string, sender *edge.ICoreWebView2, args *edge.ICoreWebView2WebMessageReceivedEventArgs) {
		if act, ok := parseUIAction([]byte(message)); ok && act.Action == "airdropDrop" {
			ui.onDropMessage(message, args)
			return
		}
		onMessage(message, sender, args)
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
	// 缩放链路（F10）：
	// - 绝不调用 go-webview2 的 PutRasterizationScale / PutZoomFactor：它们把 float64 的地址当整数传进 RDX，
	//   而 COM 的 double 参数走 XMM1，WebView2 读到的是近 0 的垃圾值，整页缩成一个看不清的小块。
	// - 封装库在创建控制器时关掉了 ShouldDetectMonitorScaleChanges，这里重新打开（BOOL 走整型寄存器，安全），
	//   由 WebView2 自己按显示器 DPI（含系统文本大小）维护 RasterizationScale；
	// - BoundsMode 保持 USE_RAW_PIXELS：控制器 Bounds 与 PerMonitorV2 下 GetClientRect 的物理像素 1:1，网页铺满客户区。
	if ctl3 := c.GetController().GetICoreWebView2Controller3(); ctl3 != nil {
		_ = ctl3.PutBoundsMode(edge.COREWEBVIEW2_BOUNDS_MODE_USE_RAW_PIXELS)
		_ = ctl3.PutShouldDetectMonitorScaleChanges(true)
		ui.scaleHandler = edge.NewICoreWebView2RasterizationScaleChangedEventHandler(ui)
		_, _ = ctl3.AddRasterizationScaleChanged(ui.scaleHandler)
	}
	ui.learnTextScale()
	ui.applyWebBackground()
	c.Init(echoFilterScript)
	c.Resize()
	ui.fitContent()
	ui.logScale("embed")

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
	for _, b := range ui.nativeOutbox {
		sendCopyData(ui.host, ui.hwnd, copyPicked, b, 5000)
	}
	ui.nativeOutbox = nil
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
			ui.logScale("contentSize")
		case "airdropPick":
			ui.pickAndForward(act.DeviceID) // 系统文件对话框在子进程里弹，路径不经过页面
		case "airdropDrop":
			// 不带文件对象的拖放消息（旧版 WebView2 运行时）不可信，不转发；提示改用按钮
			ui.pageNote("当前系统组件不支持拖放发送，请点「传文件」选择文件")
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

// rasterScale 读 WebView2 当前的 RasterizationScale（Get 方法传的是 *float64 指针，Win64 ABI 安全）。
func (ui *webUI) rasterScale() (float64, bool) {
	if ui.chromium == nil || ui.chromium.GetController() == nil {
		return 0, false
	}
	ctl3 := ui.chromium.GetController().GetICoreWebView2Controller3()
	if ctl3 == nil {
		return 0, false
	}
	v, err := ctl3.GetRasterizationScale()
	return v, err == nil
}

// learnTextScale 在 RasterizationScale 确认是最新值时（嵌入完成、RasterizationScaleChanged 事件）记下系统文本大小倍数。
func (ui *webUI) learnTextScale() {
	if v, ok := ui.rasterScale(); ok {
		ui.textScale = textScaleFactor(v, windowDPI(ui.hwnd))
	}
}

// RasterizationScaleChanged：WebView2 跟随显示器 DPI / 文本大小更新了缩放（ICoreWebView2RasterizationScaleChangedEventHandlerImpl）。
func (ui *webUI) RasterizationScaleChanged(*edge.ICoreWebView2Controller, *edge.IUnknown) uintptr {
	procPostMessageW.Call(ui.hwnd, wmUIRefit, 1, 0)
	return 0
}

func (ui *webUI) QueryInterface(_, _ uintptr) uintptr { return 0 }
func (ui *webUI) AddRef() uintptr                     { return 1 }
func (ui *webUI) Release() uintptr                    { return 1 }

// fitContent 按页面内容高度与窗口所在显示器的 DPI × 文本大小双向调整窗口：宽 560 CSS 像素，高跟随内容，
// 最高不超过工作区，底边超出时上移；之后显式让 WebView2 铺满新的客户区（尺寸没变时不会有 WM_SIZE）。
func (ui *webUI) fitContent() { ui.fit(false) }

// fit 的 reposition 为 true 时（重新显示）把窗口整体推回当前显示器工作区内：
// RDP 重连换了分辨率 / 显示器布局后也不会跑到屏幕外。拖动窗口跨显示器时不做左右推移，免得窗口跳动。
func (ui *webUI) fit(reposition bool) {
	dpi := windowDPI(ui.hwnd)
	scale := pageScale(dpi, ui.textScale)
	work := monitorWorkArea(ui.hwnd)
	_, frameH := outerSize(0, 0, dpi)
	cw, ch := clientSizeFor(ui.contentCSS, scale, work.bottom-work.top-frameH)
	ww, wh := outerSize(cw, ch, dpi)
	var r rect
	procGetWindowRect.Call(ui.hwnd, uintptr(unsafe.Pointer(&r)))
	x, y := r.left, r.top
	if reposition {
		x = clampSpan(x, ww, work.left, work.right)
		y = clampSpan(y, wh, work.top, work.bottom)
	} else if y+wh > work.bottom {
		y = max(work.top, work.bottom-wh)
	}
	procSetWindowPos.Call(ui.hwnd, 0, uintptr(x), uintptr(y), uintptr(ww), uintptr(wh), swpNoZOrder|swpNoActivate)
	ui.syncWebViewBounds()
}

// centerOnMonitor 把窗口放到所在显示器工作区中央（只在刚创建时用）。
func (ui *webUI) centerOnMonitor() {
	var r rect
	procGetWindowRect.Call(ui.hwnd, uintptr(unsafe.Pointer(&r)))
	work := monitorWorkArea(ui.hwnd)
	w, h := r.right-r.left, r.bottom-r.top
	x := clampSpan(work.left+(work.right-work.left-w)/2, w, work.left, work.right)
	y := clampSpan(work.top+(work.bottom-work.top-h)/2, h, work.top, work.bottom)
	procSetWindowPos.Call(ui.hwnd, 0, uintptr(x), uintptr(y), 0, 0, swpNoZOrder|swpNoActivate|swpNoSize)
}

// syncWebViewBounds 让 WebView2 控制器的 Bounds 等于当前客户区（物理像素），并告知窗口位置变化。
func (ui *webUI) syncWebViewBounds() {
	if ui.chromium == nil || ui.chromium.GetController() == nil {
		return
	}
	ui.chromium.Resize()
	_ = ui.chromium.NotifyParentWindowPositionChanged()
}

// updateIcons 按 dpi 重新加载标题栏 / Alt+Tab 图标，避免高 DPI 显示器上把小图标拉糊。
func (ui *webUI) updateIcons(dpi uint32) {
	if dpi != 0 && dpi != ui.iconDPI {
		old := ui.icons
		ui.icons = loadAppIcons(ui.hInstance, dpi)
		ui.iconDPI = dpi
		setWindowIcons(ui.hwnd, ui.icons)
		old.release()
		return
	}
	setWindowIcons(ui.hwnd, ui.icons)
}

// logScale 在 YIQI_UI_DEBUG=1 时把 DPI / 窗口与客户区 / WebView2 Bounds / RasterizationScale 写到 stderr
// 与 %LOCALAPPDATA%\YiQi\ui-debug.log，方便真机排查；平时什么也不写。
func (ui *webUI) logScale(event string) {
	if !ui.debug {
		return
	}
	var wr, cr rect
	procGetWindowRect.Call(ui.hwnd, uintptr(unsafe.Pointer(&wr)))
	procGetClientRect.Call(ui.hwnd, uintptr(unsafe.Pointer(&cr)))
	line := fmt.Sprintf("%s %s dpi=%d sys=%d text=%.3f window=%dx%d@%d,%d client=%dx%d content=%.1fcss",
		time.Now().Format("15:04:05.000"), event, windowDPI(ui.hwnd), systemDPI(), ui.textScale,
		wr.right-wr.left, wr.bottom-wr.top, wr.left, wr.top, cr.right, cr.bottom, ui.contentCSS)
	if v, ok := ui.rasterScale(); ok {
		line += fmt.Sprintf(" raster=%.4f", v)
	}
	if ui.chromium != nil && ui.chromium.GetController() != nil {
		if b, err := ui.chromium.GetController().GetBounds(); err == nil && b != nil {
			line += fmt.Sprintf(" bounds=%d,%d-%d,%d", b.Left, b.Top, b.Right, b.Bottom)
		}
		if ctl3 := ui.chromium.GetController().GetICoreWebView2Controller3(); ctl3 != nil {
			if m, err := ctl3.GetBoundsMode(); err == nil {
				line += fmt.Sprintf(" boundsMode=%d", m)
			}
			if d, err := ctl3.GetShouldDetectMonitorScaleChanges(); err == nil {
				line += fmt.Sprintf(" detect=%v", d)
			}
		}
	}
	fmt.Fprintln(os.Stderr, line)
	if f, err := os.OpenFile(filepath.Join(filepath.Dir(webViewDataDir()), "ui-debug.log"),
		os.O_CREATE|os.O_APPEND|os.O_WRONLY, 0o600); err == nil {
		fmt.Fprintln(f, line)
		f.Close()
	}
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
			if iconic, _, _ := procIsIconic.Call(hwnd); iconic != 0 {
				procShowWindow.Call(hwnd, swRestore)
			}
			// 隐藏期间可能换了缩放（RDP 重连、拖到别的显示器、改了文本大小）：按当前显示器重算尺寸与图标再显示
			ui.updateIcons(windowDPI(hwnd))
			ui.fit(true)
			procShowWindow.Call(hwnd, swShow)
			procSetForegroundWindow.Call(hwnd)
			ui.syncWebViewBounds()
			if ui.chromium != nil {
				ui.chromium.Focus()
			}
			ui.logScale("show")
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
		// 拖到不同缩放的显示器 / RDP 重连改了缩放：采用系统建议的位置，再按新 DPI × 文本大小重算尺寸；
		// 页面缩放由 WebView2 自己跟随（ShouldDetectMonitorScaleChanges），它更新完会发 RasterizationScaleChanged 再校准一次
		sug := (*rect)(sysPtr(lParam))
		procSetWindowPos.Call(hwnd, 0, uintptr(sug.left), uintptr(sug.top),
			uintptr(sug.right-sug.left), uintptr(sug.bottom-sug.top), swpNoZOrder|swpNoActivate)
		ui.updateIcons(uint32(uint16(wParam)))
		ui.fitContent()
		procPostMessageW.Call(hwnd, wmUIRefit, 0, 0)
		ui.logScale("dpiChanged")
		return 0
	case wmUIRefit:
		if wParam == 1 {
			ui.learnTextScale() // RasterizationScaleChanged：WebView2 的值已是最新
		}
		ui.fitContent()
		ui.logScale("refit")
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
