//go:build !windows

package relay

import "os"

func resetting(string) bool         { return false }
func removeGroup(root string) error { return os.RemoveAll(root) }
