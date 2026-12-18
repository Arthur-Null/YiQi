package main

// 隔空传送 V1 桌面宿主（docs/SPEC_UX.md §4，协议 docs/SPEC_PROTOCOL.md §5）：Windows 与 Linux 共用这一份平台无关的逻辑，
// windows/app/airdrop.go 与 linux/app/airdrop.go 内容保持一致。
//
// 安全边界：设置页只能发设备 ID、传送 ID、令牌和展示用文字；要读的本地文件只来自原生宿主
// （系统文件对话框、WebView2 / GTK 原生拖放），要定位的已保存文件只按传送 ID 在本地记录里查，页面永远给不出路径。
// 收件由常驻进程自动完成：查到 ready 的待收文件就流式下载、校验、解密，直接保存到系统下载目录（Downloads）后确认并发通知。

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"sync"
	"syscall"
	"time"
	"unicode"
	"unicode/utf8"

	"qi/sync/client"
	"qi/sync/protocol"
)

// ---------- 下发给设置页的 airdrop 字段（desktop-ui/BRIDGE.md 第 7 节） ----------

type airdropView struct {
	Phase       string              `json:"phase"` // unpaired / checking / ok / upgrade / auth / network
	Message     string              `json:"message"`
	Self        *airdropDeviceView  `json:"self"`
	RenameSeq   int                 `json:"renameSeq"`
	RenameError string              `json:"renameError"`
	Devices     []airdropDeviceView `json:"devices"`
	Inbox       []airdropXfer       `json:"inbox"`
	Records     []airdropXfer       `json:"records"`
	Pending     *airdropPending     `json:"pending"`
}

type airdropDeviceView struct {
	ID         string `json:"id"`
	Name       string `json:"name"`
	FormFactor string `json:"formFactor"`
	Online     bool   `json:"online"`
	LastSeenAt int64  `json:"lastSeenAt"`
	Valid      bool   `json:"valid"`
}

type airdropXfer struct {
	ID        string `json:"id"`
	Dir       string `json:"dir"` // out / in
	PeerName  string `json:"peerName"`
	FileName  string `json:"fileName"`
	Size      int64  `json:"size"`
	Time      int64  `json:"time"`
	ExpiresAt int64  `json:"expiresAt"`
	State     string `json:"state"`
	Bytes     int64  `json:"bytes"`
	Total     int64  `json:"total"`
	Error     string `json:"error"`
	CanCancel bool   `json:"canCancel"`
	CanReject bool   `json:"canReject"`
	CanRetry  bool   `json:"canRetry"`
	CanReveal bool   `json:"canReveal"`
}

type airdropPending struct {
	Token      string `json:"token"`
	DeviceName string `json:"deviceName"`
	FileName   string `json:"fileName"`
	Size       int64  `json:"size"`
}

// ---------- 本地记录（按同步组隔离，只存本机） ----------

// airdropRecord 记住服务端回执里没有的东西：发出的文件名（回执不带文件名）、收到的文件保存在哪。
// Path 对收件是已保存文件，对发件是用户选的源文件（只用于「重试」），都只在本机、从不下发给页面。
type airdropRecord struct {
	ID     string `json:"id"`
	Dir    string `json:"dir"`
	PeerID string `json:"peerId"`
	Peer   string `json:"peer"`
	Name   string `json:"name"`
	Size   int64  `json:"size"`
	Time   int64  `json:"time"`
	Path   string `json:"path,omitempty"`
}

const (
	airdropMaxRecords   = 200
	airdropShownRecords = 100
	airdropRetryAfter   = 5 * time.Minute
)

type airdropJob struct {
	token, to, path, name string
	size                  int64
	started               int64
	id                    string
	bytes, total          int64
	err                   string
	done                  bool
	cancel                context.CancelFunc
}

type airdropDrop struct {
	token, to, path, name string
	size                  int64
}

