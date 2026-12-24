//go:build windows

package main

import (
	"context"
	"encoding/json"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"sync"
	"syscall"
	"time"
	"unsafe"

	"qi/sync/client"
)

// 主进程：隐藏的消息窗口 + 托盘 + 剪贴板监听 + 同步。设置窗口在独立的 `YiQi.exe --ui` 子进程里（见 bridge.go、webui_windows.go）。

const (
	menuOpenSettings = 2001
	menuUpdate       = 2002
	menuCheckUpdate  = 2003
	menuSwitchScheme = 2004
	menuExit         = 2005
)

const (
	timerPoll       = 1
	timerUpdateAuto = 2
	timerUIStart    = 3
)

// 设置窗口子进程的退出码
const (
	uiExitNoRuntime = 3 // 没有 WebView2 运行时
	uiExitNoPage    = 4 // 找不到 desktop-ui 页面文件
)

// WebView2 运行时（Evergreen）官方下载页
const webView2DownloadURL = "https://developer.microsoft.com/microsoft-edge/webview2/"

type App struct {
	version string
	store   *client.Store
	rime    *client.RimeState
	syncer  *client.Syncer
	clip    WinClipboard
	ctx     context.Context
	cancel  context.CancelFunc

	hwnd        uintptr
	hInstance   uintptr
	icons       appIcons
	trayAdded   bool
	lastClipSeq uint32
	taskbarMsg  uint32

	mu            sync.Mutex
	scheme        client.Scheme
	hotkey        client.Hotkey
	hotkeyError   string
	status        client.Status
	serverHost    string
	pairCode      string
	inviteCode    string
	inviteExp     time.Time
	message       string
	busy          bool
	update        *client.Release
	updateMessage string
	updateBusy    bool
	checkMessage  string
	imReady       bool
	imCheckedAt   time.Time
	lastSavedID   string

	// 隔空传送：常驻主进程持有，关掉设置窗口不影响后台收发
	air *airdropHost

	// 设置窗口子进程
	uiProc     *os.Process
	uiHwnd     uintptr
	uiReady    bool
	uiSpawning bool
}

var globalApp *App

func newApp(version string) *App {
	store := client.NewStore(appDataDir())
	rime := client.NewRimeState(rimeUserDir())
	rime.EnsureUserCopies(sharedRimeDir())
	clip := WinClipboard{}
	syncer := client.NewSyncer(store.DeviceID(), clip)
	syncer.Dict = &client.DictSync{Dirs: []string{rimeUserDir()}, Trigger: syncRimeUserData}
	ctx, cancel := context.WithCancel(context.Background())
	air := newAirdropHost(ctx, "windows", appDataDir(), downloadsDir(), store.DeviceID())
	syncer.AirDrop = air.clientHost()

	a := &App{
		version:     version,
		store:       store,
		rime:        rime,
		syncer:      syncer,
		clip:        clip,
		ctx:         ctx,
		cancel:      cancel,
		scheme:      rime.Scheme(),
		hotkey:      rime.Hotkey(),
		status:      client.StatusUnpaired,
		pairCode:    store.PairCode(),
		lastClipSeq: clipboardSeq(),
		air:         air,
	}
	air.refresh = a.postRefresh
	air.saved = a.notifySaved
	air.reveal = revealInExplorer
	air.setPairing(a.pairCode)
	syncer.OnStatus = func(st client.Status) {
		a.mu.Lock()
		a.status = st
		a.serverHost = syncer.ServerHost()
		a.mu.Unlock()
		a.postRefresh()
	}
	return a
}

func (a *App) postRefresh() {
	if a.hwnd != 0 {
		procPostMessageW.Call(a.hwnd, wmRefreshUI, 0, 0)
	}
}

