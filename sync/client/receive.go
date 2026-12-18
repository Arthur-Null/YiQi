package client

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"os"
	"path/filepath"
	p "qi/sync/protocol"
	"regexp"
	"runtime"
	"strings"
	"unicode"
	"unicode/utf8"
)

var reserved = regexp.MustCompile(`(?i)^(CON|NUL|AUX|PRN|CONIN\$|CONOUT\$|COM[1-9¹²³]|LPT[1-9¹²³])$`)

func SafeName(name, id string) string {
	name = name[strings.LastIndexAny(name, "/\\")+1:]
	name = strings.Map(func(r rune) rune {
		if unicode.IsControl(r) || unicode.Is(unicode.Bidi_Control, r) || strings.ContainsRune("<>:\"|?*", r) {
			return '_'
		}
		return r
	}, name)
	for len(name) > 230 {
		_, n := utf8.DecodeLastRuneInString(name)
		name = name[:len(name)-n]
	}
	name = strings.TrimRight(name, ". ")
	name = strings.ReplaceAll(name, "..", "_")
	if name == "" || reserved.MatchString(strings.TrimSpace(strings.SplitN(name, ".", 2)[0])) {
		if !p.TransferID.MatchString(id) {
			return "YiQi"
		}
		return "YiQi-" + id
	}
	return name
}
func safeDir(dir string) (string, error) {
	path, err := filepath.Abs(dir)
	if err != nil || dir == "" {
		return "", p.ErrInvalid
	}
	parent := filepath.Dir(path)
	if parent != path {
		if _, err = safeDir(parent); err != nil {
			return "", err
		}
	}
	st, err := os.Lstat(path)
	if os.IsNotExist(err) {
		if err = os.Mkdir(path, 0700); err != nil && !os.IsExist(err) {
			return "", err
		}
		st, err = os.Lstat(path)
	}
	if err != nil || !st.IsDir() || reparse(st) {
		return "", p.ErrInvalid
	}
	return path, nil
}
func syncDirectory(dir string) error {
	if runtime.GOOS == "windows" {
		return nil
	}
	f, err := os.Open(dir)
	if err != nil {
		return err
	}
	defer f.Close()
	return f.Sync()
}

type savedFile struct {
	Path     string `json:"path"`
	Hash     string `json:"hash"`
	Complete bool   `json:"complete"`
}

func (v savedFile) persist(path string) error {
	dir := filepath.Dir(path)
	f, err := os.CreateTemp(dir, ".save-*")
	if err != nil {
		return err
	}
	defer os.Remove(f.Name())
	err = json.NewEncoder(f).Encode(v)
	if err == nil {
		err = f.Sync()
	}
	if e := f.Close(); err == nil {
		err = e
	}
	if err == nil {
		err = os.Rename(f.Name(), path)
	}
	if err == nil {
		err = syncDirectory(dir)
	}
	return err
}
func (v savedFile) matches(ctx context.Context, e p.Envelope) bool {
	st, err := os.Lstat(v.Path)
	if err != nil || !st.Mode().IsRegular() || reparse(st) || st.Size() != e.Size || v.Hash != e.SHA256 {
		return false
	}
	f, err := os.Open(v.Path)
	if err != nil {
		return false
	}
	defer f.Close()
	h := sha256.New()
	n, err := io.Copy(h, io.LimitReader(contextReader{ctx, f}, e.Size+1))
	return err == nil && n == e.Size && hex.EncodeToString(h.Sum(nil)) == e.SHA256
}

// Receive returns the published path even if only the ACK failed. Reconcile
// against Transfers and call again on a ready row to retry confirmation.
func (a *AirDrop) Receive(ctx context.Context, t p.Transfer, dir string) (string, error) {
	a.downloads.Lock()
	defer a.downloads.Unlock()
	if t.State != "ready" || t.Payload == nil || t.Next != t.Count || t.Committed == nil {
		return "", p.ErrInvalid
	}
	e, err := a.key.OpenEnvelope(t.Create(), a.id)
	if err != nil {
		return "", err
	}
	dir, err = safeDir(dir)
	if err != nil {
		return "", err
	}
	state, err := safeDir(filepath.Join(a.stateDir, "airdrop", p.Verifier(a.key.AuthToken())))
	if err != nil {
		return "", err
	}
	journal := filepath.Join(state, t.ID+".json")
	url := "/v1/transfers/" + t.ID
	ack := func(path string) (string, error) {
		if err := syncDirectory(filepath.Dir(path)); err != nil {
			return path, err
		}
		v := savedFile{path, e.SHA256, true}
		if err := v.persist(journal); err != nil {
			return path, err
		}
		return path, a.json(ctx, "POST", url+"/ack", nil, nil)
	}
	if st, err := os.Lstat(journal); err == nil {
		if !st.Mode().IsRegular() || reparse(st) || st.Size() > 65536 {
			return "", p.ErrInvalid
		}
		raw, err := os.ReadFile(journal)
		var v savedFile
		if err != nil || p.DecodeJSON(raw, &v) != nil {
			return "", p.ErrInvalid
		}
		// Pending receipts may still point into the former Downloads/YiQi folder.
		parent := filepath.Dir(v.Path)
		allowed := parent == dir
		if parent == filepath.Join(dir, "YiQi") {
			st, err := os.Lstat(parent)
			allowed = err == nil && st.IsDir() && !reparse(st)
		}
		if allowed && filepath.Clean(v.Path) == v.Path && v.matches(ctx, e) {
			return ack(v.Path)
		}
	} else if !os.IsNotExist(err) {
		return "", err
	}
	resp, err := a.request(ctx, "GET", url+"/content", nil, -1)
	if err != nil {
		return "", err
	}
	defer resp.Body.Close()
	if resp.StatusCode != 200 || resp.ContentLength != t.CipherSize || resp.Header.Get("Content-Type") != "application/octet-stream" || resp.Header.Get("Content-Encoding") != "" {
		return "", p.ErrInvalid
	}
	f, err := os.CreateTemp(dir, ".yiqi-*")
	if err != nil {
		return "", err
	}
	defer os.Remove(f.Name())
	defer f.Close()
	blocks, err := p.NewBlocks(t.Route, e)
	if err != nil {
		return "", err
	}
	if err = blocks.Receive(f, resp.Body); err != nil {
		return "", err
	}
	if err = f.Sync(); err != nil {
		return "", err
	}
	identity, err := f.Stat()
	if err != nil {
		return "", err
	}
	if err = f.Close(); err != nil {
		return "", err
	}
	name := SafeName(e.FileName, t.ID)
	ext := filepath.Ext(name)
	for i := 0; ; i++ {
		if ctx.Err() != nil {
			return "", ctx.Err()
		}
		target := name
		if i != 0 {
			target = fmt.Sprintf("%s (%d)%s", strings.TrimSuffix(name, ext), i, ext)
		}
		path := filepath.Join(dir, target)
		if _, err = os.Lstat(path); err == nil {
			continue
		} else if !os.IsNotExist(err) {
			return "", err
		}
		v := savedFile{path, e.SHA256, false}
		if err = v.persist(journal); err != nil {
			return "", err
		}
		if _, err = safeDir(dir); err != nil {
			return "", err
		}
		st, err := os.Lstat(f.Name())
		if err != nil || reparse(st) || !os.SameFile(identity, st) {
			return "", p.ErrInvalid
		}
		err = publish(f.Name(), path)
		if os.IsExist(err) {
			continue
		}
		if err != nil {
			return "", err
		}
		return ack(path)
	}
}
