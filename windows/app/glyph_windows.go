//go:build windows

package main

import (
	"bytes"
	"context"
	"crypto/sha256"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"syscall"
	"time"
	"unicode/utf8"

	"golang.org/x/sys/windows"
)

func readManifest(path string) ([]byte, string, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		return nil, "", err
	}
	header, body, ok := bytes.Cut(data, []byte("\n"))
	hash := fmt.Sprintf("%x", sha256.Sum256(body))
	if !ok || string(header) != "# sha256:"+hash || !utf8.Valid(body) {
		return nil, "", fmt.Errorf("invalid probe manifest %s", path)
	}
	return body, hash, nil
}

func writeGlyphFile(path string, data []byte) error {
	f, err := os.CreateTemp(filepath.Dir(path), ".glyph-*")
	if err != nil {
		return err
	}
	defer os.Remove(f.Name())
	_, err = f.Write(data)
	closeErr := f.Close()
	if err != nil {
		return err
	}
	if closeErr != nil {
		return closeErr
	}
	return os.Rename(f.Name(), path)
}

func publishGlyphs(dir, hash, version, stage string, missing []byte) error {
	local := filepath.Join(dir, "qi_local")
	if err := os.MkdirAll(local, 0700); err != nil {
		return err
	}
	base := filepath.Join(local, "qi_missing_glyphs")
	header := fmt.Sprintf("# v1 manifest=%s os=%s stage=%s gen=%d\n", hash, version, stage, time.Now().UnixMilli())
	if err := writeGlyphFile(base+".txt", append([]byte(header), missing...)); err != nil {
		return err
	}
	return writeGlyphFile(base+".ver", []byte(header))
}

func probeGlyphs(ctx context.Context) {
	data := sharedRimeDir()
	dir := rimeUserDir()
	primary, hash, err := readManifest(filepath.Join(data, "qi_probe_chars.txt"))
	if err != nil {
		return
	}
	aux, auxHash, err := readManifest(filepath.Join(data, "qi_probe_chars_aux.txt"))
	if err != nil && !os.IsNotExist(err) {
		return
	}
	manifest, stage := hash+"+"+auxHash, "full"
	if err != nil {
		manifest, stage = hash, "primary"
	}
	osInfo := windows.RtlGetVersion()
	version := fmt.Sprintf("%d.%d.%d", osInfo.MajorVersion, osInfo.MinorVersion, osInfo.BuildNumber)
	base := filepath.Join(dir, "qi_local", "qi_missing_glyphs")
	stamp, _ := os.ReadFile(base + ".ver")
	prefix := fmt.Sprintf("# v1 manifest=%s os=%s stage=%s gen=", manifest, version, stage)
	if bytes.HasPrefix(stamp, []byte(prefix)) {
		if data, err := os.ReadFile(base + ".txt"); err == nil && bytes.HasPrefix(data, stamp) {
			return
		}
	}
	run := func(body []byte, flags uint32) ([]byte, error) {
		cmd := exec.CommandContext(ctx, filepath.Join(data, "YiQiGlyphProbe.exe"))
		cmd.SysProcAttr = &syscall.SysProcAttr{HideWindow: true, CreationFlags: flags}
		cmd.Stdin = bytes.NewReader(body)
		return cmd.Output()
	}
	missing, err := run(primary, 0)
	if err != nil || publishGlyphs(dir, hash, version, "primary", missing) != nil || stage == "primary" {
		return
	}
	extra, err := run(aux, windows.BELOW_NORMAL_PRIORITY_CLASS)
	if err == nil {
		_ = publishGlyphs(dir, manifest, version, "full", append(missing, extra...))
	}
}