// airdropHost 由主进程（Windows）/ 守护进程（Linux）持有，独立于设置窗口：关掉设置窗不影响收发。
type airdropHost struct {
	platform    string
	stateDir    string
	downloadDir string
	selfID      string
	ctx         context.Context

	// 平台钩子：refresh 让设置页重新拉状态；saved 发「已保存」系统通知；reveal 在文件管理器里定位并选中文件
	refresh func()
	saved   func(id, name string)
	reveal  func(path string) error

	mu          sync.Mutex
	pairCode    string
	key         protocol.Key
	verifier    string
	drop        *client.AirDrop
	phase       string
	message     string
	peers       []client.Peer
	rows        protocol.Transfers
	records     []airdropRecord
	name        string
	nameAt      int64
	jobs        map[string]*airdropJob
	receiving   map[string]bool
	recvErr     map[string]string
	recvErrAt   map[string]time.Time
	drops       *airdropDrop
	renameSeq   int
	renameError string
	refreshing  bool
	lastRefresh time.Time
	reprobeAt   time.Time
}

func newAirdropHost(ctx context.Context, platform, stateDir, downloadDir, selfID string) *airdropHost {
	h := &airdropHost{
		platform: platform, stateDir: stateDir, downloadDir: downloadDir, selfID: selfID, ctx: ctx,
		refresh: func() {}, saved: func(string, string) {}, reveal: func(string) error { return nil },
		jobs: map[string]*airdropJob{}, receiving: map[string]bool{}, recvErr: map[string]string{}, recvErrAt: map[string]time.Time{},
	}
	h.loadName()
	return h
}

// clientHost 交给 Syncer.AirDrop：能力探测、host 注册、重连对账都由 sync/client 完成，这里只接回调。
// DownloadDir 留空，收件改在 OnChange 里逐个进行，这样页面能看到每个文件「接收中 / 已保存 / 失败原因」。
func (h *airdropHost) clientHost() *client.Host {
	return &client.Host{
		Profile:  h.profile,
		StateDir: h.stateDir,
		OnReady: func(a *client.AirDrop) {
			h.mu.Lock()
			h.drop = a
			h.mu.Unlock()
			h.changed()
		},
		OnChange: func(_ protocol.Event, peers []client.Peer, rows protocol.Transfers) {
			h.apply(peers, rows)
			h.receiveReady()
		},
		OnError: h.fail,
	}
}

// setPairing 在配对变化（加入 / 退出 / 启动）时调用：换组后本地记录、任务与设备列表全部隔离。
func (h *airdropHost) setPairing(pairCode string) {
	var key protocol.Key
	verifier := ""
	if pairCode != "" {
		if _, k, err := protocol.ParsePairCode(pairCode); err == nil {
			key, verifier = k, protocol.Verifier(k.AuthToken())
		}
	}
	h.mu.Lock()
	if pairCode == h.pairCode {
		h.mu.Unlock()
		return
	}
	for _, j := range h.jobs {
		if j.cancel != nil {
			j.cancel()
		}
	}
	h.pairCode, h.key, h.verifier = pairCode, key, verifier
	h.drop, h.peers, h.rows, h.phase, h.message, h.drops = nil, nil, protocol.Transfers{}, "", "", nil
	h.jobs, h.receiving, h.recvErr, h.recvErrAt = map[string]*airdropJob{}, map[string]bool{}, map[string]string{}, map[string]time.Time{}
	h.records = h.loadRecords(verifier)
	h.mu.Unlock()
	h.changed()
}

// ---------- 本机资料 ----------

func (h *airdropHost) profile() protocol.Profile {
	h.mu.Lock()
	defer h.mu.Unlock()
	return protocol.Profile{Name: h.name, Platform: h.platform, FormFactor: "desktop", UpdatedAt: h.nameAt}
}

func validDeviceName(name string) (string, bool) {
	name = strings.TrimSpace(name)
	ok := len(name) >= 1 && len(name) <= 128 && utf8.ValidString(name) && strings.IndexFunc(name, unicode.IsControl) < 0
	return name, ok
}

// defaultDeviceName 用系统主机名，截到 128 字节以内并去掉控制字符。
func defaultDeviceName() string {
	n, _ := os.Hostname()
	n = strings.Map(func(r rune) rune {
		if unicode.IsControl(r) {
			return -1
		}
		return r
	}, strings.TrimSpace(n))
	for len(n) > 128 {
		_, size := utf8.DecodeLastRuneInString(n)
		n = n[:len(n)-size]
	}
	if n = strings.TrimSpace(n); n == "" {
		return "我的电脑"
	}
	return n
}

