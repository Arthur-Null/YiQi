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

var linuxKeys = map[string]keySpec{
	"0": {"0", "parenright", "0"}, "parenright": {"0", "parenright", "0"},
	"1": {"1", "exclam", "1"}, "exclam": {"1", "exclam", "1"},
	"2": {"2", "at", "2"}, "at": {"2", "at", "2"},
	"3": {"3", "numbersign", "3"}, "numbersign": {"3", "numbersign", "3"},
	"4": {"4", "dollar", "4"}, "dollar": {"4", "dollar", "4"},
	"5": {"5", "percent", "5"}, "percent": {"5", "percent", "5"},
	"6": {"6", "asciicircum", "6"}, "asciicircum": {"6", "asciicircum", "6"},
	"7": {"7", "ampersand", "7"}, "ampersand": {"7", "ampersand", "7"},
	"8": {"8", "asterisk", "8"}, "asterisk": {"8", "asterisk", "8"},
	"9": {"9", "parenleft", "9"}, "parenleft": {"9", "parenleft", "9"},
	"minus": {"minus", "underscore", "-"}, "underscore": {"minus", "underscore", "-"},
	"equal": {"equal", "plus", "="}, "plus": {"equal", "plus", "="},
	"bracketleft": {"bracketleft", "braceleft", "["}, "braceleft": {"bracketleft", "braceleft", "["},
	"bracketright": {"bracketright", "braceright", "]"}, "braceright": {"bracketright", "braceright", "]"},
	"backslash": {"backslash", "bar", "\\"}, "bar": {"backslash", "bar", "\\"},
	"semicolon": {"semicolon", "colon", ";"}, "colon": {"semicolon", "colon", ";"},
	"apostrophe": {"apostrophe", "quotedbl", "'"}, "quotedbl": {"apostrophe", "quotedbl", "'"},
	"comma": {"comma", "less", ","}, "less": {"comma", "less", ","},
	"period": {"period", "greater", "."}, "greater": {"period", "greater", "."},
	"slash": {"slash", "question", "/"}, "question": {"slash", "question", "/"},
	"grave": {"grave", "asciitilde", "`"}, "asciitilde": {"grave", "asciitilde", "`"},
	"space": {"space", "", "Space"},
	"Tab":   {"Tab", "", "Tab"}, "ISO_Left_Tab": {"Tab", "", "Tab"},
}

// domCodeKeys 把设置页上报的物理键位 KeyboardEvent.code 映射到上面的 X11 keysym 键表，不受 Shift 与键盘布局影响。
var domCodeKeys = map[string]string{
	"Backquote": "grave", "Minus": "minus", "Equal": "equal",
	"BracketLeft": "bracketleft", "BracketRight": "bracketright", "Backslash": "backslash",
	"Semicolon": "semicolon", "Quote": "apostrophe", "Comma": "comma", "Period": "period", "Slash": "slash",
	"Space": "space", "Tab": "Tab",
}

const hotkeyRule = "快捷键需包含 Ctrl 或 Alt（F1–F12 可单独使用）。"

// HotkeyFromKeysym C2: 将 X11/GDK keysym 与修饰键转为 Rime 快捷键写法；必须含 Ctrl 或 Alt（F1–F12 除外）。
func HotkeyFromKeysym(sym string, ctrl, alt, shift bool) (client.Hotkey, bool) {
	spec, isF, ok := specForKeysym(sym)
	if !ok || (!ctrl && !alt && !isF) {
		return client.Hotkey{}, false
	}
	return buildHotkey(spec, ctrl, alt, shift, false), true
}

// HotkeyFromCode C2: 将设置页录制到的 KeyboardEvent.code（KeyA、Digit1、F5、Numpad3、Backquote…）与修饰键转为 Rime 快捷键。
// 失败时返回给用户看的原因。
func HotkeyFromCode(code string, ctrl, alt, shift, meta bool) (client.Hotkey, string) {
	var spec keySpec
	isF := false
	switch {
	case len(code) == 4 && strings.HasPrefix(code, "Key") && code[3] >= 'A' && code[3] <= 'Z':
		low := strings.ToLower(code[3:])
		spec = keySpec{base: low, label: code[3:]}
	case len(code) == 6 && strings.HasPrefix(code, "Digit") && code[5] >= '0' && code[5] <= '9':
		spec = linuxKeys[code[5:]]
	case len(code) == 7 && strings.HasPrefix(code, "Numpad") && code[6] >= '0' && code[6] <= '9':
		spec = keySpec{base: "KP_" + code[6:], label: "Num " + code[6:]}
	default:
		if sym, ok := domCodeKeys[code]; ok {
			spec = linuxKeys[sym]
		} else if s, f, ok := specForKeysym(code); ok && f {
			spec, isF = s, true
		}
	}
	if spec.base == "" {
		return client.Hotkey{}, "暂不支持这个按键，请换一个组合。"
	}
	if !ctrl && !alt && !meta && !isF {
		return client.Hotkey{}, hotkeyRule
	}
	return buildHotkey(spec, ctrl, alt, shift, meta), ""
}

func specForKeysym(sym string) (keySpec, bool, bool) {
	if len(sym) == 1 && ((sym[0] >= 'a' && sym[0] <= 'z') || (sym[0] >= 'A' && sym[0] <= 'Z')) {
		low := strings.ToLower(sym)
		return keySpec{base: low, label: strings.ToUpper(low)}, false, true
	}
	if len(sym) >= 2 && len(sym) <= 3 && sym[0] == 'F' {
		n := 0
		for _, ch := range sym[1:] {
			if ch < '0' || ch > '9' {
				n = -1
				break
			}
			n = n*10 + int(ch-'0')
		}
		if n >= 1 && n <= 24 {
			return keySpec{base: sym, label: sym}, true, true
		}
	}
	spec, ok := linuxKeys[sym]
	return spec, false, ok
}

func buildHotkey(spec keySpec, ctrl, alt, shift, meta bool) client.Hotkey {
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
	if meta {
		mods = append(mods, "Super")
		labels = append(labels, "Super")
	}
	labels = append(labels, spec.label)
	rime := []string{strings.Join(append(append([]string{}, mods...), spec.base), "+")}
	if shift && spec.shifted != "" {
		rime = append(rime, strings.Join(append(append([]string{}, mods...), spec.shifted), "+"))
	}
	return client.Hotkey{Label: strings.Join(labels, " + "), Rime: rime}
}
