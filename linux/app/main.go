//go:build linux

package main

import (
	"bufio"
	"context"
	"encoding/json"
	"fmt"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"sync"
	"time"

	"qi/sync/client"
	"qi/sync/protocol"
)

var version = "1.3.1"

type rpcReq struct {
	Cmd    string   `json:"cmd"`
	Scheme string   `json:"scheme,omitempty"`
	Label  string   `json:"label,omitempty"`
	Rime   []string `json:"rime,omitempty"`
	Sym    string   `json:"sym,omitempty"`
	Ctrl   bool     `json:"ctrl,omitempty"`
	Alt    bool     `json:"alt,omitempty"`
	Shift  bool     `json:"shift,omitempty"`
	Server string   `json:"server,omitempty"`
	Code   string   `json:"code,omitempty"`
	Manual bool     `json:"manual,omitempty"`
	Beta   bool     `json:"beta,omitempty"`
	// airdrop_send：yiqi-ui 用 GtkFileChooserNative / 原生拖放选中文件后发来（页面动作只能走 cmd "ui"，带不了路径）
	To   string `json:"to,omitempty"`
	Path string `json:"path,omitempty"`
	Drop bool   `json:"drop,omitempty"`
	// UI 是设置页 desktop-ui 发来的原始动作 JSON（cmd 为 "ui" 时），见 desktop-ui/BRIDGE.md 第 3 节。
	UI json.RawMessage `json:"ui,omitempty"`
}

type stateResp struct {
	OK            bool          `json:"ok"`
	Error         string        `json:"error,omitempty"`
	Version       string        `json:"version"`
	Scheme        client.Scheme `json:"scheme"`
	SchemeTitle   string        `json:"scheme_title"`
	Hotkey        client.Hotkey `json:"hotkey"`
	IsDefaultKey  bool          `json:"is_default_key"`
	Status        client.Status `json:"status"`
	StatusLabel   string        `json:"status_label"`
	ServerHost    string        `json:"server_host"`
	Paired        bool          `json:"paired"`
	InviteCode    string        `json:"invite_code"`
	InviteLeft    int           `json:"invite_left"`
	Message       string        `json:"message"`
	Busy          bool          `json:"busy"`
	UpdateVersion string        `json:"update_version"`
	UpdateMessage string        `json:"update_message"`
	UpdateBusy    bool          `json:"update_busy"`
	CheckMessage  string        `json:"check_message"`
	Beta          bool          `json:"beta"`
	Framework     string        `json:"framework"`
	// UI 是按 desktop-ui/BRIDGE.md 字段名整理好的快照，yiqi-ui 直接交给 window.yiqiRender。
	UI uiState `json:"ui"`
	// AirdropNotice 是最近一次「文件已保存」，yiqi-ui 看到 seq 变大就弹系统通知
	AirdropNotice airdropNotice `json:"airdrop_notice"`
}

type Daemon struct {
	store     *client.Store
	rime      *client.RimeState
	framework string
	syncer    *client.Syncer
	clip      LinuxClipboard
	ctx       context.Context
	cancel    context.CancelFunc

	mu            sync.Mutex
	pairCode      string
	message       string
	busy          bool
	update        *client.Release
	updateMessage string
	updateBusy    bool
	checkMessage  string
	hotkeyError   string
	lastClip      string
	// staleClip 是收到远端剪贴板、写入本机之前的旧内容；写入生效前轮询读到它时不能当成「本机新复制」再发出去，
	// 否则旧内容会回传覆盖整个同步组。
	staleClip string

	imReady     bool
	imCheckedAt time.Time

	// 隔空传送：守护进程常驻持有，关掉设置窗口不影响后台收发
	air    *airdropHost
	notice airdropNotice
}

type airdropNotice struct {
	Seq  int    `json:"seq"`
	ID   string `json:"id"`
	Name string `json:"name"`
}

