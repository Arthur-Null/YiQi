package client

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/json"
	"errors"
	"fmt"
	"io/fs"
	"maps"
	"os"
	"path/filepath"
	"regexp"
	"sync"
	"time"

	"github.com/coder/websocket"

	"qi/sync/protocol"
)

// DictFile C9: Rime 为用户词库（打字学到的词与词频）导出的文本快照；全拼与小鹤双拼共用同一份词库。
const DictFile = "rime_frost.userdb.txt"

// DictSync C9: 用户词库跨设备同步。借用 Rime 自带的「同步用户资料」：本机导出快照到 <用户目录>/sync/<本机安装号>/，
// 其他设备的快照放进 <用户目录>/sync/<设备号>/，Rime 同步时把它们合并进本机词库。
// 本类型负责快照的加密收发；让 Rime 执行同步由各平台提供 Trigger。
type DictSync struct {
	// Dirs 是 Rime 用户目录（Linux 上 Fcitx5 与 IBus 可能各有一个）。
	Dirs []string
	// Trigger 请 Rime 执行一次同步（导出本机快照并合并其他设备的快照）；为空时只收发快照文件，由用户在输入法菜单里手动同步。
	Trigger func() error
}

var installationID = regexp.MustCompile(`(?m)^installation_id:\s*"?([^"\s]+)"?`)

func (d *DictSync) ownSnapshot(dir string) string {
	b, err := os.ReadFile(filepath.Join(dir, "installation.yaml"))
	if err != nil {
		return ""
	}
	m := installationID.FindSubmatch(b)
	if m == nil {
		return ""
	}
	id := string(m[1])
	if !filepath.IsLocal(id) || filepath.Base(id) != id || id == "." {
		return ""
	}
	return filepath.Join(dir, "sync", id, DictFile)
}

// fingerprint 只看词条，不看文件头（版本、tick 等），避免只因合并导致头部变化而反复上传。
func fingerprint(text []byte) [32]byte {
	var body bytes.Buffer
	for _, line := range bytes.Split(text, []byte("\n")) {
		if !bytes.HasPrefix(line, []byte("#")) {
			body.Write(line)
			body.WriteByte('\n')
		}
	}
	return sha256.Sum256(body.Bytes())
}

var validDevice = regexp.MustCompile(`^[A-Za-z0-9_-]{1,64}$`)

// Trigger 同步返回。只有 nil 表示维护已结束，忙碌时短暂延期。
var ErrDictBusy = errors.New("dictionary maintenance deferred")
var ErrDictTimeout = errors.New("dictionary maintenance timed out")

var (
	dictFirst    = 5 * time.Second
	dictPeriod   = 30 * time.Minute
	dictDebounce = 20 * time.Second
)

type checkpoint struct {
	Group                       string            `json:"group"`
	DeviceID                    string            `json:"deviceID"`
	LastSuccessfulMaintenanceAt time.Time         `json:"lastSuccessfulMaintenanceAt"`
	LocalDirty                  bool              `json:"localDirty"`
	LocalUserDBStat             string            `json:"localUserDBStat"`
	RemotePending               map[string]string `json:"remotePending"`
	RemoteApplied               map[string]string `json:"remoteApplied"`
	LastUploadedFingerprint     string            `json:"lastUploadedFingerprint"`
	BootstrapCompleted          bool              `json:"bootstrapCompleted"`
	dir                         string
	inFlight                    map[string]string
}

func digest(b []byte) string { return fmt.Sprintf("%x", sha256.Sum256(b)) }

func (c *checkpoint) path() string { return filepath.Join(c.dir, ".yiqi-dict.json") }

// 禁止重命名失败时原地截断旧检查点。
func (c *checkpoint) save() error {
	b, err := json.Marshal(c)
	if err != nil {
		return err
	}
	tmp, err := os.CreateTemp(c.dir, ".yiqi-dict-*")
	if err != nil {
		return err
	}
	defer os.Remove(tmp.Name())
	_, err = tmp.Write(b)
	closeErr := tmp.Close()
	if err != nil {
		return err
	}
	if closeErr != nil {
		return closeErr
	}
	return os.Rename(tmp.Name(), c.path())
}

