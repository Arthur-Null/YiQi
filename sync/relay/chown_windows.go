//go:build windows

package relay

// C1, C5: Windows has no Unix uid/gid ownership to inherit.
func chownLike(ref, path string) {}
