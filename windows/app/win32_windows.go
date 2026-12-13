//go:build windows

package main

import (
	"errors"
	"syscall"
	"time"
	"unicode/utf16"
	"unsafe"
)

var (
	user32                       = syscall.NewLazyDLL("user32.dll")
	kernel32                     = syscall.NewLazyDLL("kernel32.dll")
	gdi32                        = syscall.NewLazyDLL("gdi32.dll")
	shell32                      = syscall.NewLazyDLL("shell32.dll")
	dwmapi                       = syscall.NewLazyDLL("dwmapi.dll")
	advapi32                     = syscall.NewLazyDLL("advapi32.dll")
	procRegisterClassExW         = user32.NewProc("RegisterClassExW")
	procCreateWindowExW          = user32.NewProc("CreateWindowExW")
	procDestroyWindow            = user32.NewProc("DestroyWindow")
	procDefWindowProcW           = user32.NewProc("DefWindowProcW")
	procShowWindow               = user32.NewProc("ShowWindow")
	procSetForegroundWindow      = user32.NewProc("SetForegroundWindow")
	procAllowSetForegroundWindow = user32.NewProc("AllowSetForegroundWindow")
	procGetMessageW              = user32.NewProc("GetMessageW")
	procTranslateMessage         = user32.NewProc("TranslateMessage")
	procDispatchMessageW         = user32.NewProc("DispatchMessageW")
	procPostQuitMessage          = user32.NewProc("PostQuitMessage")
	procPostMessageW             = user32.NewProc("PostMessageW")
	procSendMessageTimeoutW      = user32.NewProc("SendMessageTimeoutW")
	procSetTimer                 = user32.NewProc("SetTimer")
	procKillTimer                = user32.NewProc("KillTimer")
	procMessageBoxW              = user32.NewProc("MessageBoxW")
	procFindWindowW              = user32.NewProc("FindWindowW")
	procIsWindow                 = user32.NewProc("IsWindow")
	procIsWindowVisible          = user32.NewProc("IsWindowVisible")
	procIsIconic                 = user32.NewProc("IsIconic")
	procRegisterWindowMessageW   = user32.NewProc("RegisterWindowMessageW")
	procLoadCursorW              = user32.NewProc("LoadCursorW")
	procLoadIconW                = user32.NewProc("LoadIconW")
	procLoadImageW               = user32.NewProc("LoadImageW")
	procDestroyIcon              = user32.NewProc("DestroyIcon")
	procGetSystemMetrics         = user32.NewProc("GetSystemMetrics")
	procGetSystemMetricsForDpi   = user32.NewProc("GetSystemMetricsForDpi")
	procSendMessageW             = user32.NewProc("SendMessageW")
	procChangeWindowMsgFilterEx  = user32.NewProc("ChangeWindowMessageFilterEx")
	procGetWindowThreadProcessId = user32.NewProc("GetWindowThreadProcessId")
	procSetWindowPos             = user32.NewProc("SetWindowPos")
	procGetWindowRect            = user32.NewProc("GetWindowRect")
	procGetClientRect            = user32.NewProc("GetClientRect")
	procFillRect                 = user32.NewProc("FillRect")
	procInvalidateRect           = user32.NewProc("InvalidateRect")
	procAdjustWindowRectEx       = user32.NewProc("AdjustWindowRectEx")
	procAdjustWindowRectExForDpi = user32.NewProc("AdjustWindowRectExForDpi")
	procGetDpiForSystem          = user32.NewProc("GetDpiForSystem")
	procGetDpiForWindow          = user32.NewProc("GetDpiForWindow")
	procSetProcessDpiAwareCtx    = user32.NewProc("SetProcessDpiAwarenessContext")
	procMonitorFromWindow        = user32.NewProc("MonitorFromWindow")
	procGetMonitorInfoW          = user32.NewProc("GetMonitorInfoW")
	procCreatePopupMenu          = user32.NewProc("CreatePopupMenu")
	procAppendMenuW              = user32.NewProc("AppendMenuW")
	procTrackPopupMenu           = user32.NewProc("TrackPopupMenu")
	procDestroyMenu              = user32.NewProc("DestroyMenu")
	procGetCursorPos             = user32.NewProc("GetCursorPos")
	procAddClipboardListener     = user32.NewProc("AddClipboardFormatListener")
	procOpenClipboard            = user32.NewProc("OpenClipboard")
	procCloseClipboard           = user32.NewProc("CloseClipboard")
	procEmptyClipboard           = user32.NewProc("EmptyClipboard")
	procGetClipboardData         = user32.NewProc("GetClipboardData")
	procSetClipboardData         = user32.NewProc("SetClipboardData")
	procIsClipboardFormatAvail   = user32.NewProc("IsClipboardFormatAvailable")
	procGetClipboardSeqNum       = user32.NewProc("GetClipboardSequenceNumber")
	procCreateSolidBrush         = gdi32.NewProc("CreateSolidBrush")
	procDeleteObject             = gdi32.NewProc("DeleteObject")
	procGetModuleHandleW         = kernel32.NewProc("GetModuleHandleW")
	procCreateMutexW             = kernel32.NewProc("CreateMutexW")
	procGlobalAlloc              = kernel32.NewProc("GlobalAlloc")
	procGlobalLock               = kernel32.NewProc("GlobalLock")
	procGlobalUnlock             = kernel32.NewProc("GlobalUnlock")
	procGlobalFree               = kernel32.NewProc("GlobalFree")
	procShellExecuteW            = shell32.NewProc("ShellExecuteW")
	procShellNotifyIconW         = shell32.NewProc("Shell_NotifyIconW")
	procDwmSetWindowAttribute    = dwmapi.NewProc("DwmSetWindowAttribute")
	procRegOpenKeyExW            = advapi32.NewProc("RegOpenKeyExW")
	procRegQueryValueExW         = advapi32.NewProc("RegQueryValueExW")
	procRegEnumKeyExW            = advapi32.NewProc("RegEnumKeyExW")
	procRegEnumValueW            = advapi32.NewProc("RegEnumValueW")
	procRegCloseKey              = advapi32.NewProc("RegCloseKey")
)

