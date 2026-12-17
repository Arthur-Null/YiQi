package relay

import (
	"errors"
	"os"
	"syscall"
	"time"
)

// Reset runs in a separate process. Signal retirement outside the tree being
// removed so even a partial RemoveAll cannot make the group visible again.
func resetting(root string) bool {
	_, err := os.Lstat(root + ".reset")
	return !os.IsNotExist(err)
}

func removeGroup(root string) error {
	path, err := syscall.UTF16PtrFromString(root + ".reset")
	if err != nil {
		return err
	}
	// Remove the marker even if the CLI exits unexpectedly. CREATE_NEW
	// excludes a second reset while we wait for the relay to close streams.
	const deleteOnClose = 0x04000000 // FILE_FLAG_DELETE_ON_CLOSE
	h, err := syscall.CreateFile(path, syscall.GENERIC_WRITE, syscall.FILE_SHARE_READ|syscall.FILE_SHARE_DELETE, nil, syscall.CREATE_NEW, deleteOnClose, 0)
	if err != nil {
		return &os.PathError{Op: "create", Path: root + ".reset", Err: err}
	}
	defer syscall.CloseHandle(h)

	// An idle stream is revoked by the next one-second group scan.
	const sharingViolation = syscall.Errno(32)
	deadline := time.Now().Add(5 * time.Second)
	for {
		err = os.RemoveAll(root)
		if err == nil || time.Now().After(deadline) ||
			(!errors.Is(err, sharingViolation) && !errors.Is(err, syscall.ERROR_ACCESS_DENIED) && !errors.Is(err, syscall.ERROR_DIR_NOT_EMPTY)) {
			return err
		}
		time.Sleep(50 * time.Millisecond)
	}
}