func (a *App) run(showWindow bool) {
	globalApp = a
	initDPIAware()
	a.hInstance = getModuleHandle()
	// 托盘与主进程窗口类图标按系统 DPI 取尺寸（任务栏通知区域按系统 DPI 绘制）
	a.icons = loadAppIcons(a.hInstance, systemDPI())
	a.taskbarMsg = registerWindowMessage("TaskbarCreated")

	// 主进程窗口永远隐藏，只用来收托盘、剪贴板、定时器与设置窗口子进程的消息；
	// 类名保持 YiQiSettingsWindow，单实例唤起（main.go）按它查找。
	className := u16("YiQiSettingsWindow")
	wc := wndClassExW{
		cbSize:        uint32(unsafe.Sizeof(wndClassExW{})),
		lpfnWndProc:   syscall.NewCallback(wndProc),
		hInstance:     a.hInstance,
		hIcon:         a.icons.big,
		hIconSm:       a.icons.small,
		lpszClassName: className,
	}
	procRegisterClassExW.Call(uintptr(unsafe.Pointer(&wc)))
	a.hwnd, _, _ = procCreateWindowExW.Call(
		0, uintptr(unsafe.Pointer(className)), uintptr(unsafe.Pointer(u16("一炁输入法"))),
		wsOverlapped, 0, 0, 0, 0, 0, 0, a.hInstance, 0,
	)
	// UIPI 纵深防御：一炁被以管理员身份启动时，普通权限的再次启动 / 输入法设置入口仍能唤起设置窗，
	// 资源管理器（普通权限）重启后的 TaskbarCreated 广播也能收到，托盘图标会自动放回。
	allowMessageThroughUIPI(a.hwnd, wmShowSettings)
	allowMessageThroughUIPI(a.hwnd, a.taskbarMsg)

	a.addTrayIcon()
	procAddClipboardListener.Call(a.hwnd)
	procSetTimer.Call(a.hwnd, timerPoll, 1000, 0)
	procSetTimer.Call(a.hwnd, timerUpdateAuto, 6*3600*1000, 0)

	go probeGlyphs(a.ctx)
	go a.syncer.Start(a.ctx)
	a.syncer.Configure(a.pairCode)
	a.checkUpdate(false)

	if showWindow {
		a.showSettings()
	}

	var m msg
	for {
		r, _, _ := procGetMessageW.Call(uintptr(unsafe.Pointer(&m)), 0, 0, 0)
		if int32(r) <= 0 {
			break
		}
		procTranslateMessage.Call(uintptr(unsafe.Pointer(&m)))
		procDispatchMessageW.Call(uintptr(unsafe.Pointer(&m)))
	}
	a.quitUI()
	a.removeTrayIcon()
	a.cancel()
}

// ---------- 状态快照 ----------

func (a *App) imReadyCached() bool {
	a.mu.Lock()
	if time.Since(a.imCheckedAt) < 3*time.Second {
		ready := a.imReady
		a.mu.Unlock()
		return ready
	}
	a.mu.Unlock()
	ready := profileHasYiQi(keyboardProfileNames())
	a.mu.Lock()
	a.imReady = ready
	a.imCheckedAt = time.Now()
	a.mu.Unlock()
	return ready
}

func (a *App) snapshot() uiState {
	imReady := a.imReadyCached()
	a.mu.Lock()
	expired := a.inviteCode != "" && time.Now().After(a.inviteExp)
	a.mu.Unlock()
	if expired {
		a.stopInvite() // 不在持锁时调用同步器，避免与它的状态回调互相等待
	}
	a.mu.Lock()
	defer a.mu.Unlock()
	left := 0
	if a.inviteCode != "" {
		left = max(0, int(time.Until(a.inviteExp).Seconds()))
	}
	s := uiState{
		Version:           a.version,
		Platform:          "windows",
		Scheme:            uiScheme(a.scheme),
		HotkeyLabel:       a.hotkey.Label,
		HotkeyIsDefault:   a.hotkey.Equal(client.DefaultHotkey),
		HotkeyError:       a.hotkeyError,
		SchemeNote:        windowsSchemeNote,
		IMReady:           imReady,
		Status:            string(a.status),
		StatusLabel:       a.status.Label(),
		ServerHost:        a.serverHost,
		Paired:            a.pairCode != "",
		InviteCode:        a.inviteCode,
		InviteSecondsLeft: left,
		Busy:              a.busy,
		Message:           a.message,
		UpdateMessage:     a.updateMessage,
		UpdateBusy:        a.updateBusy,
		CheckMessage:      a.checkMessage,
		BetaUpdates:       a.store.BetaUpdates(),
	}
	if a.update != nil {
		s.UpdateVersion = a.update.Version
	}
	if !imReady {
		s.IMGuide = windowsGuide()
	}
	s.AirDrop = a.air.view(a.pairCode != "", a.status == client.StatusConnected)
	return s
}