const (
	cfUnicodeText     = 13
	gmemMoveable      = 0x0002
	wmMove            = 0x0003
	wmSize            = 0x0005
	wmDestroy         = 0x0002
	wmSetFocus        = 0x0007
	wmSetIcon         = 0x0080
	wmClose           = 0x0010
	wmEraseBkgnd      = 0x0014
	wmSettingChange   = 0x001A
	wmCopyData        = 0x004A
	wmTimer           = 0x0113
	wmDpiChanged      = 0x02E0
	wmClipboardUpd    = 0x031D
	wmApp             = 0x8000
	wmTray            = wmApp + 1
	wmRefreshUI       = wmApp + 2
	wmShowSettings    = wmApp + 3
	wmUIExited        = wmApp + 4
	wmUIDispatch      = wmApp + 10
	wmUIApplyState    = wmApp + 11
	wmUIReload        = wmApp + 12
	wmUIRefit         = wmApp + 13
	wmLButtonUp       = 0x0202
	wmLButtonDblClk   = 0x0203
	wmRButtonUp       = 0x0205
	swHide            = 0
	swShow            = 5
	swRestore         = 9
	wsOverlapped      = 0x00000000
	wsCaption         = 0x00C00000
	wsSysMenu         = 0x00080000
	wsMinimizeBox     = 0x00020000
	swpNoSize         = 0x0001
	swpNoZOrder       = 0x0004
	swpNoActivate     = 0x0010
	smtoAbortIfHung   = 0x0002
	mbOK              = 0x00000000
	mbYesNo           = 0x00000004
	mbIconWarning     = 0x00000030
	mbIconInformation = 0x00000040
	mbSetForeground   = 0x00010000
	idYes             = 6
	nimAdd            = 0x00000000
	nimModify         = 0x00000001
	nimDelete         = 0x00000002
	nifMessage        = 0x00000001
	nifIcon           = 0x00000002
	nifTip            = 0x00000004
	mfString          = 0x00000000
	mfSeparator       = 0x00000800
	tpmRightButton    = 0x0002
	tpmBottomAlign    = 0x0020
	tpmReturnCmd      = 0x0100
	idcArrow          = 32512
	idiApplication    = 32512
	imageIcon         = 1
	iconSmall         = 0
	iconBig           = 1
	smCxIcon          = 11
	smCyIcon          = 12
	smCxSmIcon        = 49
	smCySmIcon        = 50
	msgfltAllow       = 1
	monitorNearest    = 2
	monitorPrimary    = 1
	hkeyCurrentUser   = 0x80000001
	keyRead           = 0x20019
	regDword          = 4
)