func newDaemon() *Daemon {
	store := client.NewStore(configDir())
	dirs, fw := detectRimeDirs()
	rime := client.NewRimeState(dirs...)
	shared := filepath.Join(dataDir(), "rime-data")
	if exe, _ := os.Executable(); exe == "/usr/bin/yiqi" {
		shared = packagedRimeDir
		if err := installPackagedRime(dirs); err != nil {
			fmt.Fprintln(os.Stderr, err)
		}
	}
	rime.EnsureUserCopies(shared)
	clip := LinuxClipboard{}
	d := &Daemon{store: store, rime: rime, framework: fw, clip: clip}
	syncer := client.NewSyncer(store.DeviceID(), syncClipboard{d})
	// T2: Fcitx5 / IBus 没有从外部触发「同步用户资料」的入口，这里只收发快照，合并要用户在输入法菜单里点「同步」。
	syncer.Dict = &client.DictSync{Dirs: dirs}
	ctx, cancel := context.WithCancel(context.Background())

	d.syncer = syncer
	d.ctx = ctx
	d.cancel = cancel
	d.pairCode = store.PairCode()
	d.air = newAirdropHost(ctx, "linux", dataDir(), downloadsDir(), store.DeviceID())
	d.air.saved = func(id, name string) {
		d.mu.Lock()
		d.notice = airdropNotice{d.notice.Seq + 1, id, name}
		d.mu.Unlock()
	}
	d.air.reveal = revealInFileManager
	d.air.setPairing(d.pairCode)
	syncer.AirDrop = d.air.clientHost()
	syncer.OnClip = func(c protocol.Clip) {
		d.mu.Lock()
		d.lastClip = c.Text
		d.mu.Unlock()
	}
	return d
}

func assetNameForLinux() string {
	if runtime.GOARCH == "arm64" {
		return "YiQi-Linux-arm64.tar.gz"
	}
	return "YiQi-Linux-x86_64.tar.gz"
}

func (d *Daemon) snapshot(errMsg string) stateResp {
	d.mu.Lock()
	paired := d.pairCode != ""
	msg := d.message
	busy := d.busy
	upd := d.update
	updMsg := d.updateMessage
	updBusy := d.updateBusy
	checkMsg := d.checkMessage
	hkErr := d.hotkeyError
	notice := d.notice
	d.mu.Unlock()
	imReady := d.imReadyCached()

	invCode, invExp := d.syncer.InviteInfo()
	left := 0
	if invCode != "" {
		left = max(0, int(time.Until(invExp).Seconds()))
	}
	sc := d.rime.Scheme()
	hk := d.rime.Hotkey()
	st := d.syncer.Status()
	resp := stateResp{
		OK:            errMsg == "",
		Error:         errMsg,
		Version:       version,
		Scheme:        sc,
		SchemeTitle:   sc.Title(),
		Hotkey:        hk,
		IsDefaultKey:  hk.Equal(client.DefaultHotkey),
		Status:        st,
		StatusLabel:   st.Label(),
		ServerHost:    d.syncer.ServerHost(),
		Paired:        paired,
		InviteCode:    invCode,
		InviteLeft:    left,
		Message:       msg,
		Busy:          busy,
		UpdateMessage: updMsg,
		UpdateBusy:    updBusy,
		CheckMessage:  checkMsg,
		Beta:          d.store.BetaUpdates(),
		Framework:     d.framework,
	}
	if upd != nil {
		resp.UpdateVersion = upd.Version
	}
	resp.UI = uiState{
		Version:           version,
		Platform:          "linux",
		Scheme:            uiScheme(sc),
		HotkeyLabel:       hk.Label,
		HotkeyIsDefault:   resp.IsDefaultKey,
		HotkeyError:       hkErr,
		SchemeNote:        linuxSchemeNote,
		IMReady:           imReady,
		Status:            string(st),
		StatusLabel:       resp.StatusLabel,
		ServerHost:        resp.ServerHost,
		Paired:            paired,
		InviteCode:        invCode,
		InviteSecondsLeft: left,
		Busy:              busy,
		Message:           msg,
		UpdateVersion:     resp.UpdateVersion,
		UpdateMessage:     updMsg,
		UpdateBusy:        updBusy,
		CheckMessage:      checkMsg,
		BetaUpdates:       resp.Beta,
	}
	if !imReady {
		resp.UI.IMGuide = guideFor(d.framework)
	}
	resp.UI.AirDrop = d.air.view(paired, st == client.StatusConnected)
	resp.AirdropNotice = notice
	return resp
}