// pushState 把完整快照发给设置窗口子进程（子进程自己只把变化的字段交给页面），并刷新托盘提示。
func (a *App) pushState() {
	a.mu.Lock()
	scheme := a.scheme
	a.mu.Unlock()
	a.updateTrayTip(scheme)
	if a.uiHwnd == 0 || !a.uiReady {
		return
	}
	b, _ := json.Marshal(a.snapshot())
	if !sendCopyData(a.uiHwnd, a.hwnd, copyState, b, 2000) {
		// 子进程无响应或已退出；等它的退出通知再处理
		return
	}
}

// ---------- 页面动作 ----------

// handleUIAction C2, C3, C7: 执行设置页发来的语义动作（desktop-ui/BRIDGE.md 第 3 节），之后立即回发快照。
func (a *App) handleUIAction(act uiAction) {
	switch act.Action {
	case "chooseScheme":
		if sc, ok := schemeFromUI(act.Scheme); ok {
			a.chooseScheme(sc)
		}
	case "recordHotkey":
		// Windows 上切换快捷键由一炁输入法本体（Rime）处理，主进程没有注册全局热键，无需临时让出；
		// 进入录制时清掉上次的错误提示。页面里浏览器快捷键已整体关闭（webui_windows.go），录制不会被拦截。
		if act.Active {
			a.setHotkeyError("")
		}
	case "setHotkey":
		h, reason := HotkeyFromCode(act.Code, act.Ctrl, act.Alt, act.Shift, act.Meta)
		if reason != "" {
			a.setHotkeyError(reason)
			break
		}
		if err := a.rime.SetHotkey(h); err != nil {
			a.setHotkeyError("保存快捷键失败：" + err.Error())
			break
		}
		a.mu.Lock()
		a.hotkey = h
		a.hotkeyError = ""
		a.mu.Unlock()
	case "resetHotkey":
		_ = a.rime.SetHotkey(client.DefaultHotkey)
		a.mu.Lock()
		a.hotkey = client.DefaultHotkey
		a.hotkeyError = ""
		a.mu.Unlock()
	case "join", "register":
		a.pair(act.Action == "register", act.Server, act.Pair)
	case "startInvite":
		a.startInvite()
	case "stopInvite":
		a.stopInvite()
	case "leave":
		a.leaveGroup() // 页面已做二次确认
	case "checkUpdate":
		a.checkUpdate(true)
	case "installUpdate":
		a.installUpdate()
	case "setBetaUpdates":
		a.store.SetBetaUpdates(act.Enabled)
		a.checkUpdate(true)
	case "openImSettings":
		shellOpen("ms-settings:regionlanguage")
		a.mu.Lock()
		a.imCheckedAt = time.Time{}
		a.mu.Unlock()
	default:
		// 隔空传送动作（airdropPick / airdropDrop 已在设置窗口子进程里换成原生文件，不会到这里）
		a.air.handleAction(act.Action, act.DeviceID, act.TransferID, act.Token, act.Name, act.Seq)
	}
	a.pushState()
}

func (a *App) setHotkeyError(s string) {
	a.mu.Lock()
	a.hotkeyError = s
	a.mu.Unlock()
}