type wndClassExW struct {
	cbSize        uint32
	style         uint32
	lpfnWndProc   uintptr
	cbClsExtra    int32
	cbWndExtra    int32
	hInstance     uintptr
	hIcon         uintptr
	hCursor       uintptr
	hbrBackground uintptr
	lpszMenuName  *uint16
	lpszClassName *uint16
	hIconSm       uintptr
}

type point struct{ x, y int32 }

type rect struct{ left, top, right, bottom int32 }

type msg struct {
	hwnd    uintptr
	message uint32
	wParam  uintptr
	lParam  uintptr
	time    uint32
	pt      point
}

// notifyIconDataW 是完整的 NOTIFYICONDATAW（Vista 起的布局），cbSize 取整个结构体大小，
// 不再用截断结构体让 Shell 去猜版本。
type notifyIconDataW struct {
	cbSize           uint32
	hWnd             uintptr
	uID              uint32
	uFlags           uint32
	uCallbackMessage uint32
	hIcon            uintptr
	szTip            [128]uint16
	dwState          uint32
	dwStateMask      uint32
	szInfo           [256]uint16
	uVersion         uint32
	szInfoTitle      [64]uint16
	dwInfoFlags      uint32
	guidItem         [16]byte
	hBalloonIcon     uintptr
}

type monitorInfo struct {
	cbSize    uint32
	rcMonitor rect
	rcWork    rect
	dwFlags   uint32
}

// copyDataStruct 是 WM_COPYDATA 的 COPYDATASTRUCT。
type copyDataStruct struct {
	dwData uintptr
	cbData uint32
	lpData uintptr
}

// sysPtr 把 Win32 API 交回来的地址（消息参数、GlobalLock 结果等，不归 Go 管理的内存）转成指针。
func sysPtr(p uintptr) unsafe.Pointer {
	return *(*unsafe.Pointer)(unsafe.Pointer(&p))
}

func u16(s string) *uint16 {
	p, _ := syscall.UTF16PtrFromString(s)
	return p
}

func getModuleHandle() uintptr {
	h, _, _ := procGetModuleHandleW.Call(0)
	return h
}

// initDPIAware 声明每显示器 DPI 感知（V2），设置窗口在 125% / 150% / 200% 缩放和跨显示器拖动时都保持清晰。
func initDPIAware() {
	if procSetProcessDpiAwareCtx.Find() == nil {
		const perMonitorV2 = ^uintptr(3) // (DPI_AWARENESS_CONTEXT)-4
		procSetProcessDpiAwareCtx.Call(perMonitorV2)
	}
}

// appIcons 是按指定 DPI 的系统图标尺寸分别加载的大 / 小图标（资源 ID 1，由 .syso 嵌入 windows/icons/YiQi.ico）。
// 32px 大图标不会被缩成 16px 糊掉；资源缺失时回退系统默认图标（共享句柄，不销毁）。
type appIcons struct {
	big, small       uintptr
	ownBig, ownSmall bool
}

func systemMetric(index int, dpi uint32) int32 {
	if dpi != 0 && procGetSystemMetricsForDpi.Find() == nil {
		if v, _, _ := procGetSystemMetricsForDpi.Call(uintptr(index), uintptr(dpi)); v != 0 {
			return int32(v)
		}
	}
	v, _, _ := procGetSystemMetrics.Call(uintptr(index))
	return int32(v)
}

func loadIconSized(hInstance uintptr, cx, cy int32) uintptr {
	h, _, _ := procLoadImageW.Call(hInstance, 1, imageIcon, uintptr(cx), uintptr(cy), 0)
	return h
}