// imReadyCached 设置页每秒轮询一次快照；输入法是否已启用要读配置或调 gsettings，缓存 3 秒。
func (d *Daemon) imReadyCached() bool {
	d.mu.Lock()
	fresh := time.Since(d.imCheckedAt) < 3*time.Second
	ready := d.imReady
	d.mu.Unlock()
	if fresh {
		return ready
	}
	ready = d.framework != "" && imEnabled(d.framework)
	d.mu.Lock()
	d.imReady = ready
	d.imCheckedAt = time.Now()
	d.mu.Unlock()
	return ready
}

func (d *Daemon) checkUpdate(manual bool) {
	if manual {
		d.mu.Lock()
		d.checkMessage = "正在检查…"
		d.mu.Unlock()
	}
	go func() {
		rel, ok := client.CheckUpdate(d.ctx, nil, "", version, assetNameForLinux(), d.store.BetaUpdates())
		d.mu.Lock()
		d.update = rel
		if manual || d.checkMessage == "正在检查…" {
			if rel != nil {
				d.checkMessage = ""
			} else if ok {
				d.checkMessage = "已是最新版本"
			} else {
				d.checkMessage = "暂时无法检查更新，请稍后再试"
			}
		}
		d.mu.Unlock()
		if rel != nil {
			d.store.SetUpdateAvailable(rel.Version)
		} else {
			d.store.SetUpdateAvailable("")
		}
	}()
}

func (d *Daemon) installUpdate() {
	d.mu.Lock()
	rel := d.update
	if rel == nil || d.updateBusy {
		d.mu.Unlock()
		return
	}
	d.updateBusy = true
	d.updateMessage = fmt.Sprintf("正在下载 %s…", rel.Version)
	d.mu.Unlock()

	go func() {
		tmpDir, err := os.MkdirTemp("", "yiqi-update-*")
		if err != nil {
			d.failUpdate("创建临时目录失败：" + err.Error())
			return
		}
		tarPath := filepath.Join(tmpDir, assetNameForLinux())
		if err := client.DownloadRelease(d.ctx, nil, *rel, tarPath); err != nil {
			d.failUpdate(fmt.Sprintf("下载失败：%v，请稍后重试。", err))
			return
		}
		d.setUpdateMessage("正在安装新版本…")
		extDir := filepath.Join(tmpDir, "pkg")
		_ = os.MkdirAll(extDir, 0o755)
		if out, err := exec.Command("tar", "-xzf", tarPath, "-C", extDir).CombinedOutput(); err != nil {
			d.failUpdate("解压失败：" + strings.TrimSpace(string(out)))
			return
		}
		installer := filepath.Join(extDir, "install.sh")
		if out, err := exec.Command("bash", installer, "--upgrade").CombinedOutput(); err != nil {
			d.failUpdate("安装失败：" + strings.TrimSpace(string(out)))
			return
		}
		d.setUpdateMessage("更新已完成，即将重新启动…")
		time.AfterFunc(800*time.Millisecond, func() {
			d.cancel()
		})
	}()
}

func (d *Daemon) setUpdateMessage(s string) {
	d.mu.Lock()
	d.updateMessage = s
	d.mu.Unlock()
}

func (d *Daemon) failUpdate(s string) {
	d.mu.Lock()
	d.updateMessage = s
	d.updateBusy = false
	d.mu.Unlock()
}

func (d *Daemon) setHotkeyError(s string) {
	d.mu.Lock()
	d.hotkeyError = s
	d.mu.Unlock()
}