func (c *checkpoint) observe(id string, b []byte) bool {
	hash := digest(b)
	if c.RemoteApplied[id] == hash && c.inFlight[id] == "" {
		delete(c.RemotePending, id)
		return false
	}
	c.RemotePending[id] = hash
	return true
}

func (d *DictSync) load(dir, group, device string) (*checkpoint, error) {
	if err := os.MkdirAll(dir, 0700); err != nil {
		return nil, err
	}
	c := &checkpoint{dir: dir}
	root := filepath.Join(dir, "sync")
	b, err := os.ReadFile(c.path())
	if err == nil {
		if err = json.Unmarshal(b, c); err != nil {
			return nil, err
		}
		if c.Group != group {
			// 整棵移出 Rime 扫描范围，保留用户目录中的本地学习库。
			if err = os.Rename(root, filepath.Join(dir, fmt.Sprintf(".yiqi-archive-%d", time.Now().UnixNano()))); err != nil && !os.IsNotExist(err) {
				return nil, err
			}
		}
	} else if !os.IsNotExist(err) {
		return nil, err
	}
	if c.Group != group || c.DeviceID != device {
		c = &checkpoint{dir: dir, Group: group, DeviceID: device}
	}
	if c.RemoteApplied == nil {
		c.RemoteApplied = map[string]string{}
	}
	c.RemotePending = map[string]string{}
	own := d.ownSnapshot(dir)
	entries, err := os.ReadDir(root)
	if err != nil && !os.IsNotExist(err) {
		return nil, err
	}
	for _, entry := range entries {
		id := entry.Name()
		p := filepath.Join(root, id, DictFile)
		if !entry.IsDir() || !validDevice.MatchString(id) || p == own {
			continue
		}
		b, err := os.ReadFile(p)
		if os.IsNotExist(err) {
			continue
		}
		if err != nil {
			return nil, err
		}
		c.observe(id, b)
	}
	return c, c.save()
}

// LevelDB 对日志文件的追加不一定改变目录时间。
func userDBStat(dir string) (string, error) {
	root := filepath.Join(dir, "rime_frost.userdb")
	h := sha256.New()
	found := false
	err := filepath.WalkDir(root, func(path string, e fs.DirEntry, err error) error {
		if err != nil {
			return err
		}
		if e.IsDir() || e.Name() == "LOCK" || e.Name() == "LOG" || e.Name() == "LOG.old" {
			return nil
		}
		st, err := e.Info()
		if err != nil {
			return err
		}
		found = true
		fmt.Fprintf(h, "%s:%d:%d\n", path, st.Size(), st.ModTime().UnixNano())
		return nil
	})
	if !found && os.IsNotExist(err) {
		return "", nil
	}
	if err != nil || !found {
		return "", err
	}
	return fmt.Sprintf("%x", h.Sum(nil)), nil
}

// 一条连接独占一组检查点。维护期间仍允许接收快照，按维护前的哈希确认。
type dictSession struct {
	mu         sync.Mutex
	dirs       []*checkpoint
	d          *DictSync
	kick       chan struct{}
	manualSent string // Linux 手动导出按连接去重，多个框架共用一个发送端。
}

func (s *Syncer) openDict(k protocol.Key) *dictSession {
	if s.Dict == nil {
		return nil
	}
	ds := &dictSession{d: s.Dict, kick: make(chan struct{}, 1)}
	for _, dir := range s.Dict.Dirs {
		c, err := s.Dict.load(dir, digest(k[:]), s.DeviceID)
		if err == nil {
			ds.dirs = append(ds.dirs, c)
		}
	}
	return ds
}

func (ds *dictSession) receive(k protocol.Key, f protocol.Frame) {
	if ds == nil || !validDevice.MatchString(f.F) {
		return
	}
	b, err := k.OpenDict(f)
	if err != nil {
		return
	}
	ds.mu.Lock()
	defer ds.mu.Unlock()
	for _, c := range ds.dirs {
		p := filepath.Join(c.dir, "sync", f.F, DictFile)
		if f.F == c.DeviceID || p == ds.d.ownSnapshot(c.dir) {
			continue
		}
		if old, err := os.ReadFile(p); err != nil || !bytes.Equal(old, b) {
			if writeAtomic(p, b) != nil {
				continue
			}
		}
		pending := c.observe(f.F, b)
		// 若落盘后进程退出或保存失败，下次连接从 sync/ 重建待办。
		_ = c.save()
		if pending {
			select {
			case ds.kick <- struct{}{}:
			default:
			}
		}
	}
}

