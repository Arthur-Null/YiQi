//go:build linux && (amd64 || arm64)

package client

import (
	"runtime"
	"syscall"
	"unsafe"
)

// The frozen syscall package lacks SYS_RENAMEAT2 on amd64.
func publish(src, dst string) error {
	from, err := syscall.BytePtrFromString(src)
	if err != nil {
		return err
	}
	to, err := syscall.BytePtrFromString(dst)
	if err != nil {
		return err
	}
	const atFDCWD = ^uintptr(99)
	const noReplace = 1
	trap := uintptr(316)
	if runtime.GOARCH == "arm64" {
		trap = 276
	}
	_, _, e := syscall.Syscall6(trap, atFDCWD, uintptr(unsafe.Pointer(from)), atFDCWD, uintptr(unsafe.Pointer(to)), noReplace, 0)
	switch e {
	case 0:
		return nil
	case syscall.ENOSYS, syscall.EINVAL, syscall.EOPNOTSUPP:
		return linkExclusive(src, dst)
	default:
		return e
	}
}
