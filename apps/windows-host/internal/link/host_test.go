package link

import (
	"context"
	"crypto/tls"
	"encoding/json"
	"net"
	"net/http/httptest"
	"net/netip"
	"strings"
	"testing"
)

func TestPairingBoundary(t *testing.T) {
	fp := "a=fingerprint:sha-256 " + strings.Repeat("ab:", 31) + "cd"
	if code, err := compareCode(fp + "\r\n" + fp); err != nil || code != "ABAB ABAB ABAB ABAB" {
		t.Fatal(code, err)
	}
	for _, f := range []string{"", fp[:len(fp)-1], fp + "\n" + strings.Replace(fp, "ab", "af", 1), strings.Replace(fp, "sha-256", "sha-1", 1)} {
		if _, err := compareCode(f); err == nil {
			t.Fatal("accepted malformed fingerprint")
		}
	}
	ln, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer ln.Close()
	ctx, cancel := context.WithCancelCause(context.Background())
	defer cancel(nil)
	calls := 0
	h := Host{addr: netip.MustParseAddr("192.168.1.10"), prefix: netip.MustParsePrefix("192.168.1.0/24"), ctx: ctx, cancel: cancel, listener: ln}
	h.ui.Approve = func(peer, digits string) (bool, bool, bool) { calls++; return false, false, false }
	body, _ := json.Marshal(offer{Version: 1, SDP: fp, Quality: Quality{1920, 1080, 60, 20000}})
	for _, tc := range []struct {
		ip, origin, body string
		secure           bool
		status           int
	}{
		{"192.168.2.14", "", string(body), true, 403},
		{"192.168.1.14", "https://example.org", string(body), true, 403},
		{"192.168.1.14", "", string(body), false, 403},
		{"192.168.1.14", "", string(body) + "{}", true, 400},
		{"192.168.1.14", "", string(body), true, 403},
		{"192.168.1.14", "", string(body), true, 409},
	} {
		r := httptest.NewRequest("POST", "/pair", strings.NewReader(tc.body))
		r.RemoteAddr = tc.ip + ":2305"
		if tc.secure {
			r.TLS = &tls.ConnectionState{}
		}
		r.Header.Set("Content-Type", "application/json")
		r.Header.Set("Origin", tc.origin)
		w := httptest.NewRecorder()
		h.ServeHTTP(w, r)
		if w.Code != tc.status {
			t.Fatal(tc, w.Code)
		}
	}
	if calls != 1 || ctx.Err() == nil {
		t.Fatal("invite reuse or no rejection")
	}
}

func TestActivation(t *testing.T) {
	for _, tc := range []struct {
		grant    bool
		commands []string
		sent     int32
	}{
		{false, []string{"activate", "key"}, 0}, {true, []string{"key"}, 0},
		{true, []string{"activate", "key", "pause", "key"}, 1},
	} {
		p := &loopProbe{}
		s := session{Host: &Host{ctx: context.Background(), input: p}, allowInput: tc.grant, packets: make(chan []byte, 6)}
		for _, cmd := range tc.commands {
			s.packets <- []byte(`{"type":"` + cmd + `","scan":17,"down":true}`)
		}
		if e := s.control(nil); e == nil || !strings.Contains(e.Error(), "未授权") || p.received.Load() != tc.sent {
			t.Fatal(e, p.received.Load())
		}
	}
}

func TestQuality(t *testing.T) {
	if !(Quality{3840, 2160, 120, 65000}).valid() {
		t.Fatal("unexpected preset limit")
	}
	for _, q := range []Quality{{0, 200, 25, 8000}, {16384, 16384, 60, 8000}, {1280, 720, 0, 8000}, {1280, 720, 144, -1}} {
		if q.valid() {
			t.Fatal("invalid quality", q)
		}
	}
}

func TestLocalVideoCheck(t *testing.T) {
	p := &loopProbe{frame: []byte{1}}
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	if text := LocalVideoCheck(ctx, p); text != "已取消本机自检" {
		t.Fatal(text)
	}
	if text := LocalVideoCheck(context.Background(), p); !strings.HasPrefix(text, "自检通过") || p.frames.Load() < 2 {
		t.Fatal(text)
	}
	if p.sound.Load() != 0 || p.received.Load() != 0 {
		t.Fatal("unexpected audio or input")
	}
}