func (h *airdropHost) loadName() {
	h.name, h.nameAt = defaultDeviceName(), 0
	var v struct {
		Name string `json:"name"`
		At   int64  `json:"at"`
	}
	if b, err := os.ReadFile(filepath.Join(h.stateDir, "airdrop-name.json")); err == nil && json.Unmarshal(b, &v) == nil {
		if n, ok := validDeviceName(v.Name); ok {
			h.name, h.nameAt = n, v.At
		}
	}
}

func (h *airdropHost) rename(name string, seq int) {
	name, ok := validDeviceName(name)
	if !ok {
		h.mu.Lock()
		h.renameSeq, h.renameError = seq, "名称需为 1–128 个字节，且不能包含控制字符。"
		h.mu.Unlock()
		h.changed()
		return
	}
	h.mu.Lock()
	oldName, oldAt := h.name, h.nameAt
	h.name, h.nameAt = name, time.Now().UnixMilli()
	a := h.drop
	h.mu.Unlock()
	go func() {
		var err error
		if a != nil {
			ctx, cancel := context.WithTimeout(h.ctx, 30*time.Second)
			err = a.Register(ctx, h.profile())
			cancel()
		}
		h.mu.Lock()
		h.renameSeq = seq
		if err != nil {
			// 失败：恢复原名，页面保留输入供重试
			h.name, h.nameAt = oldName, oldAt
			h.renameError = "保存失败：" + airdropErrText(err) + "，请重试"
		} else {
			h.renameError = ""
			b, _ := json.Marshal(map[string]any{"name": h.name, "at": h.nameAt})
			_ = writeFileAtomic(filepath.Join(h.stateDir, "airdrop-name.json"), b)
		}
		h.mu.Unlock()
		h.changed()
	}()
}

// ---------- 服务端状态 ----------

func (h *airdropHost) apply(peers []client.Peer, rows protocol.Transfers) {
	h.mu.Lock()
	h.peers, h.rows, h.phase, h.message = peers, rows, "ok", ""
	h.keepMetadata(rows)
	// 已在服务端出现的发件任务交给服务端状态显示
	ids := map[string]bool{}
	for _, t := range rows.Sent {
		ids[t.ID] = true
	}
	for token, j := range h.jobs {
		if j.done && ids[j.id] {
			delete(h.jobs, token)
		}
	}
	h.mu.Unlock()
	h.changed()
}

func (h *airdropHost) fail(err error) {
	h.mu.Lock()
	// 对账接口 404：中转多半热切换成了不支持隔空传送的旧版。重新探测能力（结果为旧版时显示升级引导），
	// 而不是把「文件已过期」当成网络异常；10 秒内只重探一次，避免与异常服务端来回打转。
	var he client.HTTPError
	if errors.As(err, &he) && he.Status == 404 && h.drop != nil && time.Since(h.reprobeAt) > 10*time.Second {
		h.reprobeAt = time.Now()
		h.phase, h.message = "checking", ""
		a := h.drop
		h.mu.Unlock()
		a.Retry()
		h.changed()
		return
	}
	switch {
	case errors.Is(err, client.ErrUpgrade):
		h.phase, h.message = "upgrade", ""
	case errors.Is(err, client.ErrPairing):
		h.phase, h.message = "auth", ""
	default:
		h.phase, h.message = "network", airdropErrText(err)
	}
	h.mu.Unlock()
	h.changed()
}

// reload 手动对账（打开页面、发送 / 取消 / 拒绝 / 移除之后），随后补收 ready 的文件。
func (h *airdropHost) reload() {
	h.mu.Lock()
	a := h.drop
	h.mu.Unlock()
	if a == nil {
		return
	}
	ctx, cancel := context.WithTimeout(h.ctx, 30*time.Second)
	defer cancel()
	peers, err := a.Devices(ctx)
	if err != nil {
		h.fail(err)
		return
	}
	rows, err := a.Transfers(ctx)
	if err != nil {
		h.fail(err)
		return
	}
	h.apply(peers, rows)
	h.receiveReady()
}

// retry：「重新检查 / 重试」——重新探测能力并对账。
func (h *airdropHost) retry() {
	h.mu.Lock()
	a := h.drop
	if h.phase != "ok" {
		h.phase, h.message = "checking", ""
	}
	h.mu.Unlock()
	h.changed()
	if a != nil {
		a.Retry()
	}
}

