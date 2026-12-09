package main

import (
	"strings"

	"qi/sync/client"
)

type keySpec struct {
	base    string
	shifted string
	label   string
}

// symKeys 是数字与标点在 Rime 里的键名（含 Shift 后的替代写法），与 Linux 版 linux/app/hotkey.go 同一张表。
var symKeys = map[string]keySpec{
	"0": {"0", "parenright", "0"}, "1": {"1", "exclam", "1"}, "2": {"2", "at", "2"},
	"3": {"3", "numbersign", "3"}, "4": {"4", "dollar", "4"}, "5": {"5", "percent", "5"},
	"6": {"6", "asciicircum", "6"}, "7": {"7", "ampersand", "7"}, "8": {"8", "asterisk", "8"},
	"9":     {"9", "parenleft", "9"},
	"minus": {"minus", "underscore", "-"}, "equal": {"equal", "plus", "="},
	"bracketleft": {"bracketleft", "braceleft", "["}, "bracketright": {"bracketright", "braceright", "]"},
	"backslash": {"backslash", "bar", "\\"}, "semicolon": {"semicolon", "colon", ";"},
	"apostrophe": {"apostrophe", "quotedbl", "'"}, "comma": {"comma", "less", ","},
	"period": {"period", "greater", "."}, "slash": {"slash", "question", "/"},
	"grave": {"grave", "asciitilde", "`"}, "space": {"space", "", "Space"}, "Tab": {"Tab", "", "Tab"},
}

// domCodeKeys 把设置页上报的物理键位 KeyboardEvent.code 映射到上表，不受 Shift 与键盘布局影响。
var domCodeKeys = map[string]string{
	"Backquote": "grave", "Minus": "minus", "Equal": "equal",
	"BracketLeft": "bracketleft", "BracketRight": "bracketright", "Backslash": "backslash",
	"Semicolon": "semicolon", "Quote": "apostrophe", "Comma": "comma", "Period": "period", "Slash": "slash",
	"Space": "space", "Tab": "Tab",
}

const (
	hotkeyRule      = "快捷键需包含 Ctrl 或 Alt（F1–F12 可单独使用）。"
	hotkeyNoWinKey  = "Windows 会占用 Win 键组合，请改用 Ctrl 或 Alt 组合。"
	hotkeyUnsupport = "暂不支持这个按键，请换一个组合。"
)

// HotkeyFromCode C2: 将设置页录制到的 KeyboardEvent.code（KeyA、Digit1、F5、Numpad3、Backquote…）与修饰键转为 Rime 快捷键。
// 规则与 Linux 版一致：必须含 Ctrl 或 Alt（F1–F24 可单独使用）。Windows 上 Win 键组合大多被系统占用，一律拒绝。
// 失败时返回给用户看的原因。
func HotkeyFromCode(code string, ctrl, alt, shift, meta bool) (client.Hotkey, string) {
	var spec keySpec
	isF := false
	switch {
	case len(code) == 4 && strings.HasPrefix(code, "Key") && code[3] >= 'A' && code[3] <= 'Z':
		spec = keySpec{base: strings.ToLower(code[3:]), label: code[3:]}
	case len(code) == 6 && strings.HasPrefix(code, "Digit") && code[5] >= '0' && code[5] <= '9':
		spec = symKeys[code[5:]]
	case len(code) == 7 && strings.HasPrefix(code, "Numpad") && code[6] >= '0' && code[6] <= '9':
		spec = keySpec{base: "KP_" + code[6:], label: "Num " + code[6:]}
	case isFunctionKey(code):
		spec, isF = keySpec{base: code, label: code}, true
	default:
		if sym, ok := domCodeKeys[code]; ok {
			spec = symKeys[sym]
		}
	}
	if spec.base == "" {
		return client.Hotkey{}, hotkeyUnsupport
	}
	if meta {
		return client.Hotkey{}, hotkeyNoWinKey
	}
	if !ctrl && !alt && !isF {
		return client.Hotkey{}, hotkeyRule
	}
	var mods, labels []string
	if ctrl {
		mods = append(mods, "Control")
		labels = append(labels, "Ctrl")
	}
	if alt {
		mods = append(mods, "Alt")
		labels = append(labels, "Alt")
	}
	if shift {
		mods = append(mods, "Shift")
		labels = append(labels, "Shift")
	}
	labels = append(labels, spec.label)
	rime := []string{strings.Join(append(append([]string{}, mods...), spec.base), "+")}
	if shift && spec.shifted != "" {
		rime = append(rime, strings.Join(append(append([]string{}, mods...), spec.shifted), "+"))
	}
	return client.Hotkey{Label: strings.Join(labels, " + "), Rime: rime}, ""
}

func isFunctionKey(code string) bool {
	if len(code) < 2 || len(code) > 3 || code[0] != 'F' {
		return false
	}
	n := 0
	for _, ch := range code[1:] {
		if ch < '0' || ch > '9' {
			return false
		}
		n = n*10 + int(ch-'0')
	}
	return n >= 1 && n <= 24
}
