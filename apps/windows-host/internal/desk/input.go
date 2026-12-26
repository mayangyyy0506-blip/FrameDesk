// Package desk implements explicit host consent and an ordered, per-session input stream.
package desk

import (
	"encoding/json"
	"errors"
	"math"
	"strings"
	"unicode/utf16"
	"unicode/utf8"
)

// Pointers distinguish a missing parameter from a valid zero value.
type message struct {
	Type     string   `json:"type"`
	X        *float64 `json:"x"`
	Y        *float64 `json:"y"`
	DX       *int     `json:"dx"`
	DY       *int     `json:"dy"`
	Button   *int     `json:"button"`
	Down     *bool    `json:"down"`
	Scan     int      `json:"scan"`
	Extended bool     `json:"extended"`
	Text     string   `json:"text"`
}

type control struct {
	key  bool
	code uint16 // scan plus 0x100 when extended, or zero-based mouse button
}

// Input is per authorized connection, and must be driven by a single goroutine.
// Retain only the keys/buttons injected by this session. Never log payloads.
type Input struct {
	held []control
}

// INPUT layout on little-endian Windows amd64. Its 32-byte union starts at byte 8.
// The first DWORD in KEYBDINPUT stores WORD wVk and WORD wScan.
type nativeEvent struct {
	kind, align                       uint32
	a, b, data, flags, timestamp, pad uint32
	extra                             uint64
}

func mouse(flags uint32, x, y, data int) nativeEvent {
	return nativeEvent{a: uint32(x), b: uint32(y), data: uint32(data), flags: flags}
}

func keyboard(scan uint16, flags uint32) nativeEvent {
	return nativeEvent{kind: 1, a: uint32(scan) << 16, b: flags}
}

func (c control) event(down bool) nativeEvent {
	if c.key {
		flags := uint32(8) // KEYEVENTF_SCANCODE
		if c.code&0x100 != 0 {
			flags |= 1
		}
		if !down {
			flags |= 2
		}
		return keyboard(c.code&0xff, flags)
	}
	flag := [...]uint32{2, 8, 32, 128, 128}[c.code]
	if !down {
		flag <<= 1
	}
	return mouse(flag, 0, 0, [...]int{0, 0, 0, 1, 2}[c.code])
}

var errInput = errors.New("无效的键鼠指令")
var ErrBlocked = errors.New("当前窗口权限受限，Windows 暂未接受输入（请确认以管理员身份运行璐线）")
var errBlocked = ErrBlocked

type emitter func([]nativeEvent) int
type cursorSetter func(x, y float64)

func (i *Input) transition(c control, down bool, moveTo *nativeEvent, send emitter, localDown func(control) bool) error {
	n := -1
	for j, v := range i.held {
		if c == v {
			n = j
			break
		}
	}
	// Drop orphan key-ups. Repeated key-downs are intentional auto-repeat.
	// Only skip locally held keyboard keys; never drop remote mouse clicks.
	// If a mouse button down arrives while already held (stale state from a lost up),
	// self-heal by releasing first and pressing cleanly.
	if !down && n < 0 {
		return nil
	}
	if c.key && down && n < 0 && localDown != nil && localDown(c) {
		return nil
	}
	if !c.key && down && n >= 0 {
		if send([]nativeEvent{c.event(false)}) != 1 {
			return errBlocked
		}
	}
	// Send cursor positioning separately from mouse button events so games using
	// DirectInput / RawInput / Unity / Unreal / CEF register hover + click cleanly.
	if moveTo != nil {
		if send([]nativeEvent{*moveTo}) != 1 {
			return errBlocked
		}
	}
	if send([]nativeEvent{c.event(down)}) != 1 {
		return errBlocked
	}
	if down && n < 0 {
		i.held = append(i.held, c)
	}
	if !down {
		i.held = append(i.held[:n], i.held[n+1:]...)
	}
	return nil
}

func (i *Input) release(send emitter) error {
	// Release a chord in reverse press order, including all held mouse buttons.
	// Keep failures for a retry during final cleanup.
	for j := len(i.held) - 1; j >= 0; j-- {
		if send([]nativeEvent{i.held[j].event(false)}) == 1 {
			i.held = append(i.held[:j], i.held[j+1:]...)
		}
	}
	if len(i.held) > 0 {
		return errBlocked
	}
	return nil
}

func (i *Input) apply(raw []byte, send emitter, localDown func(control) bool) error {
	return i.applyWithCursor(raw, send, localDown, nil)
}

func (i *Input) applyWithCursor(raw []byte, send emitter, localDown func(control) bool, setPos cursorSetter) error {
	var m message
	if len(raw) == 0 || len(raw) > 8192 || !utf8.Valid(raw) || json.Unmarshal(raw, &m) != nil {
		return errInput
	}
	var events []nativeEvent
	switch m.Type {
	case "key":
		if m.Scan < 1 || m.Scan > 127 || m.Down == nil {
			return errInput
		}
		c := control{key: true, code: uint16(m.Scan)}
		if m.Extended {
			switch m.Scan {
			case 0x5e, 0x5f, 0x63: // Power, sleep and wake aren't desktop editing keys.
				return errInput
			}
			c.code |= 0x100
		}
		return i.transition(c, *m.Down, nil, send, localDown)
	case "button":
		if m.Button == nil || *m.Button < 0 || *m.Button > 4 || m.Down == nil {
			return errInput
		}
		var moveTo *nativeEvent
		if m.X != nil && m.Y != nil {
			if *m.X < 0 || *m.X > 1 || *m.Y < 0 || *m.Y > 1 {
				return errInput
			}
			if setPos != nil {
				setPos(*m.X, *m.Y)
			}
			mv := mouse(0x8001, int(math.Round(*m.X*65535)), int(math.Round(*m.Y*65535)), 0)
			moveTo = &mv
		}
		return i.transition(control{code: uint16(*m.Button)}, *m.Down, moveTo, send, localDown)
	case "move":
		if m.X == nil || m.Y == nil || *m.X < 0 || *m.X > 1 || *m.Y < 0 || *m.Y > 1 {
			return errInput
		}
		if setPos != nil {
			setPos(*m.X, *m.Y)
		}
		// MOUSEEVENTF_ABSOLUTE without VIRTUALDESK addresses the primary monitor.
		events = append(events, mouse(0x8001, int(math.Round(*m.X*65535)), int(math.Round(*m.Y*65535)), 0))
	case "relative", "wheel":
		if m.DX == nil || m.DY == nil || *m.DX < -32767 || *m.DX > 32767 || *m.DY < -32767 || *m.DY > 32767 {
			return errInput
		}
		if m.Type == "relative" {
			events = append(events, mouse(1, *m.DX, *m.DY, 0))
		} else {
			if *m.DY != 0 {
				events = append(events, mouse(0x800, 0, 0, *m.DY))
			}
			if *m.DX != 0 {
				events = append(events, mouse(0x1000, 0, 0, *m.DX))
			}
		}
	case "text":
		units := utf16.Encode([]rune(m.Text))
		if len(units) == 0 || len(units) > 512 || strings.IndexByte(m.Text, 0) >= 0 {
			return errInput
		}
		for _, u := range units {
			events = append(events, keyboard(u, 4), keyboard(u, 6))
		}
	case "release":
		return i.release(send)
	default:
		return errInput
	}
	if len(events) > 0 {
		if sent := send(events); sent != len(events) {
			if m.Type == "text" && sent%2 == 1 {
				send(events[sent : sent+1])
			}
			return errBlocked
		}
	}
	return nil
}