// ---------- 自动收件 ----------

func (h *airdropHost) receiveReady() {
	h.mu.Lock()
	a, rows, dir := h.drop, h.rows.Inbox, h.downloadDir
	h.mu.Unlock()
	if a == nil || dir == "" {
		return
	}
	for _, t := range rows {
		if t.State != "ready" || h.ctx.Err() != nil {
			continue
		}
		h.mu.Lock()
		busy := h.receiving[t.ID]
		failedAt, failed := h.recvErrAt[t.ID]
		if busy || failed && time.Since(failedAt) < airdropRetryAfter {
			h.mu.Unlock()
			continue
		}
		h.receiving[t.ID] = true
		delete(h.recvErr, t.ID)
		delete(h.recvErrAt, t.ID)
		h.mu.Unlock()
		h.changed()

		path, err := a.Receive(h.ctx, t, dir)

		h.mu.Lock()
		delete(h.receiving, t.ID)
		if path != "" {
			h.remember(airdropRecord{ID: t.ID, Dir: "in", PeerID: t.From, Peer: h.peerName(t.From),
				Name: filepath.Base(path), Size: t.Payload.Size, Time: time.Now().UnixMilli(), Path: path})
		}
		if err != nil && h.ctx.Err() == nil {
			h.recvErr[t.ID] = airdropErrText(err)
			h.recvErrAt[t.ID] = time.Now()
		}
		h.mu.Unlock()
		if path != "" && err == nil {
			h.saved(t.ID, filepath.Base(path))
		}
		h.changed()
	}
	if len(rows) > 0 {
		go h.reloadSoon()
	}
}

// reloadSoon 收完一批后再对一次账，让「已保存，等待确认」尽快变成「已保存」。
func (h *airdropHost) reloadSoon() {
	select {
	case <-h.ctx.Done():
	case <-time.After(time.Second):
		h.mu.Lock()
		a := h.drop
		h.mu.Unlock()
		if a == nil {
			return
		}
		ctx, cancel := context.WithTimeout(h.ctx, 30*time.Second)
		defer cancel()
		if rows, err := a.Transfers(ctx); err == nil {
			h.mu.Lock()
			h.rows = rows
			h.mu.Unlock()
			h.changed()
		}
	}
}

// ---------- 发送 ----------

// checkSendable 在宿主侧核对用户选中的文件：只接受普通文件（不跟随符号链接 / 重解析点）、不超过 100 MiB。
func checkSendable(path string) (os.FileInfo, string) {
	st, err := os.Lstat(path)
	if err != nil {
		return nil, "读取文件失败：" + airdropErrText(err)
	}
	if !st.Mode().IsRegular() {
		return nil, "一次只能发送一个文件"
	}
	if st.Size() > protocol.MaxFileBytes {
		return nil, "文件超过 100 MiB，无法发送"
	}
	return st, ""
}

func newToken() string {
	var b [12]byte
	_, _ = rand.Read(b[:])
	return hex.EncodeToString(b[:])
}

func (h *airdropHost) sendable(to string) bool {
	if to == h.selfID || !protocol.DeviceID.MatchString(to) {
		return false
	}
	for _, p := range h.peers {
		if p.DeviceID == to && p.Profile != nil {
			return true
		}
	}
	return false
}

// prepareDrop：拖放松手后先核对文件，再让页面确认目标设备、文件名和大小。
func (h *airdropHost) prepareDrop(to, path string) {
	st, problem := checkSendable(path)
	h.mu.Lock()
	switch {
	case !h.sendable(to):
		h.message = "这台设备暂时不能接收文件"
	case problem != "":
		h.message = problem
	default:
		h.drops = &airdropDrop{token: newToken(), to: to, path: path, name: filepath.Base(path), size: st.Size()}
		h.message = ""
	}
	h.mu.Unlock()
	h.changed()
}

func (h *airdropHost) confirmDrop(token string, ok bool) {
	h.mu.Lock()
	d := h.drops
	if d == nil || d.token != token {
		h.mu.Unlock()
		return
	}
	h.drops = nil
	h.mu.Unlock()
	if ok {
		h.send(d.to, d.path)
	} else {
		h.changed()
	}
}