func (d *Daemon) pollClipboard() {
	if cur, err := d.clip.Read(); err == nil {
		d.mu.Lock()
		d.lastClip = cur
		d.mu.Unlock()
	}
	t := time.NewTicker(400 * time.Millisecond)
	defer t.Stop()
	for {
		select {
		case <-d.ctx.Done():
			return
		case <-t.C:
			cur, err := d.clip.Read()
			if err != nil || cur == "" {
				continue
			}
			if d.noteLocalClipboard(cur) {
				d.syncer.OnLocalCopy(cur)
			}
		}
	}
}

// syncClipboard 是交给同步器的剪贴板：写入远端正文前先记下 lastClip / staleClip，轮询就不会把它或旧内容回传。
type syncClipboard struct{ d *Daemon }

func (c syncClipboard) Read() (string, error) { return c.d.clip.Read() }

func (c syncClipboard) Write(text string) error {
	c.d.mu.Lock()
	if c.d.lastClip != text {
		c.d.staleClip = c.d.lastClip
	}
	c.d.lastClip = text
	c.d.mu.Unlock()
	return c.d.clip.Write(text)
}

// noteLocalClipboard 记录轮询读到的剪贴板，返回它是否是需要发送的本机新复制。
func (d *Daemon) noteLocalClipboard(cur string) bool {
	d.mu.Lock()
	defer d.mu.Unlock()
	return noteClip(&d.lastClip, &d.staleClip, cur)
}

func (d *Daemon) handleReq(req rpcReq) stateResp {
	switch req.Cmd {
	case "state":
		return d.snapshot("")
	case "set_scheme":
		sc := client.SchemeFlypy
		if req.Scheme == string(client.SchemeQuanpin) {
			sc = client.SchemeQuanpin
		}
		_ = d.rime.RequestScheme(sc)
		return d.snapshot("")
	case "toggle_scheme":
		_ = d.rime.RequestScheme(d.rime.Scheme().Toggle())
		return d.snapshot("")
	case "set_hotkey":
		if req.Sym != "" {
			h, ok := HotkeyFromKeysym(req.Sym, req.Ctrl, req.Alt, req.Shift)
			if !ok {
				return d.snapshot(hotkeyRule)
			}
			d.setHotkeyError("")
			_ = d.rime.SetHotkey(h)
		} else if req.Label != "" && len(req.Rime) > 0 {
			_ = d.rime.SetHotkey(client.Hotkey{Label: req.Label, Rime: req.Rime})
		}
		return d.snapshot("")
	case "reset_hotkey":
		d.setHotkeyError("")
		_ = d.rime.SetHotkey(client.DefaultHotkey)
		return d.snapshot("")
	case "ui":
		a, ok := parseUIAction(req.UI)
		if !ok {
			return d.snapshot("bad ui action")
		}
		d.handleUI(a)
		return d.snapshot("")
	case "join", "register":
		d.pair(req.Cmd == "register", req.Server, req.Code)
		return d.snapshot("")
	case "airdrop_send":
		// 只由 yiqi-ui 的原生文件选择器 / 原生拖放发出；路径必须是绝对路径，文件本身在 airdropHost 里再核对
		if req.Path != "" && filepath.IsAbs(req.Path) {
			if req.Drop {
				d.air.prepareDrop(req.To, req.Path)
			} else {
				d.air.send(req.To, req.Path)
			}
		}
		return d.snapshot("")
	case "start_invite":
		if err := d.startInvite(); err != nil {
			return d.snapshot(err.Error())
		}
		return d.snapshot("")
	case "stop_invite":
		d.syncer.StopInvite()
		return d.snapshot("")
	case "leave":
		d.leave()
		return d.snapshot("")
	case "set_beta":
		d.setBeta(req.Beta)
		return d.snapshot("")
	case "check_update":
		d.checkUpdate(req.Manual)
		return d.snapshot("")
	case "install_update":
		d.installUpdate()
		return d.snapshot("")
	case "quit":
		go func() {
			time.Sleep(100 * time.Millisecond)
			d.cancel()
		}()
		return d.snapshot("")
	default:
		return d.snapshot("unknown command")
	}
}