func (a *App) chooseScheme(s client.Scheme) {
	notifyInputMethodScheme(a.rime, s)
	a.mu.Lock()
	a.scheme = s
	a.mu.Unlock()
}

func (a *App) pair(register bool, srv, code string) {
	a.mu.Lock()
	if a.busy {
		a.mu.Unlock()
		return
	}
	a.busy = true
	if register {
		a.message = "正在注册…"
	} else {
		a.message = "正在加入…"
	}
	a.mu.Unlock()

	go func() {
		var pairCode string
		var err error
		if register {
			pairCode, err = client.Register(a.ctx, nil, srv, code)
		} else {
			pairCode, err = client.Join(a.ctx, nil, srv, code)
		}
		a.mu.Lock()
		a.busy = false
		if err != nil {
			a.message = err.Error()
		} else {
			_ = a.store.SetPairCode(pairCode)
			a.pairCode = pairCode
			a.message = ""
		}
		a.mu.Unlock()
		if err == nil {
			a.air.setPairing(pairCode)
			a.syncer.Configure(pairCode)
		}
		a.postRefresh()
	}()
}

func (a *App) startInvite() {
	code, exp, err := a.syncer.StartInvite()
	a.mu.Lock()
	if err != nil {
		a.message = err.Error()
	} else {
		a.inviteCode = code
		a.inviteExp = exp
		a.message = ""
	}
	a.mu.Unlock()
}

func (a *App) stopInvite() {
	a.syncer.StopInvite()
	a.mu.Lock()
	a.inviteCode = ""
	a.inviteExp = time.Time{}
	a.mu.Unlock()
}

func (a *App) leaveGroup() {
	a.stopInvite()
	_ = a.store.SetPairCode("")
	a.mu.Lock()
	a.pairCode = ""
	a.serverHost = ""
	a.message = ""
	a.mu.Unlock()
	a.air.setPairing("")
	a.syncer.Configure("")
}

func (a *App) checkUpdate(manual bool) {
	if manual {
		a.mu.Lock()
		a.checkMessage = "正在检查…"
		a.mu.Unlock()
		a.postRefresh()
	}
	go func() {
		rel, ok := client.CheckUpdate(a.ctx, nil, "", a.version, "YiQi-Windows-Setup.exe", a.store.BetaUpdates())
		a.mu.Lock()
		a.update = rel
		if manual || a.checkMessage == "正在检查…" {
			if rel != nil {
				a.checkMessage = ""
			} else if ok {
				a.checkMessage = "已是最新版本"
			} else {
				a.checkMessage = "暂时无法检查更新，请稍后再试"
			}
		}
		a.mu.Unlock()
		if rel != nil {
			a.store.SetUpdateAvailable(rel.Version)
		} else {
			a.store.SetUpdateAvailable("")
		}
		a.postRefresh()
	}()
}

func (a *App) installUpdate() {
	a.mu.Lock()
	rel := a.update
	if rel == nil || a.updateBusy {
		a.mu.Unlock()
		return
	}
	a.updateBusy = true
	a.updateMessage = fmt.Sprintf("正在下载 %s…", rel.Version)
	a.mu.Unlock()

	go func() {
		dest := filepath.Join(os.TempDir(), fmt.Sprintf("YiQi-%s-Setup.exe", rel.Version))
		err := client.DownloadRelease(a.ctx, nil, *rel, dest)
		a.mu.Lock()
		a.updateBusy = false
		if err != nil {
			a.updateMessage = fmt.Sprintf("下载失败：%v，请稍后重试。", err)
		} else {
			a.updateMessage = "安装程序已打开，按提示完成安装即可。"
		}
		a.mu.Unlock()
		if err == nil {
			shellOpen(dest)
		}
		a.postRefresh()
	}()
}

// ---------- 设置窗口子进程 ----------

