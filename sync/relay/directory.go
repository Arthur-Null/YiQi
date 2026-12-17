package relay

import (
	"encoding/hex"
	"encoding/json"
	"os"
	"path/filepath"
	"slices"
	"sync"
	"time"

	"github.com/coder/websocket"
	p "qi/sync/protocol"
)

type Limits struct {
	Enabled                                        bool
	GroupBytes, TotalBytes, ReserveBytes           int64
	GroupStreams, TotalStreams, Devices, Transfers int
	TTL, StreamIdle                                time.Duration
}

func DefaultLimits() Limits {
	return Limits{true, 512 << 20, 2 << 30, 1 << 30, 4, 32, 256, 4096, 24 * time.Hour, 90 * time.Second}
}
func (l Limits) valid() bool {
	return l.GroupBytes > 0 && l.TotalBytes > 0 && l.ReserveBytes >= 0 && l.GroupStreams > 0 && l.TotalStreams > 0 && l.Devices > 0 && l.Transfers > 0 && l.TTL >= time.Millisecond && l.StreamIdle > 0
}

type budget struct {
	sync.Mutex
	reserved, pending int64
	streams           int
}
type presence struct {
	id   string
	host bool
	out  chan []byte
}
type device struct {
	ID     string `json:"deviceId"`
	Cipher string `json:"profileCipher"`
	Seen   int64  `json:"lastSeenAt"`
}

func (v device) name() string { return hex.EncodeToString([]byte(v.ID)) + ".json" }

// Lock order: server registry -> directory -> shared budget. Never perform
// network I/O while holding any of these locks.
type directory struct {
	sync.Mutex
	s        *Server
	root     string
	identity os.FileInfo
	pin      *os.File
	closed   bool
	missing  bool
	devices  map[string]device
	peers    map[*websocket.Conn]presence
	tasks    map[string]*task
	reserved int64
	streams  int
}

func (d *directory) same() bool {
	if parent, e := os.Lstat(filepath.Dir(d.root)); e != nil || !parent.IsDir() || resetting(d.root) {
		return false
	}
	st, err := os.Lstat(d.root)
	return err == nil && st.IsDir() && d.identity != nil && os.SameFile(st, d.identity)
}

// Remember identity failures during locked work, including persistence and
// stream completion. Retire only after dropping the directory lock.
func (d *directory) validLocked() bool {
	if d.closed || d.missing {
		return false
	}
	d.missing = !d.same()
	return !d.missing
}
func (d *directory) unlockAndRetireIfMissing() {
	retire := d.missing && !d.closed
	d.Unlock()
	if retire {
		d.retire()
	}
}
func (d *directory) path(parts ...string) string {
	return filepath.Join(d.root, "airdrop", filepath.Join(parts...))
}

