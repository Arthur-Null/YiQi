//go:build windows

package main

import (
	"os"
	"syscall"
	"time"
	"unsafe"
)

var version = "1.3.1"

func main() {
	// 设置窗口子进程：由主进程以 `--ui <主进程窗口句柄>` 启动，不参与单实例互斥。
	if len(os.Args) >= 3 && os.Args[1] == "--ui" {
		runSettingsUI(os.Args[2])
		return
	}

	background := false
	forceSettings := false
	for _, arg := range os.Args[1:] {
		if arg == "--background" {
			background = true
		}
		if arg == "--settings" {
			forceSettings = true
		}
	}

	// C1: 单实例运行；再次打开一炁或从输入法菜单点设置时唤起已有窗口。
	const errorAlreadyExists = 183
	mutex, _, err := procCreateMutexW.Call(0, 1, uintptr(unsafe.Pointer(u16("Local\\YiQiAppMutex"))))
	if mutex != 0 && err == syscall.Errno(errorAlreadyExists) {
		wakeExistingInstance()
		return
	}

	ensureAutoStart()
	app := newApp(version)
	first := !app.store.Welcomed()
	if first {
		if _, err := startDeployer("/deploy"); err == nil {
			app.store.MarkWelcomed()
		}
	}
	show := forceSettings || first || app.pairCode == "" || !background
	app.run(show)
}

// wakeExistingInstance 让已在运行的一炁打开设置窗并切到最前台。
// 本进程刚由用户点击启动，拥有前台权限：先用 AllowSetForegroundWindow 把权限交给主进程与设置窗口子进程，
// 再投递唤起消息（主进程已对该消息放开 UIPI，管理员身份运行时同样收得到）。
// 主进程可能刚启动、窗口还没建好，最多等 3 秒。
func wakeExistingInstance() {
	var existing uintptr
	for i := 0; i < 30; i++ {
		existing, _, _ = procFindWindowW.Call(uintptr(unsafe.Pointer(u16("YiQiSettingsWindow"))), 0)
		if existing != 0 {
			break
		}
		time.Sleep(100 * time.Millisecond)
	}
	if existing == 0 {
		return
	}
	if pid := windowPID(existing); pid != 0 {
		procAllowSetForegroundWindow.Call(uintptr(pid))
	}
	if ui, _, _ := procFindWindowW.Call(uintptr(unsafe.Pointer(u16(uiClassName))), 0); ui != 0 {
		if pid := windowPID(ui); pid != 0 {
			procAllowSetForegroundWindow.Call(uintptr(pid))
		}
	}
	procPostMessageW.Call(existing, wmShowSettings, 0, 0)
}