// showSettings 打开设置窗口：子进程已在运行就让它显示并重发完整快照，否则启动一个。
func (a *App) showSettings() {
	a.checkUpdate(false)
	if a.uiProc != nil && a.uiHwnd != 0 {
		if ok, _, _ := procIsWindow.Call(a.uiHwnd); ok != 0 {
			procAllowSetForegroundWindow.Call(uintptr(a.uiProc.Pid))
			if sendCopyData(a.uiHwnd, a.hwnd, copyShow, nil, 2000) {
				a.pushState()
				return
			}
		}
	}
	a.spawnUI()
}

func (a *App) spawnUI() {
	if a.uiSpawning || a.uiProc != nil {
		return
	}
	exe, err := os.Executable()
	if err != nil {
		return
	}
	cmd := exec.Command(exe, "--ui", strconv.FormatUint(uint64(a.hwnd), 10))
	if err := cmd.Start(); err != nil {
		a.showWebViewHelp("设置窗口没能启动：" + err.Error())
		return
	}
	a.uiProc = cmd.Process
	a.uiSpawning = true
	a.uiReady = false
	a.uiHwnd = 0
	procAllowSetForegroundWindow.Call(uintptr(cmd.Process.Pid))
	// 20 秒内页面还没就绪（例如 WebView2 初始化卡住），就结束子进程并给出指引
	procSetTimer.Call(a.hwnd, timerUIStart, 20000, 0)
	go func(p *os.Process) {
		st, _ := p.Wait()
		code := -1
		if st != nil {
			code = st.ExitCode()
		}
		procPostMessageW.Call(a.hwnd, wmUIExited, uintptr(uint32(code)), uintptr(p.Pid))
	}(cmd.Process)
}

func (a *App) onUIExited(code int, pid int) {
	if a.uiProc == nil || a.uiProc.Pid != pid {
		return
	}
	wasReady := a.uiReady
	a.uiProc = nil
	a.uiHwnd = 0
	a.uiReady = false
	a.uiSpawning = false
	procKillTimer.Call(a.hwnd, timerUIStart)
	a.stopInvite()
	switch {
	case code == uiExitNoRuntime:
		a.showWebViewHelp("打开设置窗口需要 Microsoft Edge WebView2 运行时（Windows 11 与大多数 Windows 10 已自带），这台电脑上没有找到。")
	case code == uiExitNoPage:
		procMessageBoxW.Call(0,
			uintptr(unsafe.Pointer(u16("找不到一炁设置页面文件，请重新安装一炁输入法。\n\n输入法与剪贴板同步不受影响，右键任务栏的一炁图标也可以切换小鹤双拼 / 全拼。"))),
			uintptr(unsafe.Pointer(u16("一炁输入法"))), mbOK|mbIconWarning|mbSetForeground)
	case code != 0 && !wasReady:
		a.showWebViewHelp("设置窗口没能启动（WebView2 初始化失败）。重新安装 Microsoft Edge WebView2 运行时通常可以解决。")
	}
}

// showWebViewHelp C1: WebView2 不可用时的兜底：托盘与同步照常工作，引导用户安装官方运行时。
func (a *App) showWebViewHelp(reason string) {
	text := reason + "\n\n是否现在打开微软官方下载页？安装完成后，再点一次任务栏的一炁图标即可打开设置。\n\n在此之前，一炁输入法与剪贴板同步照常工作，右键任务栏的一炁图标也可以切换小鹤双拼 / 全拼。"
	r, _, _ := procMessageBoxW.Call(0, uintptr(unsafe.Pointer(u16(text))), uintptr(unsafe.Pointer(u16("一炁输入法"))),
		mbYesNo|mbIconInformation|mbSetForeground)
	if r == idYes {
		shellOpen(webView2DownloadURL)
	}
}

func (a *App) onCopyData(kind uintptr, from uintptr, data []byte) {
	switch kind {
	case copyHello:
		a.uiHwnd = from
	case copyReady:
		a.uiHwnd = from
		a.uiReady = true
		a.uiSpawning = false
		procKillTimer.Call(a.hwnd, timerUIStart)
		a.pushState()
	case copyAction:
		if act, ok := parseUIAction(data); ok {
			a.handleUIAction(act)
		}
	case copyPicked:
		a.onPickedFile(from, data)
		a.pushState()
	}
}