// send 由文件对话框的结果或确认后的拖放触发，path 只来自原生宿主。
func (h *airdropHost) send(to, path string) {
	st, problem := checkSendable(path)
	h.mu.Lock()
	a := h.drop
	if problem == "" && (a == nil || !h.sendable(to)) {
		problem = "这台设备暂时不能接收文件"
	}
	if problem != "" {
		h.message = problem
		h.mu.Unlock()
		h.changed()
		return
	}
	ctx, cancel := context.WithCancel(h.ctx)
	j := &airdropJob{token: newToken(), to: to, path: path, name: filepath.Base(path), size: st.Size(),
		started: time.Now().UnixMilli(), total: st.Size(), cancel: cancel}
	h.jobs[j.token] = j
	h.message = ""
	h.mu.Unlock()
	h.changed()

	go func() {
		defer cancel()
		id, err := a.Send(ctx, to, path, func(id string, n, total int64) {
			h.mu.Lock()
			j.id, j.bytes, j.total = id, n, total
			h.mu.Unlock()
			h.changed()
		})
		h.mu.Lock()
		if id != "" {
			j.id = id
			h.remember(airdropRecord{ID: id, Dir: "out", PeerID: to, Peer: h.peerName(to), Name: j.name,
				Size: j.size, Time: j.started, Path: path})
		}
		switch {
		case err == nil:
			j.done = true
		case ctx.Err() != nil:
			delete(h.jobs, j.token) // 用户取消：服务端状态（如有）显示「已取消发送」
		default:
			j.err = airdropErrText(err)
		}
		h.mu.Unlock()
		h.changed()
		h.reload()
	}()
}

// cancel：发件人「取消发送」（上传中或等待接收），或收件人取消本地下载。
func (h *airdropHost) cancel(id string) {
	h.mu.Lock()
	a := h.drop
	var serverID string
	for token, j := range h.jobs {
		if j.id == id || "job-"+token == id {
			if j.cancel != nil {
				j.cancel()
			}
			// 取消后服务端删掉信封：先把文件名和大小记下，记录不会退化成「文件 · 0 B」
			if j.id != "" && h.record(j.id) == nil {
				h.remember(airdropRecord{ID: j.id, Dir: "out", PeerID: j.to, Peer: h.peerName(j.to), Name: j.name,
					Size: j.size, Time: j.started, Path: j.path})
			}
			serverID = j.id
			if j.err != "" {
				delete(h.jobs, token) // 失败的任务直接从列表里清掉
			}
		}
	}
	if serverID == "" && protocol.TransferID.MatchString(id) {
		serverID = id
	}
	h.mu.Unlock()
	h.changed()
	if a == nil || serverID == "" {
		return
	}
	go func() {
		ctx, cancel := context.WithTimeout(h.ctx, 30*time.Second)
		defer cancel()
		if err := a.Cancel(ctx, serverID); err != nil {
			h.note(airdropErrText(err))
		}
		h.reload()
	}()
}

// reject：收件人拒收，服务端删除中转副本（页面已二次确认）。
func (h *airdropHost) reject(id string) {
	h.mu.Lock()
	a := h.drop
	h.mu.Unlock()
	if a == nil || !protocol.TransferID.MatchString(id) {
		return
	}
	go func() {
		ctx, cancel := context.WithTimeout(h.ctx, 30*time.Second)
		defer cancel()
		if err := a.Cancel(ctx, id); err != nil {
			h.note(airdropErrText(err))
		}
		h.reload()
	}()
}

// retryTransfer：发送失败用原文件重发；接收失败立即重新接收。
func (h *airdropHost) retryTransfer(id string) {
	h.mu.Lock()
	var again *airdropJob
	for token, j := range h.jobs {
		if j.err != "" && (j.id == id || "job-"+token == id) {
			again = j
			delete(h.jobs, token)
		}
	}
	if again == nil {
		delete(h.recvErr, id)
		delete(h.recvErrAt, id)
	}
	h.mu.Unlock()
	if again != nil {
		h.send(again.to, again.path)
		return
	}
	h.changed()
	go h.reload()
}

func (h *airdropHost) removeDevice(id string) {
	h.mu.Lock()
	a := h.drop
	h.mu.Unlock()
	if a == nil || id == h.selfID {
		return
	}
	go func() {
		ctx, cancel := context.WithTimeout(h.ctx, 30*time.Second)
		defer cancel()
		if err := a.RemoveDevice(ctx, id); err != nil {
			h.note(airdropErrText(err))
		}
		h.reload()
	}()
}

