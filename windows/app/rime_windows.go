//go:build windows

package main

import (
	"os"
	"os/exec"
	"path/filepath"
	"sync"
	"syscall"
	"time"
	"unsafe"

	"qi/sync/client"
)

var (
	regCreateEx = advapi32.NewProc("RegCreateKeyExW")
	regSetValue = advapi32.NewProc("RegSetValueExW")
	regCloseKey = advapi32.NewProc("RegCloseKey")
)

func appDataDir() string {
	base := os.Getenv("APPDATA")
	if base == "" {
		home, _ := os.UserHomeDir()
		base = filepath.Join(home, "AppData", "Roaming")
	}
	return filepath.Join(base, "YiQi")
}

func rimeUserDir() string {
	return filepath.Join(appDataDir(), "Rime")
}

func exeDir() string {
	p, err := os.Executable()
	if err != nil {
		return "."
	}
	return filepath.Dir(p)
}

func sharedRimeDir() string {
	return filepath.Join(exeDir(), "data")
}

// C1: 开机自启写入当前用户的 Run 注册表项，后台常驻维护剪贴板同步。
func ensureAutoStart() {
	exe, err := os.Executable()
	if err != nil {
		return
	}
	const hkcu = 0x80000001
	const keyWrite = 0x20006
	subKey, _ := syscall.UTF16PtrFromString(`Software\Microsoft\Windows\CurrentVersion\Run`)
	var hKey uintptr
	r, _, _ := regCreateEx.Call(
		hkcu,
		uintptr(unsafe.Pointer(subKey)),
		0, 0, 0,
		keyWrite, 0,
		uintptr(unsafe.Pointer(&hKey)), 0,
	)
	if r != 0 {
		return
	}
	defer regCloseKey.Call(hKey)
	name, _ := syscall.UTF16PtrFromString("YiQi")
	val, _ := syscall.UTF16FromString(`"` + exe + `" --background`)
	regSetValue.Call(
		hKey,
		uintptr(unsafe.Pointer(name)),
		0,
		1, // REG_SZ
		uintptr(unsafe.Pointer(&val[0])),
		uintptr(len(val)*2),
	)
}

// C2: 切换输入方式后通知一炁输入法服务立即应用到当前会话。
func notifyInputMethodScheme(rime *client.RimeState, s client.Scheme) {
	_ = rime.RequestScheme(s)
	msgName, _ := syscall.UTF16PtrFromString("YiQiSchemeChanged")
	msgID, _, _ := procRegisterWindowMessageW.Call(uintptr(unsafe.Pointer(msgName)))
	if msgID != 0 {
		const hwndBroadcast = 0xFFFF
		procPostMessageW.Call(hwndBroadcast, msgID, 0, 0)
	}
}

// 首次部署与入组共用同一把锁。启动前同步占位，等待进程时不阻塞托盘线程。
var deployerMu sync.Mutex

func startDeployer(arg string) (<-chan error, error) {
	if !deployerMu.TryLock() {
		return nil, client.ErrDictBusy
	}
	cmd := exec.Command(filepath.Join(exeDir(), "YiQiDeployer.exe"), arg)
	cmd.SysProcAttr = &syscall.SysProcAttr{HideWindow: true}
	if err := cmd.Start(); err != nil {
		deployerMu.Unlock()
		return nil, err
	}
	done := make(chan error, 1)
	go func() {
		err := cmd.Wait()
		deployerMu.Unlock()
		done <- err
	}()
	return done, nil
}

func syncRimeUserData() error {
	if !sessionIdle() {
		return client.ErrDictBusy
	}
	done, err := startDeployer("/sync-auto")
	if err != nil {
		return err
	}
	select {
	case err := <-done:
		if exit, ok := err.(*exec.ExitError); ok && exit.ExitCode() == 75 {
			return client.ErrDictBusy
		}
		return err
	case <-time.After(90 * time.Second):
		// 软超时。Wait 继续持锁至子进程完成清理，不能杀掉正在写库的进程。
		return client.ErrDictTimeout
	}
}