func (a *App) quitUI() {
	if a.uiProc == nil {
		return
	}
	if a.uiHwnd == 0 || !sendCopyData(a.uiHwnd, a.hwnd, copyQuit, nil, 1000) {
		_ = a.uiProc.Kill()
	}
}

func (a *App) uiVisible() bool {
	if a.uiHwnd == 0 {
		return false
	}
	v, _, _ := procIsWindowVisible.Call(a.uiHwnd)
	return v != 0
}

// ---------- 托盘 ----------

func (a *App) trayData(flags uint32) notifyIconDataW {
	var nid notifyIconDataW
	nid.cbSize = uint32(unsafe.Sizeof(nid))
	nid.hWnd = a.hwnd
	nid.uID = 1
	nid.uFlags = flags
	return nid
}

// addTrayIcon 放托盘图标。开机早期资源管理器还没就绪时 NIM_ADD 会失败：此时不标记成功，
// timerPoll 每秒重试直到放上；图标已存在（例如 TaskbarCreated 与重试撞在一起）时 NIM_ADD 失败但 NIM_MODIFY 成功，同样算放好。
func (a *App) addTrayIcon() bool {
	a.mu.Lock()
	scheme := a.scheme
	a.mu.Unlock()
	nid := a.trayData(nifMessage | nifIcon | nifTip)
	nid.uCallbackMessage = wmTray
	nid.hIcon = a.icons.small
	tip, _ := syscall.UTF16FromString("一炁输入法（" + scheme.Title() + "）")
	copy(nid.szTip[:len(nid.szTip)-1], tip)
	ok, _, _ := procShellNotifyIconW.Call(nimAdd, uintptr(unsafe.Pointer(&nid)))
	if ok == 0 {
		ok, _, _ = procShellNotifyIconW.Call(nimModify, uintptr(unsafe.Pointer(&nid)))
	}
	a.trayAdded = ok != 0
	return a.trayAdded
}

func (a *App) updateTrayTip(scheme client.Scheme) {
	if !a.trayAdded {
		return
	}
	nid := a.trayData(nifTip)
	tip, _ := syscall.UTF16FromString("一炁输入法（" + scheme.Title() + "）")
	copy(nid.szTip[:len(nid.szTip)-1], tip)
	procShellNotifyIconW.Call(nimModify, uintptr(unsafe.Pointer(&nid)))
}

func (a *App) removeTrayIcon() {
	if !a.trayAdded {
		return
	}
	nid := a.trayData(0)
	procShellNotifyIconW.Call(nimDelete, uintptr(unsafe.Pointer(&nid)))
	a.trayAdded = false
}

func (a *App) showTrayMenu() {
	menu, _, _ := procCreatePopupMenu.Call()
	defer procDestroyMenu.Call(menu)

	procAppendMenuW.Call(menu, mfString, menuOpenSettings, uintptr(unsafe.Pointer(u16("一炁输入法设置…"))))
	a.mu.Lock()
	upd := a.update
	scheme := a.scheme
	hk := a.hotkey.Label
	a.mu.Unlock()
	if upd != nil {
		label := fmt.Sprintf("有新版本 %s，点此更新…", upd.Version)
		procAppendMenuW.Call(menu, mfString, menuUpdate, uintptr(unsafe.Pointer(u16(label))))
	}
	procAppendMenuW.Call(menu, mfString, menuCheckUpdate, uintptr(unsafe.Pointer(u16("检查更新…"))))
	procAppendMenuW.Call(menu, mfSeparator, 0, 0)
	nextTitle := "全拼"
	if scheme == client.SchemeQuanpin {
		nextTitle = "小鹤双拼"
	}
	procAppendMenuW.Call(menu, mfString, menuSwitchScheme, uintptr(unsafe.Pointer(u16(fmt.Sprintf("切换至%s（%s）", nextTitle, hk)))))
	procAppendMenuW.Call(menu, mfSeparator, 0, 0)
	procAppendMenuW.Call(menu, mfString, menuExit, uintptr(unsafe.Pointer(u16("退出"))))

	var pt point
	procGetCursorPos.Call(uintptr(unsafe.Pointer(&pt)))
	procSetForegroundWindow.Call(a.hwnd)
	cmd, _, _ := procTrackPopupMenu.Call(menu, tpmRightButton|tpmBottomAlign|tpmReturnCmd, uintptr(pt.x), uintptr(pt.y), 0, a.hwnd, 0)
	procPostMessageW.Call(a.hwnd, 0, 0, 0) // 让菜单在点到别处时正常关闭
	switch cmd {
	case menuOpenSettings, menuUpdate:
		a.showSettings()
	case menuCheckUpdate:
		a.showSettings()
		a.checkUpdate(true)
	case menuSwitchScheme:
		a.chooseScheme(scheme.Toggle())
		a.pushState()
	case menuExit:
		procDestroyWindow.Call(a.hwnd)
	}
}