// savedPath 按传送 ID 查本机保存位置；文件已被移走或替换成链接时不返回。
func (h *airdropHost) savedPath(id string) string {
	h.mu.Lock()
	defer h.mu.Unlock()
	for _, r := range h.records {
		if r.ID == id && r.Dir == "in" && r.Path != "" {
			if st, err := os.Lstat(r.Path); err == nil && st.Mode().IsRegular() {
				return r.Path
			}
		}
	}
	return ""
}

func (h *airdropHost) revealTransfer(id string) {
	path := h.savedPath(id)
	if path == "" {
		h.note("文件已被移动或删除")
		return
	}
	if err := h.reveal(path); err != nil {
		h.note("无法打开所在文件夹")
	}
}

func (h *airdropHost) note(msg string) {
	h.mu.Lock()
	h.message = msg
	h.mu.Unlock()
	h.changed()
}

// handleAction 处理设置页发来的 airdrop* 动作；返回 false 表示不是隔空传送动作。
// airdropPick / airdropDrop 需要原生文件对话框或拖放结果，由平台层先处理，这里不接收任何路径。
func (h *airdropHost) handleAction(action, deviceID, transferID, token, name string, seq int) bool {
	switch action {
	case "airdropOpen":
		go h.reload()
	case "airdropRetry":
		h.retry()
	case "airdropConfirmSend":
		h.confirmDrop(token, true)
	case "airdropDismissSend":
		h.confirmDrop(token, false)
	case "airdropCancel":
		h.cancel(transferID)
	case "airdropReject":
		h.reject(transferID)
	case "airdropRetryTransfer":
		h.retryTransfer(transferID)
	case "airdropReveal":
		h.revealTransfer(transferID)
	case "airdropRemoveDevice":
		h.removeDevice(deviceID)
	case "airdropRename":
		h.rename(name, seq)
	default:
		return false
	}
	return true
}

// ---------- 状态快照 ----------

func (h *airdropHost) peerName(id string) string {
	for _, p := range h.peers {
		if p.DeviceID == id && p.Profile != nil {
			return p.Profile.Name
		}
	}
	for _, r := range h.records {
		if r.PeerID == id && r.Peer != "" {
			return r.Peer
		}
	}
	return "未知设备"
}

func (h *airdropHost) record(id string) *airdropRecord {
	for i := range h.records {
		if h.records[i].ID == id {
			return &h.records[i]
		}
	}
	return nil
}

// envelopeName 解开信封取文件名（清洗后）；失败时返回空串。
func (h *airdropHost) envelopeName(t protocol.Transfer) string {
	if t.Payload == nil {
		return ""
	}
	e, err := h.key.OpenEnvelope(t.Create(), t.To)
	if err != nil {
		return ""
	}
	return client.SafeName(e.FileName, t.ID)
}

