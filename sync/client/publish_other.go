//go:build !windows && (!linux || (!amd64 && !arm64))

package client

func publish(src, dst string) error { return linkExclusive(src, dst) }