// ---------- 窗口过程 ----------

func wndProc(hwnd uintptr, umsg uint32, wParam, lParam uintptr) uintptr {
	a := globalApp
	if a == nil {
		r, _, _ := procDefWindowProcW.Call(hwnd, uintptr(umsg), wParam, lParam)
		return r
	}
	if a.taskbarMsg != 0 && umsg == a.taskbarMsg {
		// 资源管理器重启后重新放回托盘图标
		a.trayAdded = false
		a.addTrayIcon()
		return 0
	}
	switch umsg {
	case wmShowSettings:
		a.showSettings()
		return 0
	case wmRefreshUI:
		a.pushState()
		return 0
	case wmCopyData:
		kind, data := readCopyData(lParam)
		a.onCopyData(kind, wParam, data)
		return 1
	case wmUIExited:
		a.onUIExited(int(int32(uint32(wParam))), int(lParam))
		return 0
	case wmClipboardUpd:
		seq := clipboardSeq()
		if seq != a.lastClipSeq {
			a.lastClipSeq = seq
			if text, err := a.clip.Read(); err == nil && text != "" {
				a.syncer.OnLocalCopy(text)
			}
		}
		return 0
	case wmTimer:
		switch wParam {
		case timerPoll:
			if !a.trayAdded {
				a.addTrayIcon() // 开机早期资源管理器未就绪：每秒重试，直到托盘图标放上
			}
			cur := a.rime.Scheme()
			a.mu.Lock()
			changed := a.scheme != cur
			a.scheme = cur
			a.mu.Unlock()
			// 设置窗口打开时每秒刷新（邀请倒计时、连接状态、下载进度、输入法是否已启用）
			if changed || a.uiVisible() {
				a.pushState()
			}
		case timerUpdateAuto:
			a.checkUpdate(false)
		case timerUIStart:
			procKillTimer.Call(hwnd, timerUIStart)
			if a.uiProc != nil && !a.uiReady {
				_ = a.uiProc.Kill() // 退出通知里会给出 WebView2 指引
			}
		}
		return 0
	case wmTray:
		switch lParam {
		case wmLButtonDblClk, wmLButtonUp:
			a.showSettings()
		case wmRButtonUp:
			a.showTrayMenu()
		case ninBalloonUserClick:
			a.onBalloonClick() // 点「文件已保存」通知：在资源管理器中定位
		}
		return 0
	case wmClose:
		return 0 // 主进程窗口不响应关闭；退出走托盘菜单
	case wmDestroy:
		procKillTimer.Call(hwnd, timerPoll)
		procKillTimer.Call(hwnd, timerUpdateAuto)
		procPostQuitMessage.Call(0)
		return 0
	}
	r, _, _ := procDefWindowProcW.Call(hwnd, uintptr(umsg), wParam, lParam)
	return r
}
