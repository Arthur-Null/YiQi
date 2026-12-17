//go:build windows

package main

import (
	"encoding/json"
	"os"
	"os/exec"
	"path/filepath"
	"syscall"
	"unsafe"

	"github.com/wailsapp/go-webview2/pkg/edge"
)

// 隔空传送的 Windows 原生部分：系统文件对话框、WebView2 拖放取路径、下载目录、资源管理器定位、托盘气泡通知。
// 页面永远拿不到、也给不出本地路径：路径只在设置窗口子进程的原生代码里产生，经 copyPicked 交给主进程。

var (
	comdlg32                 = syscall.NewLazyDLL("comdlg32.dll")
	ole32                    = syscall.NewLazyDLL("ole32.dll")
	procGetOpenFileNameW     = comdlg32.NewProc("GetOpenFileNameW")
	procSHGetKnownFolderPath = shell32.NewProc("SHGetKnownFolderPath")
	procCoTaskMemFree        = ole32.NewProc("CoTaskMemFree")
)

const (
	ofnNoChangeDir       = 0x00000008
	ofnHideReadOnly      = 0x00000004
	ofnPathMustExist     = 0x00000800
	ofnFileMustExist     = 0x00001000
	ofnExplorer          = 0x00080000
	ofnDontAddToRecent   = 0x02000000
	ofnForceShowHidden   = 0x10000000
	nifInfo              = 0x00000010
	niifInfo             = 0x00000001
	ninBalloonUserClick  = 0x0405 // WM_USER + 5
	airdropPickBufferLen = 32768
)

type openFileNameW struct {
	lStructSize       uint32
	hwndOwner         uintptr
	hInstance         uintptr
	lpstrFilter       *uint16
	lpstrCustomFilter *uint16
	nMaxCustFilter    uint32
	nFilterIndex      uint32
	lpstrFile         *uint16
	nMaxFile          uint32
	lpstrFileTitle    *uint16
	nMaxFileTitle     uint32
	lpstrInitialDir   *uint16
	lpstrTitle        *uint16
	flags             uint32
	nFileOffset       uint16
	nFileExtension    uint16
	lpstrDefExt       *uint16
	lCustData         uintptr
	lpfnHook          uintptr
	lpTemplateName    *uint16
	pvReserved        uintptr
	dwReserved        uint32
	flagsEx           uint32
}

// pickFile 打开系统单文件选择器；取消返回空串。只能选一个已存在的文件。
func pickFile(owner uintptr) string {
	buf := make([]uint16, airdropPickBufferLen)
	filter := syscall.StringToUTF16("所有文件\x00*.*\x00\x00")
	ofn := openFileNameW{
		hwndOwner:   owner,
		lpstrFilter: &filter[0],
		lpstrFile:   &buf[0],
		nMaxFile:    uint32(len(buf)),
		lpstrTitle:  u16("选择要发送的文件"),
		flags:       ofnExplorer | ofnFileMustExist | ofnPathMustExist | ofnNoChangeDir | ofnHideReadOnly | ofnDontAddToRecent,
	}
	ofn.lStructSize = uint32(unsafe.Sizeof(ofn))
	if r, _, _ := procGetOpenFileNameW.Call(uintptr(unsafe.Pointer(&ofn))); r == 0 {
		return ""
	}
	return syscall.UTF16ToString(buf)
}

// downloadsDir 取系统实际下载目录（Known Folder FOLDERID_Downloads，用户改过位置也跟随），读不到时退回 %USERPROFILE%\Downloads。
func downloadsDir() string {
	// {374DE290-123F-4565-9164-39C4925E467B}
	id := syscall.GUID{Data1: 0x374DE290, Data2: 0x123F, Data3: 0x4565, Data4: [8]byte{0x91, 0x64, 0x39, 0xC4, 0x92, 0x5E, 0x46, 0x7B}}
	var p uintptr
	if hr, _, _ := procSHGetKnownFolderPath.Call(uintptr(unsafe.Pointer(&id)), 0, 0, uintptr(unsafe.Pointer(&p))); hr == 0 && p != 0 {
		dir := utf16PtrString(p, 32767)
		procCoTaskMemFree.Call(p)
		if dir != "" {
			return dir
		}
	}
	home, _ := os.UserHomeDir()
	return filepath.Join(home, "Downloads")
}

// revealInExplorer 在资源管理器中打开所在文件夹并选中文件（只定位，不打开、不执行）。
func revealInExplorer(path string) error {
	cmd := exec.Command("explorer.exe")
	// Windows 路径里不会出现双引号；explorer 只认 /select,"路径" 这种写法
	cmd.SysProcAttr = &syscall.SysProcAttr{CmdLine: `explorer.exe /select,"` + path + `"`}
	return cmd.Start()
}

// ---------- 主进程：托盘气泡通知 ----------

