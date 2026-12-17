//go:build !windows

package client

import "os"

func reparse(st os.FileInfo) bool { return st.Mode()&os.ModeSymlink != 0 }

// Atomic no-replace publication on systems without renameat2.
func linkExclusive(src, dst string) error {
	if err := os.Link(src, dst); err != nil {
		return err
	}
	return os.Remove(src)
}