func (ds *dictSession) maintain(c *checkpoint) error {
	stat, err := userDBStat(c.dir)
	if err != nil {
		return err
	}
	ds.mu.Lock()
	if stat != c.LocalUserDBStat {
		c.LocalDirty = true
		c.LocalUserDBStat = stat
		if err = c.save(); err != nil {
			ds.mu.Unlock()
			return err
		}
	}
	localDue := c.LocalDirty && time.Since(c.LastSuccessfulMaintenanceAt) >= dictPeriod
	if len(c.RemotePending) == 0 && (stat == "" || (c.BootstrapCompleted && !localDue)) {
		ds.mu.Unlock()
		return nil
	}
	pending := maps.Clone(c.RemotePending)
	c.inFlight = pending
	ds.mu.Unlock()
	defer func() {
		ds.mu.Lock()
		c.inFlight = nil
		ds.mu.Unlock()
	}()
	path := ds.d.ownSnapshot(c.dir)
	before, _ := os.Stat(path)
	if err = ds.d.Trigger(); err != nil {
		return err
	}
	stat, err = userDBStat(c.dir)
	if err != nil {
		return err
	}
	after, err := os.Stat(ds.d.ownSnapshot(c.dir))
	if err != nil {
		return err
	}
	if stat == "" || after.Size() == 0 || (before != nil && os.SameFile(before, after) && before.ModTime() == after.ModTime() && before.Size() == after.Size()) {
		return errors.New("dictionary export not confirmed")
	}
	ds.mu.Lock()
	defer ds.mu.Unlock()
	for id, hash := range pending {
		c.RemoteApplied[id] = hash
		if c.RemotePending[id] == hash {
			delete(c.RemotePending, id)
		}
	}
	c.LastSuccessfulMaintenanceAt = time.Now()
	c.LocalUserDBStat = stat
	c.LocalDirty = false
	c.BootstrapCompleted = true
	return c.save()
}

func (ds *dictSession) check(send func([]byte) error) error {
	// Linux 可能同时启用两个框架，沿用最新的手动导出。
	var best *checkpoint
	var newest time.Time
	for _, c := range ds.dirs {
		if ds.d.Trigger != nil {
			if err := ds.maintain(c); err != nil {
				return err
			}
			if !c.BootstrapCompleted {
				continue
			}
		}
		st, err := os.Stat(ds.d.ownSnapshot(c.dir))
		if err == nil && (best == nil || st.ModTime().After(newest)) {
			best, newest = c, st.ModTime()
		}
	}
	if best == nil {
		return nil
	}
	b, err := os.ReadFile(ds.d.ownSnapshot(best.dir))
	if err != nil || len(b) == 0 {
		return err
	}
	fp := fmt.Sprintf("%x", fingerprint(b))
	last := best.LastUploadedFingerprint
	if ds.d.Trigger == nil {
		last = ds.manualSent
	}
	if fp == last {
		return nil
	}
	if err = send(b); err != nil {
		return err
	}
	ds.mu.Lock()
	defer ds.mu.Unlock()
	ds.manualSent = fp
	best.LastUploadedFingerprint = fp
	return best.save()
}

func (ds *dictSession) loop(ctx context.Context, conn *websocket.Conn, k protocol.Key, device string) {
	if ds == nil {
		return
	}
	tick := time.NewTicker(dictPeriod)
	defer tick.Stop()
	wake := time.NewTimer(dictFirst)
	defer wake.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-wake.C:
		case <-tick.C:
		case <-ds.kick:
			wake.Reset(dictDebounce)
			continue
		}
		if ctx.Err() != nil {
			return
		}
		err := ds.check(func(text []byte) error {
			f, err := k.SealDict(device, text)
			if err != nil {
				return err
			}
			b, _ := json.Marshal(f)
			wctx, cancel := context.WithTimeout(ctx, 60*time.Second)
			defer cancel()
			return conn.Write(wctx, websocket.MessageText, b)
		})
		if errors.Is(err, ErrDictBusy) {
			wake.Reset(dictDebounce)
		} else if err != nil {
			wake.Reset(time.Minute)
		}
	}
}