// notifySaved 弹出系统通知；点通知即在资源管理器中定位该文件。
func (a *App) notifySaved(id, name string) {
	a.mu.Lock()
	a.lastSavedID = id
	a.mu.Unlock()
	if !a.trayAdded {
		return
	}
	nid := a.trayData(nifInfo)
	nid.dwInfoFlags = niifInfo
	title, _ := syscall.UTF16FromString("一炁输入法")
	copy(nid.szInfoTitle[:len(nid.szInfoTitle)-1], title)
	body, _ := syscall.UTF16FromString("文件已保存到下载目录中的 YiQi 文件夹\n" + name + "\n点此在资源管理器中打开")
	copy(nid.szInfo[:len(nid.szInfo)-1], body)
	procShellNotifyIconW.Call(nimModify, uintptr(unsafe.Pointer(&nid)))
}

func (a *App) onBalloonClick() {
	a.mu.Lock()
	id := a.lastSavedID
	a.mu.Unlock()
	if id != "" {
		a.air.revealTransfer(id)
	}
}

// pickedFile 是设置窗口子进程原生代码交给主进程的文件：来自文件对话框或 WebView2 拖放。
type pickedFile struct {
	DeviceID string `json:"deviceId"`
	Path     string `json:"path"`
	Drop     bool   `json:"drop"`
}

func (a *App) onPickedFile(from uintptr, data []byte) {
	if from == 0 || from != a.uiHwnd {
		return // 只接受本机设置窗口子进程发来的
	}
	var p pickedFile
	if json.Unmarshal(data, &p) != nil || p.Path == "" || !filepath.IsAbs(p.Path) {
		return
	}
	if p.Drop {
		a.air.prepareDrop(p.DeviceID, p.Path)
	} else {
		a.air.send(p.DeviceID, p.Path)
	}
}

// ---------- 设置窗口子进程 ----------

// pickAndForward：页面点了「传文件」。在子进程里弹系统文件对话框，选中的路径直接交给主进程。
func (ui *webUI) pickAndForward(deviceID string) {
	path := pickFile(ui.hwnd)
	if path == "" {
		return // 取消选择不创建任务
	}
	b, _ := json.Marshal(pickedFile{DeviceID: deviceID, Path: path})
	sendCopyData(ui.host, ui.hwnd, copyPicked, b, 5000)
}

// IID_ICoreWebView2File {F2C19559-6BC1-4583-A757-90021BE9AFEC}
var iidCoreWebView2File = syscall.GUID{Data1: 0xF2C19559, Data2: 0x6BC1, Data3: 0x4583, Data4: [8]byte{0xA7, 0x57, 0x90, 0x02, 0x1B, 0xE9, 0xAF, 0xEC}}

// droppedPaths 从 postMessageWithAdditionalObjects 带来的对象里取文件路径：
// 路径由 WebView2 运行时根据用户真实的拖放给出，页面脚本只能转交 File 对象，伪造不了路径。
func droppedPaths(args *edge.ICoreWebView2WebMessageReceivedEventArgs) []string {
	objs, err := args.GetAdditionalObjects()
	if err != nil || objs == nil {
		return nil
	}
	defer objs.Release()
	n, err := objs.GetCount()
	if err != nil {
		return nil
	}
	var paths []string
	for i := uint32(0); i < n; i++ {
		v, err := objs.GetValueAtIndex(i)
		if err != nil || v == nil {
			continue
		}
		// 封装库把接口指针声明成了 *_IUnknownVtbl：它实际是 COM 对象指针，首个字是虚表地址
		obj := uintptr(unsafe.Pointer(v))
		vtbl := *(*uintptr)(sysPtr(obj))
		queryInterface := *(*uintptr)(sysPtr(vtbl))
		release := *(*uintptr)(sysPtr(vtbl + 2*unsafe.Sizeof(uintptr(0))))
		var file uintptr
		hr, _, _ := syscall.SyscallN(queryInterface, obj, uintptr(unsafe.Pointer(&iidCoreWebView2File)), uintptr(unsafe.Pointer(&file)))
		syscall.SyscallN(release, obj)
		if hr != 0 || file == 0 {
			continue
		}
		f := (*edge.ICoreWebView2File)(sysPtr(file))
		if p, err := f.GetPath(); err == nil && p != "" {
			paths = append(paths, p)
		}
		f.Release()
	}
	return paths
}

// onDropMessage：页面在设备行上松开文件。只认 airdropDrop，且必须恰好一个文件。
func (ui *webUI) onDropMessage(message string, args *edge.ICoreWebView2WebMessageReceivedEventArgs) {
	act, ok := parseUIAction([]byte(message))
	if !ok || act.Action != "airdropDrop" || act.DeviceID == "" {
		return
	}
	paths := droppedPaths(args)
	switch {
	case len(paths) == 0:
		ui.pageNote("没有读到拖入的文件，请重新拖入或点「传文件」")
		return
	case len(paths) > 1:
		ui.pageNote("一次只能发送一个文件")
		return
	}
	b, _ := json.Marshal(pickedFile{DeviceID: act.DeviceID, Path: paths[0], Drop: true})
	ui.nativeOutbox = append(ui.nativeOutbox, b)
	procPostMessageW.Call(ui.hwnd, wmUIDispatch, 0, 0)
}

// pageNote 直接在页面上提示（不经主进程）。
func (ui *webUI) pageNote(text string) {
	if ui.chromium == nil {
		return
	}
	b, _ := json.Marshal(map[string]string{"text": text})
	ui.chromium.Eval("window.yiqiAirNote && window.yiqiAirNote(" + string(b) + ".text);")
}
