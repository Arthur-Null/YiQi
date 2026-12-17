package main

import (
	"encoding/json"
	"strings"

	"qi/sync/client"
)

// uiState C2, C3, C6: 下发给共享设置页 desktop-ui 的状态快照，字段与 desktop-ui/BRIDGE.md 第 2 节一一对应。
// theme 由 yiqi-ui 读取系统深浅色后自行下发，这里不带。
type uiState struct {
	Version           string   `json:"version"`
	Platform          string   `json:"platform"`
	Scheme            string   `json:"scheme"`
	HotkeyLabel       string   `json:"hotkeyLabel"`
	HotkeyIsDefault   bool     `json:"hotkeyIsDefault"`
	HotkeyError       string   `json:"hotkeyError"`
	SchemeNote        string   `json:"schemeNote"`
	IMReady           bool     `json:"imReady"`
	IMGuide           *imGuide `json:"imGuide"`
	Status            string   `json:"status"`
	StatusLabel       string   `json:"statusLabel"`
	ServerHost        string   `json:"serverHost"`
	Paired            bool     `json:"paired"`
	InviteCode        string   `json:"inviteCode"`
	InviteSecondsLeft int      `json:"inviteSecondsLeft"`
	Busy              bool     `json:"busy"`
	Message           string   `json:"message"`
	UpdateVersion     string   `json:"updateVersion"`
	UpdateMessage     string   `json:"updateMessage"`
	UpdateBusy        bool     `json:"updateBusy"`
	CheckMessage      string   `json:"checkMessage"`
	BetaUpdates       bool     `json:"betaUpdates"`
	// AirDrop 是隔空传送页的状态（BRIDGE.md 第 7 节）
	AirDrop *airdropView `json:"airdrop"`
}

type imGuide struct {
	Title  string   `json:"title"`
	Steps  []string `json:"steps"`
	Note   string   `json:"note"`
	Button string   `json:"button"`
}

// uiAction 是设置页发来的语义动作（desktop-ui/BRIDGE.md 第 3 节），由 yiqi-ui 原样转给守护进程。
type uiAction struct {
	Action  string `json:"action"`
	Scheme  string `json:"scheme"`
	Active  bool   `json:"active"`
	Ctrl    bool   `json:"ctrl"`
	Alt     bool   `json:"alt"`
	Shift   bool   `json:"shift"`
	Meta    bool   `json:"meta"`
	Key     string `json:"key"`
	Code    string `json:"code"`
	Label   string `json:"label"`
	Server  string `json:"server"`
	Pair    string `json:"-"`
	Enabled bool   `json:"enabled"`
	// 隔空传送：只有 ID、令牌和名称，没有任何本地路径字段
	DeviceID   string `json:"deviceId"`
	TransferID string `json:"transferId"`
	Token      string `json:"token"`
	Name       string `json:"name"`
	Seq        int    `json:"seq"`
}

// 设置页里的配对临时密码与快捷键 code 同名，单独解出来。
func parseUIAction(raw json.RawMessage) (uiAction, bool) {
	var a uiAction
	if json.Unmarshal(raw, &a) != nil || a.Action == "" {
		return uiAction{}, false
	}
	if a.Action == "join" || a.Action == "register" {
		a.Pair, a.Code = a.Code, ""
	}
	return a, true
}

const linuxSchemeNote = hotkeyRule + "也可以点任务栏的一炁图标切换。"

func uiScheme(s client.Scheme) string {
	if s == client.SchemeQuanpin {
		return "quanpin"
	}
	return "flypy"
}

func schemeFromUI(s string) (client.Scheme, bool) {
	switch s {
	case "quanpin":
		return client.SchemeQuanpin, true
	case "flypy":
		return client.SchemeFlypy, true
	}
	return "", false
}

// guideFor C1, C6: 输入法框架未就绪时给普通用户看的启用步骤，不出现 Rime 配置文件等术语。
func guideFor(framework string) *imGuide {
	switch framework {
	case "fcitx5":
		return &imGuide{
			Title: "还差一步：把一炁添加到输入法",
			Steps: []string{
				"点下面的「打开输入法设置」",
				"在右侧「可用输入法」里搜索「中州韵」，选中后点「<」添加到左侧",
				"点「应用」，之后按 Ctrl + 空格 即可切换到一炁",
			},
			Note:   "添加好后这里会自动消失。",
			Button: "打开输入法设置",
		}
	case "ibus":
		return &imGuide{
			Title: "还差一步：把一炁添加到输入法",
			Steps: []string{
				"点下面的「打开输入法设置」",
				"在「输入源」或「输入法」里点「+」，选「中文」→「中州韵」",
				"之后按 Super + 空格 即可切换到一炁",
			},
			Note:   "添加好后这里会自动消失。",
			Button: "打开输入法设置",
		}
	}
	return &imGuide{
		Title: "还差一步：安装输入法框架",
		Steps: []string{
			"一炁需要系统的 Fcitx5 或 IBus 输入法框架",
			"Debian / Ubuntu：sudo apt install fcitx5-rime（或 ibus-rime）",
			"Arch：sudo pacman -S fcitx5-rime（或 ibus-rime）",
			"安装后注销重新登录，再打开一炁设置",
		},
		Note: "装好后这里会自动显示下一步。",
	}
}

// fcitxProfileHasRime 在 ~/.config/fcitx5/profile 的输入法分组里找 Name=rime 条目。
func fcitxProfileHasRime(profile string) bool {
	inItems := false
	for _, line := range strings.Split(profile, "\n") {
		line = strings.TrimSpace(line)
		if strings.HasPrefix(line, "[") {
			inItems = strings.Contains(line, "/Items/")
			continue
		}
		if inItems && line == "Name=rime" {
			return true
		}
	}
	return false
}

// noteClip C3: 判断轮询读到的剪贴板 cur 是否为本机新复制。与上次相同不发；远端正文写入生效前读到的旧内容（stale）不发；
// 一旦读到远端正文本身，说明写入已生效，清掉 stale。
func noteClip(last, stale *string, cur string) bool {
	if cur == *last {
		*stale = ""
		return false
	}
	if *stale != "" && cur == *stale {
		return false
	}
	*last = cur
	*stale = ""
	return true
}