// view 生成 airdrop 字段。paired / connected 来自同步连接状态。
func (h *airdropHost) view(paired, connected bool) *airdropView {
	h.mu.Lock()
	defer h.mu.Unlock()
	v := &airdropView{Phase: h.phase, Message: h.message, RenameSeq: h.renameSeq, RenameError: h.renameError,
		Devices: []airdropDeviceView{}, Inbox: []airdropXfer{}, Records: []airdropXfer{}}
	switch {
	case !paired:
		v.Phase, v.Message = "unpaired", ""
		return v
	case !connected && h.phase == "ok":
		v.Phase, v.Message = "network", "暂时连不上服务器，稍后自动重试"
	case !connected && h.phase == "":
		v.Phase = "checking"
	case h.phase == "":
		v.Phase = "checking"
	}
	v.Self = &airdropDeviceView{ID: h.selfID, Name: h.name, FormFactor: "desktop", Online: true, Valid: true}
	for _, p := range h.peers {
		if p.DeviceID == h.selfID {
			continue
		}
		d := airdropDeviceView{ID: p.DeviceID, Online: p.Online, LastSeenAt: p.LastSeenAt, FormFactor: "desktop", Valid: p.Profile != nil}
		if p.Profile != nil {
			d.Name, d.FormFactor = p.Profile.Name, p.Profile.FormFactor
		}
		v.Devices = append(v.Devices, d)
	}

	// 待接收：服务端 ready 的收件
	var done []airdropXfer
	for _, t := range h.rows.Inbox {
		x := airdropXfer{ID: t.ID, Dir: "in", PeerName: h.peerName(t.From), Time: t.Created, ExpiresAt: t.Expires}
		r := h.record(t.ID)
		if r != nil {
			x.FileName, x.Size = r.Name, r.Size
		}
		if t.Payload != nil {
			x.Size = t.Payload.Size
			if x.FileName == "" {
				x.FileName = h.envelopeName(t)
			}
		}
		if t.Finished != nil {
			x.Time = *t.Finished
		}
		switch t.State {
		case "ready":
			switch {
			case h.receiving[t.ID]:
				x.State = "receiving"
			case r != nil && r.Path != "":
				x.State = "savedPending"
			case h.recvErr[t.ID] != "":
				x.State, x.Error, x.CanRetry, x.CanReject = "failed", h.recvErr[t.ID], true, true
			default:
				x.State, x.CanReject = "ready", true
			}
			v.Inbox = append(v.Inbox, x)
			continue
		case "received":
			x.State = "saved"
			x.CanReveal = r != nil && r.Path != ""
		case "rejected", "cancelled", "expired":
			x.State = t.State
		default:
			continue
		}
		done = append(done, x)
	}

	// 发出：服务端记录 + 本地尚未出现在服务端的任务（上传前失败、刚开始上传）
	listed := map[string]bool{}
	for _, t := range h.rows.Sent {
		listed[t.ID] = true
		x := airdropXfer{ID: t.ID, Dir: "out", PeerName: h.peerName(t.To), Time: t.Created, ExpiresAt: t.Expires}
		if r := h.record(t.ID); r != nil {
			x.FileName, x.Size, x.Time = r.Name, r.Size, r.Time
		}
		if t.Payload != nil {
			x.Size = t.Payload.Size
			if x.FileName == "" {
				x.FileName = h.envelopeName(t)
			}
		}
		switch t.State {
		case "uploading":
			x.State, x.CanCancel = "sending", true
			x.Total = x.Size
			if t.Payload != nil && t.Payload.Count > 0 {
				x.Bytes = x.Size * int64(t.Payload.Next) / int64(t.Payload.Count)
			}
			for _, j := range h.jobs {
				if j.id == t.ID && !j.done {
					x.Bytes, x.Total = j.bytes, j.total
				}
			}
		case "ready":
			x.State, x.CanCancel = "waiting", true
		case "received", "rejected", "cancelled", "expired":
			x.State = t.State
		default:
			continue
		}
		done = append(done, x)
	}
	for token, j := range h.jobs {
		if j.id != "" && listed[j.id] {
			continue
		}
		id := j.id
		if id == "" {
			id = "job-" + token
		}
		x := airdropXfer{ID: id, Dir: "out", PeerName: h.peerName(j.to), FileName: j.name, Size: j.size, Time: j.started,
			Bytes: j.bytes, Total: j.total}
		switch {
		case j.err != "":
			x.State, x.Error, x.CanRetry, x.CanCancel = "failed", j.err, true, j.id != ""
		case j.done:
			x.State, x.CanCancel = "waiting", true
		default:
			x.State, x.CanCancel = "sending", true
		}
		done = append(done, x)
	}
	for i := range done {
		if done[i].FileName == "" {
			done[i].FileName = "文件"
		}
	}
	for i := range v.Inbox {
		if v.Inbox[i].FileName == "" {
			v.Inbox[i].FileName = "文件"
		}
	}
	sort.SliceStable(done, func(i, j int) bool { return done[i].Time > done[j].Time })
	if len(done) > airdropShownRecords {
		done = done[:airdropShownRecords]
	}
	v.Records = append(v.Records, done...)
	if d := h.drops; d != nil {
		v.Pending = &airdropPending{Token: d.token, DeviceName: h.peerName(d.to), FileName: d.name, Size: d.size}
	}
	return v
}

