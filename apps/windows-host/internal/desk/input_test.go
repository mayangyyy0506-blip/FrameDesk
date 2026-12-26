package desk

import (
	"reflect"
	"strings"
	"testing"
	"time"
	"unsafe"
)

func TestChordRelease(t *testing.T) {
	if unsafe.Sizeof(nativeEvent{}) != 40 {
		t.Fatal("Win64 INPUT size changed")
	}
	var got []nativeEvent
	send := func(es []nativeEvent) int { got = append(got, es...); return len(es) }
	var i Input
	local := func(c control) bool { return c.key && c.code == 0x1d }
	for _, msg := range []string{
		`{"type":"key","scan":17,"down":false}`,
		`{"type":"key","scan":29,"down":true}`,
		`{"type":"key","scan":56,"down":true}`,
		`{"type":"button","button":2,"down":true}`,
		`{"type":"button","button":2,"down":true}`,
		`{"type":"release"}`, `{"type":"release"}`,
	} {
		if err := i.apply([]byte(msg), send, local); err != nil {
			t.Fatal(err)
		}
	}
	// Second button-down while already held self-heals by emitting up then down.
	want := []nativeEvent{keyboard(56, 8), mouse(32, 0, 0, 0), mouse(64, 0, 0, 0), mouse(32, 0, 0, 0), mouse(64, 0, 0, 0), keyboard(56, 10)}
	if !reflect.DeepEqual(got, want) || len(i.held) != 0 {
		t.Fatal(got)
	}
}

func TestReleaseRetries(t *testing.T) {
	var i Input
	send := func(es []nativeEvent) int { return len(es) }
	if err := i.apply([]byte(`{"type":"key","scan":83,"extended":true,"down":true}`), send, func(control) bool { return false }); err != nil {
		t.Fatal(err)
	}
	if i.release(func([]nativeEvent) int { return 0 }) != errBlocked || len(i.held) != 1 {
		t.Fatal("failed key-up lost")
	}
	if err := i.release(func(es []nativeEvent) int {
		if es[0] != keyboard(83, 11) {
			t.Fatal(es)
		}
		return 1
	}); err != nil || len(i.held) != 0 {
		t.Fatal(err)
	}
}

func TestCoordinatesAndText(t *testing.T) {
	var got []nativeEvent
	var batches []int
	var cursorCalls int
	var i Input
	for _, msg := range []string{
		`{"type":"move","x":0.5,"y":1}`,
		`{"type":"button","button":0,"down":true,"x":0.25,"y":0.5}`,
		`{"type":"button","button":0,"down":false,"x":0.25,"y":0.5}`,
		`{"type":"wheel","dx":-120,"dy":240}`,
		`{"type":"text","text":"帧🎬"}`,
	} {
		if err := i.applyWithCursor([]byte(msg), func(es []nativeEvent) int {
			batches = append(batches, len(es))
			got = append(got, es...)
			return len(es)
		}, func(control) bool { return true }, func(x, y float64) { cursorCalls++ }); err != nil {
			t.Fatal(err)
		}
	}
	want := []nativeEvent{
		mouse(0x8001, 32768, 65535, 0),
		mouse(0x8001, 16384, 32768, 0), mouse(2, 0, 0, 0),
		mouse(0x8001, 16384, 32768, 0), mouse(4, 0, 0, 0),
		mouse(0x800, 0, 0, 240), mouse(0x1000, 0, 0, -120),
	}
	for _, c := range []uint16{'帧', 0xd83c, 0xdfac} {
		want = append(want, keyboard(c, 4), keyboard(c, 6))
	}
	// Verify move and button down/up are dispatched in separate SendInput calls (game compatibility).
	wantBatches := []int{1, 1, 1, 1, 1, 2, 6}
	if !reflect.DeepEqual(got, want) || !reflect.DeepEqual(batches, wantBatches) || cursorCalls != 3 {
		t.Fatal(got, batches, cursorCalls)
	}
}

func TestBadPackets(t *testing.T) {
	var i Input
	for _, msg := range []string{
		`{}`, `null`, `{"type":"move","y":0}`, `{"type":"move","x":0.1,"y":1.01}`,
		`{"type":"button","button":5,"down":true}`, `{"type":"key","scan":1}`,
		`{"type":"key","scan":94,"extended":true,"down":true}`,
		`{"type":"relative","dx":40000,"dy":0}`, `{"type":"text","text":"\u0000"}`,
		`{"type":"text","text":"` + strings.Repeat("字", 513) + `"}`, string([]byte{0xff}),
	} {
		if err := i.apply([]byte(msg), nil, nil); err != errInput {
			t.Fatal("accepted invalid packet")
		}
	}
}

func TestConsent(t *testing.T) {
	for _, g := range []grant{
		{false, false, false, true},
		{true, true, true, false},
		{true, false, true, true},
		{true, true, false, true},
	} {
		queue := make(chan any, 1)
		go func() { r := (<-queue).(*request); r.resolve(g) }()
		keys, audio, trust, allow := approve("192.168.1.5", "Mac", "AAAA BBBB", "1234", true, time.Second, queue, nil)
		if keys != (g.ok && g.input) || audio != (g.ok && g.audio) || trust != (g.ok && g.trust) || allow != g.ok {
			t.Fatal("incorrect grant")
		}
	}
	// If peer did not request mutual trust, trust must stay false even if granted.
	queue := make(chan any, 1)
	go func() { r := (<-queue).(*request); r.resolve(grant{true, true, true, true}) }()
	if _, _, trust, ok := approve("192.168.1.5", "Mac", "AAAA", "1234", false, time.Second, queue, nil); !ok || trust {
		t.Fatal("granted trust without peer request")
	}
	queue = make(chan any, 1)
	if k, a, tr, ok := approve("192.168.1.5", "Mac", "AAAA", "1234", true, 5*time.Millisecond, queue, nil); k || a || tr || ok {
		t.Fatal("approval after timeout")
	}
	late := (<-queue).(*request)
	late.resolve(grant{true, true, true, true})
	if (<-late.result).ok {
		t.Fatal("late grant")
	}
	closed := make(chan struct{})
	close(closed)
	if k, a, tr, ok := approve("192.168.1.5", "Mac", "AAAA", "1234", true, time.Second, nil, closed); k || a || tr || ok {
		t.Fatal("approved after closing")
	}
}