// Never MkdirAll: an old request must not recreate a deleted group.
func (d *directory) dirs(create bool, parts ...string) bool {
	if !d.validLocked() {
		return false
	}
	dir := d.root
	for _, part := range append([]string{"airdrop"}, parts...) {
		dir = filepath.Join(dir, part)
		st, err := os.Lstat(dir)
		if create && os.IsNotExist(err) {
			if os.Mkdir(dir, 0700) != nil {
				return false
			}
			continue
		}
		if err != nil || !st.IsDir() {
			return false
		}
	}
	return true
}
func regular(path string) bool { st, err := os.Lstat(path); return err == nil && st.Mode().IsRegular() }
func (d *directory) save(v any, name string, parts ...string) bool {
	if !d.dirs(false, parts...) {
		return false
	}
	dir := d.path(parts...)
	f, err := os.CreateTemp(dir, ".tmp-")
	if err != nil {
		return false
	}
	defer os.Remove(f.Name())
	err = json.NewEncoder(f).Encode(v)
	if err == nil {
		err = f.Sync()
	}
	if f.Close() != nil || err != nil || !d.dirs(false, parts...) || os.Rename(f.Name(), filepath.Join(dir, name)) != nil {
		return false
	}
	if h, e := os.Open(dir); e == nil {
		h.Sync()
		h.Close()
	}
	return true
}
func (d *directory) shutdown() {
	d.Lock()
	defer d.Unlock()
	d.closed = true
	if d.pin != nil {
		d.pin.Close()
	}
	for _, t := range d.tasks {
		if t.timer != nil {
			t.timer.Stop()
		}
		d.stop(t)
		if t.Payload != nil {
			d.account(-t.CipherSize, -t.pending())
		}
	}
	d.tasks = nil
}
func (d *directory) online(id string) bool {
	for _, p := range d.peers {
		if p.host && p.id == id {
			return true
		}
	}
	return false
}
func (d *directory) notify(kind, id string, targets ...string) {
	data, _ := json.Marshal(p.Event{T: kind, TransferID: id})
	for _, peer := range d.peers {
		if len(targets) > 0 && !slices.Contains(targets, peer.id) {
			continue
		}
		select {
		case peer.out <- data:
		default:
		}
	}
}
func (d *directory) touch(id string) {
	if v, ok := d.devices[id]; ok {
		v.Seen = time.Now().UnixMilli()
		if d.save(v, v.name(), "devices") {
			d.devices[id] = v
		}
	}
}
func (d *directory) hello(c *websocket.Conn, out chan []byte, data []byte) {
	var h p.Hello
	if len(data) > 16384 || p.DecodeJSON(data, &h) != nil || h.T != "hello" || !p.DeviceID.MatchString(h.DeviceID) || (h.Role != "host" && h.Role != "keyboard") || !slices.Contains(h.Capabilities, p.AirDrop) {
		return
	}
	d.Lock()
	defer d.unlockAndRetireIfMissing()
	if _, ok := d.peers[c]; ok || d.closed {
		return
	}
	online := d.online(h.DeviceID)
	d.peers[c] = presence{h.DeviceID, h.Role == "host", out}
	if h.Role == "host" {
		d.touch(h.DeviceID)
		if !online {
			d.notify("devices-changed", "")
		}
	}
}
func (d *directory) pong(c *websocket.Conn) {
	d.Lock()
	defer d.unlockAndRetireIfMissing()
	if peer := d.peers[c]; peer.host {
		d.touch(peer.id)
	}
}
func (d *directory) disconnect(c *websocket.Conn, normal bool) {
	d.Lock()
	defer d.unlockAndRetireIfMissing()
	peer := d.peers[c]
	delete(d.peers, c)
	if peer.host {
		if normal {
			d.touch(peer.id)
		}
		if !d.online(peer.id) {
			d.notify("devices-changed", "")
		}
	}
}
func (d *directory) row(v device) p.Device {
	return p.Device{DeviceID: v.ID, ProfileCipher: v.Cipher, Online: d.online(v.ID), LastSeenAt: v.Seen}
}
func (d *directory) deviceRequest(method, id, target, cipher string) (int, any) {
	switch method {
	case "GET":
		rows := []p.Device{}
		for _, v := range d.devices {
			rows = append(rows, d.row(v))
		}
		return 200, map[string]any{"devices": rows}
	case "PUT":
		old, ok := d.devices[id]
		if !ok && len(d.devices) >= d.s.limits.Devices {
			return 429, nil
		}
		v := device{id, cipher, time.Now().UnixMilli()}
		if !d.dirs(true, "devices") || !d.save(v, v.name(), "devices") {
			return 500, nil
		}
		d.devices[id] = v
		if old.Cipher != cipher {
			d.notify("devices-changed", "")
		}
		return 200, d.row(v)
	case "DELETE":
		if target == id || !p.DeviceID.MatchString(target) {
			return 400, nil
		}
		if v, ok := d.devices[target]; ok {
			if !d.dirs(false, "devices") || os.Remove(d.path("devices", v.name())) != nil {
				return 500, nil
			}
			delete(d.devices, target)
			d.notify("devices-changed", "")
		}
		return 204, nil
	}
	return 404, nil
}
func newPeers() map[*websocket.Conn]presence { return map[*websocket.Conn]presence{} }