// changed 合并高频进度回调：最多每 200ms 让设置页刷新一次。
func (h *airdropHost) changed() {
	h.mu.Lock()
	if h.refreshing {
		h.mu.Unlock()
		return
	}
	h.refreshing = true
	wait := 200*time.Millisecond - time.Since(h.lastRefresh)
	h.mu.Unlock()
	time.AfterFunc(max(wait, 0), func() {
		h.mu.Lock()
		h.refreshing = false
		h.lastRefresh = time.Now()
		h.mu.Unlock()
		h.refresh()
	})
}

// ---------- 记录持久化 ----------

func (h *airdropHost) recordsFile(verifier string) string {
	return filepath.Join(h.stateDir, "airdrop-records-"+strings.Map(func(r rune) rune {
		if r == '/' || r == '\\' || r == '+' || r == '=' {
			return '_'
		}
		return r
	}, verifier)+".json")
}

func (h *airdropHost) loadRecords(verifier string) []airdropRecord {
	if verifier == "" {
		return nil
	}
	var rs []airdropRecord
	if b, err := os.ReadFile(h.recordsFile(verifier)); err == nil {
		_ = json.Unmarshal(b, &rs)
	}
	return rs
}

// keepMetadata：拒收 / 取消 / 过期后服务端删掉信封，文件名和大小随之消失；
// 趁还解得开时记进本地记录，之后一直用它。调用方持有 h.mu。
func (h *airdropHost) keepMetadata(rows protocol.Transfers) {
	for _, list := range []struct {
		dir string
		ts  []protocol.Transfer
	}{{"in", rows.Inbox}, {"out", rows.Sent}} {
		for _, t := range list.ts {
			if t.Payload == nil || h.record(t.ID) != nil {
				continue
			}
			name := h.envelopeName(t)
			if name == "" {
				continue
			}
			peer := t.From
			if list.dir == "out" {
				peer = t.To
			}
			h.remember(airdropRecord{ID: t.ID, Dir: list.dir, PeerID: peer, Peer: h.peerName(peer), Name: name,
				Size: t.Payload.Size, Time: t.Created})
		}
	}
}

// remember 记下或更新一条本地记录并落盘；调用方持有 h.mu。
func (h *airdropHost) remember(r airdropRecord) {
	if r.ID == "" || h.verifier == "" {
		return
	}
	kept := []airdropRecord{r}
	for _, old := range h.records {
		if old.ID != r.ID {
			kept = append(kept, old)
		}
	}
	if len(kept) > airdropMaxRecords {
		kept = kept[:airdropMaxRecords]
	}
	h.records = kept
	if b, err := json.Marshal(kept); err == nil {
		_ = writeFileAtomic(h.recordsFile(h.verifier), b)
	}
}

func writeFileAtomic(path string, data []byte) error {
	if err := os.MkdirAll(filepath.Dir(path), 0o700); err != nil {
		return err
	}
	tmp := path + ".tmp"
	if err := os.WriteFile(tmp, data, 0o600); err != nil {
		return err
	}
	return os.Rename(tmp, path)
}

// airdropErrText 把错误换成给普通用户看的原因（网络、权限、空间、校验、过期）。
func airdropErrText(err error) string {
	var he client.HTTPError
	switch {
	case err == nil:
		return ""
	case errors.Is(err, context.Canceled):
		return "已取消"
	case errors.Is(err, client.ErrTooLarge), errors.Is(err, client.ErrUpgrade), errors.Is(err, client.ErrPairing), errors.Is(err, client.ErrHTTPS):
		return err.Error()
	case errors.As(err, &he):
		switch he.Status {
		case 404, 410:
			return "文件已过期，请对方重新发送"
		case 409:
			return "传送状态已变化，请刷新后重试"
		case 413, 507:
			return "中转服务器空间不足"
		case 429:
			return "请求太频繁，请稍后重试"
		}
		return "中转服务器暂时出错，请重试"
	case errors.Is(err, os.ErrPermission):
		return "没有权限读写这个文件"
	case errors.Is(err, syscall.ENOSPC):
		return "磁盘空间不足"
	case errors.Is(err, protocol.ErrInvalid):
		return "文件校验失败"
	case errors.Is(err, context.DeadlineExceeded):
		return "网络超时，请重试"
	case strings.Contains(err.Error(), "一次只能发送一个文件"):
		return "一次只能发送一个文件"
	}
	return "网络异常，请重试"
}
