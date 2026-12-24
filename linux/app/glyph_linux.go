//go:build linux

package main

import (
	"bytes"
	"context"
	"crypto/sha256"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"time"
	"unicode/utf8"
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

// Fontconfig exposes each installed font's Unicode coverage as hex ranges.
// Only mark a character missing if it is absent from every font.
func fontCoverage(ctx context.Context) []bool {
	out, err := exec.CommandContext(ctx, "fc-list", "--format=%{charset}\\n").Output()
	if err != nil || len(out) == 0 {
		return nil
	}
	covered := make([]bool, 0x33480)
	for _, item := range strings.Fields(string(out)) {
		a, b, span := strings.Cut(item, "-")
		lo, err := strconv.ParseUint(a, 16, 32)
		if err != nil {
			return nil
		}
		hi := lo
		if span {
			hi, err = strconv.ParseUint(b, 16, 32)
		}
		if err != nil || hi < lo || hi > utf8.MaxRune {
			return nil
		}
		for i := lo; i <= hi && i < uint64(len(covered)); i++ {
			covered[i] = true
		}
	}
	if !covered['中'] {
		return nil
	}
	return covered
}

func probeGlyphs(ctx context.Context, dirs []string) {
	kernel, err := os.ReadFile("/proc/sys/kernel/osrelease")
	if err != nil {
		return
	}
	version := strings.TrimSpace(string(kernel))
	covered := fontCoverage(ctx)
	if covered == nil {
		return
	}
	for _, dir := range dirs {
		primary, hash, err := readManifest(filepath.Join(dir, "qi_probe_chars.txt"))
		if err != nil {
			continue
		}
		aux, auxHash, err := readManifest(filepath.Join(dir, "qi_probe_chars_aux.txt"))
		manifest, stage := hash+"+"+auxHash, "full"
		if os.IsNotExist(err) {
			manifest, stage = hash, "primary"
		} else if err != nil {
			continue
		}
		var missing bytes.Buffer
		for _, body := range [][]byte{primary, aux} {
			for _, ch := range string(body) {
				if ch != '\n' && int(ch) < len(covered) && !covered[ch] {
					missing.WriteRune(ch)
					missing.WriteByte('\n')
				}
			}
		}
		_ = publishGlyphs(dir, manifest, version, stage, missing.Bytes())
	}
}