// handleUI C2, C3, C7: 执行设置页发来的语义动作，结果随后一份快照回给页面。
func (d *Daemon) handleUI(a uiAction) {
	switch a.Action {
	case "chooseScheme":
		if sc, ok := schemeFromUI(a.Scheme); ok {
			_ = d.rime.RequestScheme(sc)
		}
	case "recordHotkey":
		// Linux 上快捷键由输入法引擎处理，没有全局注册需要临时让出；进入录制时清掉上次的错误提示。
		if a.Active {
			d.setHotkeyError("")
		}
	case "setHotkey":
		h, reason := HotkeyFromCode(a.Code, a.Ctrl, a.Alt, a.Shift, a.Meta)
		if reason != "" {
			d.setHotkeyError(reason)
			return
		}
		if err := d.rime.SetHotkey(h); err != nil {
			d.setHotkeyError("保存快捷键失败：" + err.Error())
			return
		}
		d.setHotkeyError("")
	case "resetHotkey":
		d.setHotkeyError("")
		_ = d.rime.SetHotkey(client.DefaultHotkey)
	case "join", "register":
		d.pair(a.Action == "register", a.Server, a.Pair)
	case "startInvite":
		_ = d.startInvite()
	case "stopInvite":
		d.syncer.StopInvite()
	case "leave":
		d.leave()
	case "checkUpdate":
		d.checkUpdate(true)
	case "installUpdate":
		d.installUpdate()
	case "setBetaUpdates":
		d.setBeta(a.Enabled)
	case "openImSettings":
		openIMSettings(d.framework)
		d.mu.Lock()
		d.imCheckedAt = time.Time{}
		d.mu.Unlock()
	default:
		// 隔空传送动作；airdropPick / airdropDrop 在 yiqi-ui 里换成原生文件选择，不会带路径到这里
		d.air.handleAction(a.Action, a.DeviceID, a.TransferID, a.Token, a.Name, a.Seq)
	}
}

func (d *Daemon) setBeta(on bool) {
	d.store.SetBetaUpdates(on)
	d.checkUpdate(true)
}

func (d *Daemon) pair(register bool, server, code string) {
	d.mu.Lock()
	if d.busy {
		d.mu.Unlock()
		return
	}
	d.busy = true
	if register {
		d.message = "正在注册…"
	} else {
		d.message = "正在加入…"
	}
	d.mu.Unlock()
	go func() {
		var pairCode string
		var err error
		if register {
			pairCode, err = client.Register(d.ctx, nil, server, code)
		} else {
			pairCode, err = client.Join(d.ctx, nil, server, code)
		}
		d.mu.Lock()
		d.busy = false
		if err != nil {
			d.message = err.Error()
		} else {
			_ = d.store.SetPairCode(pairCode)
			d.pairCode = pairCode
			d.message = ""
		}
		d.mu.Unlock()
		if err == nil {
			d.air.setPairing(pairCode)
			d.syncer.Configure(pairCode)
		}
	}()
}

func (d *Daemon) startInvite() error {
	_, _, err := d.syncer.StartInvite()
	d.mu.Lock()
	if err != nil {
		d.message = err.Error()
	} else {
		d.message = ""
	}
	d.mu.Unlock()
	return err
}

func (d *Daemon) leave() {
	d.syncer.StopInvite()
	_ = d.store.SetPairCode("")
	d.mu.Lock()
	d.pairCode = ""
	d.message = ""
	d.mu.Unlock()
	d.air.setPairing("")
	d.syncer.Configure("")
}

func (d *Daemon) serveSocket() error {
	sock := socketPath()
	_ = os.Remove(sock)
	ln, err := net.Listen("unix", sock)
	if err != nil {
		return err
	}
	_ = os.Chmod(sock, 0o600)
	go func() {
		<-d.ctx.Done()
		_ = ln.Close()
		_ = os.Remove(sock)
	}()
	for {
		conn, err := ln.Accept()
		if err != nil {
			if d.ctx.Err() != nil {
				return nil
			}
			continue
		}
		go func(c net.Conn) {
			defer c.Close()
			sc := bufio.NewScanner(c)
			sc.Buffer(make([]byte, 4096), 1<<20)
			if !sc.Scan() {
				return
			}
			var req rpcReq
			if json.Unmarshal(sc.Bytes(), &req) != nil {
				return
			}
			resp := d.handleReq(req)
			b, _ := json.Marshal(resp)
			_, _ = c.Write(append(b, '\n'))
		}(conn)
	}
}