func loadAppIcons(hInstance uintptr, dpi uint32) appIcons {
	var ic appIcons
	ic.big = loadIconSized(hInstance, systemMetric(smCxIcon, dpi), systemMetric(smCyIcon, dpi))
	ic.ownBig = ic.big != 0
	ic.small = loadIconSized(hInstance, systemMetric(smCxSmIcon, dpi), systemMetric(smCySmIcon, dpi))
	ic.ownSmall = ic.small != 0
	if ic.big == 0 {
		ic.big, _, _ = procLoadIconW.Call(0, idiApplication)
	}
	if ic.small == 0 {
		ic.small = ic.big
	}
	return ic
}

func (ic appIcons) release() {
	if ic.ownBig && ic.big != 0 {
		procDestroyIcon.Call(ic.big)
	}
	if ic.ownSmall && ic.small != 0 {
		procDestroyIcon.Call(ic.small)
	}
}

// setWindowIcons 把标题栏 / Alt+Tab 图标换成这组图标。
func setWindowIcons(hwnd uintptr, ic appIcons) {
	procSendMessageW.Call(hwnd, wmSetIcon, iconSmall, ic.small)
	procSendMessageW.Call(hwnd, wmSetIcon, iconBig, ic.big)
}

// allowMessageThroughUIPI 让低完整性级别的进程也能把 msg 投递到 hwnd（UIPI 纵深防御）：
// 即便一炁以管理员身份运行，普通权限的开始菜单再次启动或输入法设置入口发来的唤起消息也不会被静默丢弃。
func allowMessageThroughUIPI(hwnd uintptr, msg uint32) {
	if hwnd == 0 || msg == 0 || procChangeWindowMsgFilterEx.Find() != nil {
		return
	}
	procChangeWindowMsgFilterEx.Call(hwnd, uintptr(msg), msgfltAllow, 0)
}

func windowPID(hwnd uintptr) uint32 {
	var pid uint32
	procGetWindowThreadProcessId.Call(hwnd, uintptr(unsafe.Pointer(&pid)))
	return pid
}

func registerWindowMessage(name string) uint32 {
	id, _, _ := procRegisterWindowMessageW.Call(uintptr(unsafe.Pointer(u16(name))))
	return uint32(id)
}

func systemDPI() uint32 {
	if procGetDpiForSystem.Find() == nil {
		if d, _, _ := procGetDpiForSystem.Call(); d > 0 {
			return uint32(d)
		}
	}
	return 96
}

func windowDPI(hwnd uintptr) uint32 {
	if procGetDpiForWindow.Find() == nil {
		if d, _, _ := procGetDpiForWindow.Call(hwnd); d > 0 {
			return uint32(d)
		}
	}
	return systemDPI()
}

func workAreaOf(mon uintptr) rect {
	mi := monitorInfo{cbSize: uint32(unsafe.Sizeof(monitorInfo{}))}
	if mon != 0 {
		if ok, _, _ := procGetMonitorInfoW.Call(mon, uintptr(unsafe.Pointer(&mi))); ok != 0 {
			return mi.rcWork
		}
	}
	return rect{0, 0, 1280, 800}
}

func monitorWorkArea(hwnd uintptr) rect {
	mon, _, _ := procMonitorFromWindow.Call(hwnd, monitorNearest)
	return workAreaOf(mon)
}

func primaryWorkArea() rect {
	mon, _, _ := procMonitorFromWindow.Call(0, monitorPrimary)
	return workAreaOf(mon)
}

func createBrush(r, g, b uint8) uintptr {
	h, _, _ := procCreateSolidBrush.Call(uintptr(r) | uintptr(g)<<8 | uintptr(b)<<16)
	return h
}

