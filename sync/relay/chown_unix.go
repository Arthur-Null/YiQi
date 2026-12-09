//go:build !windows

package relay

import (
	"os"
	"syscall"
)

// C5: A setup-code created as root must remain readable by the relay account.
func chownLike(ref, p string) {
	if st, err := os.Stat(ref); err == nil {
		if sys, ok := st.Sys().(*syscall.Stat_t); ok {
			os.Chown(p, int(sys.Uid), int(sys.Gid))
		}
	}
}