func sendRPC(req rpcReq) (*stateResp, error) {
	conn, err := net.DialTimeout("unix", socketPath(), 2*time.Second)
	if err != nil {
		return nil, err
	}
	defer conn.Close()
	_ = conn.SetDeadline(time.Now().Add(5 * time.Second))
	b, _ := json.Marshal(req)
	if _, err := conn.Write(append(b, '\n')); err != nil {
		return nil, err
	}
	line, err := bufio.NewReader(conn).ReadBytes('\n')
	if err != nil {
		return nil, err
	}
	var resp stateResp
	if err := json.Unmarshal(line, &resp); err != nil {
		return nil, err
	}
	return &resp, nil
}

func launchUI(args ...string) {
	exe, err := os.Executable()
	if err == nil {
		cand := filepath.Join(filepath.Dir(exe), "yiqi-ui")
		if _, err := os.Stat(cand); err == nil {
			_ = exec.Command(cand, args...).Start()
			return
		}
	}
	if p, err := exec.LookPath("yiqi-ui"); err == nil {
		_ = exec.Command(p, args...).Start()
	}
}

func main() {
	bg := false
	settings := false
	toggle := false
	status := false
	for _, a := range os.Args[1:] {
		switch a {
		case "--install-rime":
			dirs, _ := detectRimeDirs()
			if err := installPackagedRime(dirs); err != nil {
				fmt.Fprintln(os.Stderr, err)
				os.Exit(1)
			}
			return
		case "--background":
			bg = true
		case "--settings":
			settings = true
		case "--toggle-scheme":
			toggle = true
		case "--status":
			status = true
		}
	}

	if toggle {
		if _, err := sendRPC(rpcReq{Cmd: "toggle_scheme"}); err != nil {
			dirs, _ := detectRimeDirs()
			r := client.NewRimeState(dirs...)
			_ = r.RequestScheme(r.Scheme().Toggle())
		}
		return
	}
	if status {
		resp, err := sendRPC(rpcReq{Cmd: "state"})
		if err != nil {
			fmt.Fprintln(os.Stderr, "yiqi daemon not running")
			os.Exit(1)
		}
		b, _ := json.MarshalIndent(resp, "", "  ")
		fmt.Println(string(b))
		return
	}

	// 如果后台服务已在运行，直接拉起设置界面
	if _, err := sendRPC(rpcReq{Cmd: "state"}); err == nil {
		if !bg || settings {
			launchUI("--settings")
		}
		return
	}

	// 非 --background 时先在后台拉起守护进程并打开设置界面
	if !bg {
		exe, _ := os.Executable()
		cmd := exec.Command(exe, "--background")
		_ = cmd.Start()
		for i := 0; i < 20; i++ {
			time.Sleep(100 * time.Millisecond)
			if _, err := sendRPC(rpcReq{Cmd: "state"}); err == nil {
				break
			}
		}
		launchUI("--settings")
		return
	}

	d := newDaemon()
	go probeGlyphs(d.ctx, d.rime.Dirs)
	go d.syncer.Start(d.ctx)
	d.syncer.Configure(d.pairCode)
	go d.pollClipboard()
	d.checkUpdate(false)
	go func() {
		t := time.NewTicker(6 * time.Hour)
		defer t.Stop()
		for {
			select {
			case <-d.ctx.Done():
				return
			case <-t.C:
				d.checkUpdate(false)
			}
		}
	}()

	first := !d.store.Welcomed()
	if first {
		d.store.MarkWelcomed()
		reloadInputMethod(d.framework)
	}
	if first || d.pairCode == "" {
		launchUI("--tray", "--settings")
	} else {
		launchUI("--tray")
	}

	_ = d.serveSocket()
}