// setDarkTitleBar 让标题栏跟随深浅色（DWMWA_USE_IMMERSIVE_DARK_MODE，Win10 20H1 起为 20，更早的 1809–1909 为 19）。
func setDarkTitleBar(hwnd uintptr, dark bool) {
	if procDwmSetWindowAttribute.Find() != nil {
		return
	}
	v := int32(0)
	if dark {
		v = 1
	}
	if r, _, _ := procDwmSetWindowAttribute.Call(hwnd, 20, uintptr(unsafe.Pointer(&v)), 4); r != 0 {
		procDwmSetWindowAttribute.Call(hwnd, 19, uintptr(unsafe.Pointer(&v)), 4)
	}
}

func regOpen(path string) (uintptr, bool) {
	var h uintptr
	r, _, _ := procRegOpenKeyExW.Call(hkeyCurrentUser, uintptr(unsafe.Pointer(u16(path))), 0, keyRead, uintptr(unsafe.Pointer(&h)))
	return h, r == 0
}

// readAppsTheme C6: 读取「应用」深浅色（HKCU\...\Themes\Personalize\AppsUseLightTheme，0 为深色）。
func readAppsTheme() string {
	h, ok := regOpen(`Software\Microsoft\Windows\CurrentVersion\Themes\Personalize`)
	if !ok {
		return themeFromAppsUseLightTheme(0, false)
	}
	defer procRegCloseKey.Call(h)
	var typ, val uint32
	size := uint32(4)
	r, _, _ := procRegQueryValueExW.Call(h, uintptr(unsafe.Pointer(u16("AppsUseLightTheme"))), 0,
		uintptr(unsafe.Pointer(&typ)), uintptr(unsafe.Pointer(&val)), uintptr(unsafe.Pointer(&size)))
	return themeFromAppsUseLightTheme(val, r == 0 && typ == regDword)
}

// keyboardProfileNames 列出当前用户各语言下已添加的键盘条目名（HKCU\Control Panel\International\User Profile\<语言>）。
func keyboardProfileNames() []string {
	root, ok := regOpen(`Control Panel\International\User Profile`)
	if !ok {
		return nil
	}
	defer procRegCloseKey.Call(root)
	var names []string
	buf := make([]uint16, 256)
	for i := uint32(0); i < 64; i++ {
		n := uint32(len(buf))
		if r, _, _ := procRegEnumKeyExW.Call(root, uintptr(i), uintptr(unsafe.Pointer(&buf[0])), uintptr(unsafe.Pointer(&n)), 0, 0, 0, 0); r != 0 {
			break
		}
		lang := syscall.UTF16ToString(buf[:n])
		sub, ok := regOpen(`Control Panel\International\User Profile\` + lang)
		if !ok {
			continue
		}
		for j := uint32(0); j < 256; j++ {
			vn := uint32(len(buf))
			if r, _, _ := procRegEnumValueW.Call(sub, uintptr(j), uintptr(unsafe.Pointer(&buf[0])), uintptr(unsafe.Pointer(&vn)), 0, 0, 0, 0); r != 0 {
				break
			}
			names = append(names, syscall.UTF16ToString(buf[:vn]))
		}
		procRegCloseKey.Call(sub)
	}
	return names
}

// sendCopyData 用 WM_COPYDATA 把一段 UTF-8 数据同步发给另一个进程的窗口；对方无响应或超时返回 false。
// 不用 SMTO_BLOCK：等待期间仍处理对方反向发来的消息，主进程与设置窗口互相发送时不会死锁。
func sendCopyData(to, from uintptr, kind uintptr, data []byte, timeoutMs uint32) bool {
	if to == 0 {
		return false
	}
	cds := copyDataStruct{dwData: kind, cbData: uint32(len(data))}
	if len(data) > 0 {
		cds.lpData = uintptr(unsafe.Pointer(&data[0]))
	}
	var result uintptr
	r, _, _ := procSendMessageTimeoutW.Call(to, wmCopyData, from, uintptr(unsafe.Pointer(&cds)),
		smtoAbortIfHung, uintptr(timeoutMs), uintptr(unsafe.Pointer(&result)))
	return r != 0
}

// readCopyData 在 WM_COPYDATA 处理中把数据拷出来（lParam 指向的内存只在消息处理期间有效）。
func readCopyData(lParam uintptr) (uintptr, []byte) {
	if lParam == 0 {
		return 0, nil
	}
	cds := (*copyDataStruct)(sysPtr(lParam))
	if cds.cbData == 0 || cds.lpData == 0 {
		return cds.dwData, nil
	}
	src := unsafe.Slice((*byte)(sysPtr(cds.lpData)), cds.cbData)
	return cds.dwData, append([]byte(nil), src...)
}

// utf16PtrString 读取以 0 结尾的 UTF-16 字符串（最多 max 个字符）。
func utf16PtrString(p uintptr, max int) string {
	if p == 0 {
		return ""
	}
	var buf []uint16
	for i := 0; i < max; i++ {
		c := *(*uint16)(sysPtr(p + uintptr(i)*2))
		if c == 0 {
			break
		}
		buf = append(buf, c)
	}
	return string(utf16.Decode(buf))
}

func shellOpen(path string) {
	procShellExecuteW.Call(0, uintptr(unsafe.Pointer(u16("open"))), uintptr(unsafe.Pointer(u16(path))), 0, 0, swShow)
}

// WinClipboard C3: Windows 系统剪贴板读写（CF_UNICODETEXT），支持几千字长文本直接 Ctrl+V 粘贴。
type WinClipboard struct{}

func openClipboardRetry() bool {
	for i := 0; i < 8; i++ {
		r, _, _ := procOpenClipboard.Call(0)
		if r != 0 {
			return true
		}
		time.Sleep(15 * time.Millisecond)
	}
	return false
}

func (WinClipboard) Read() (string, error) {
	avail, _, _ := procIsClipboardFormatAvail.Call(cfUnicodeText)
	if avail == 0 {
		return "", nil
	}
	if !openClipboardRetry() {
		return "", errors.New("clipboard busy")
	}
	defer procCloseClipboard.Call()
	h, _, _ := procGetClipboardData.Call(cfUnicodeText)
	if h == 0 {
		return "", nil
	}
	ptr, _, _ := procGlobalLock.Call(h)
	if ptr == 0 {
		return "", nil
	}
	defer procGlobalUnlock.Call(h)
	const maxRunes = 1 << 20
	var raw []uint16
	for i := 0; i < maxRunes; i++ {
		v := *(*uint16)(sysPtr(ptr + uintptr(i)*2))
		if v == 0 {
			break
		}
		raw = append(raw, v)
	}
	return string(utf16.Decode(raw)), nil
}

func (WinClipboard) Write(text string) error {
	encoded := utf16.Encode([]rune(text))
	encoded = append(encoded, 0)
	bytesLen := uintptr(len(encoded) * 2)
	h, _, _ := procGlobalAlloc.Call(gmemMoveable, bytesLen)
	if h == 0 {
		return errors.New("GlobalAlloc failed")
	}
	ptr, _, _ := procGlobalLock.Call(h)
	if ptr == 0 {
		procGlobalFree.Call(h)
		return errors.New("GlobalLock failed")
	}
	dst := unsafe.Slice((*uint16)(sysPtr(ptr)), len(encoded))
	copy(dst, encoded)
	procGlobalUnlock.Call(h)

	if !openClipboardRetry() {
		procGlobalFree.Call(h)
		return errors.New("clipboard busy")
	}
	defer procCloseClipboard.Call()
	procEmptyClipboard.Call()
	r, _, _ := procSetClipboardData.Call(cfUnicodeText, h)
	if r == 0 {
		procGlobalFree.Call(h)
		return errors.New("SetClipboardData failed")
	}
	return nil
}

func clipboardSeq() uint32 {
	r, _, _ := procGetClipboardSeqNum.Call()
	return uint32(r)
}

var (
	procGetLastInputInfo = user32.NewProc("GetLastInputInfo")
	procGetTickCount     = kernel32.NewProc("GetTickCount")
)

func sessionIdle() bool {
	var info struct{ size, last uint32 }
	info.size = uint32(unsafe.Sizeof(info))
	ok, _, _ := procGetLastInputInfo.Call(uintptr(unsafe.Pointer(&info)))
	if ok == 0 {
		return false
	}
	now, _, _ := procGetTickCount.Call()
	return uint32(now-uintptr(info.last)) >= 15000
}
