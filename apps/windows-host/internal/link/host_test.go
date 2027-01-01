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
	"time"

	"framedesk/internal/trust"
)

func TestPairingBoundary(t *testing.T) {
	fp := "a=fingerprint:sha-256 " + strings.Repeat("ab:", 31) + "cd"
	if code, full, err := compareCode(fp + "\r\n" + fp); err != nil || code != "ABAB ABAB ABAB ABAB" || len(full) != 64 {
		t.Fatal(code, full, err)
	}
	for _, f := range []string{"", fp[:len(fp)-1], fp + "\n" + strings.Replace(fp, "ab", "af", 1), strings.Replace(fp, "sha-256", "sha-1", 1)} {
		if _, _, err := compareCode(f); err == nil {
			t.Fatal("accepted malformed fingerprint")
		}
	}

	hostStore, err := trust.Open(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	clientStore, err := trust.Open(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	_, certHash := hostStore.TLSCertificate()
	ln, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer ln.Close()
	ctx, cancel := context.WithCancelCause(context.Background())
	defer cancel(nil)

	calls := 0
	h := Host{
		addr:     netip.MustParseAddr("192.168.1.10"),
		prefix:   netip.MustParsePrefix("192.168.1.0/24"),
		store:    hostStore,
		certHash: certHash,
		ctx:      ctx,
		cancel:   cancel,
		listener: ln,
		nonces:   make(map[string]time.Time),
	}
	h.ui.Approve = func(req ApprovalRequest) ApprovalResult { calls++; return ApprovalResult{} }

	getChallenge := func(ip string) challengeResponse {
		r := httptest.NewRequest("POST", "/challenge", strings.NewReader("{}"))
		r.RemoteAddr = ip + ":2305"
		r.TLS = &tls.ConnectionState{}
		r.Header.Set("Content-Type", "application/json")
		w := httptest.NewRecorder()
		h.ServeHTTP(w, r)
		if w.Code != 200 {
			t.Fatal("challenge failed", w.Code)
		}
		var ch challengeResponse
		if err := json.Unmarshal(w.Body.Bytes(), &ch); err != nil {
			t.Fatal(err)
		}
		if !trust.VerifyHostChallenge(ch.DevicePub, ch.Nonce, certHash, ch.Sig) {
			t.Fatal("invalid host challenge sig")
		}
		return ch
	}

	_, fullFP, _ := compareCode(fp)
	makeOffer := func(mode, nonce string) string {
		sig := clientStore.SignClientPair(nonce, certHash, fullFP)
		b, _ := json.Marshal(offer{
			Version:    2,
			Mode:       mode,
			Nonce:      nonce,
			SDP:        fp,
			Quality:    Quality{1920, 1080, 60, 20000},
			DeviceName: "Test Mac",
			DevicePub:  clientStore.PublicKeyHex(),
			Signature:  sig,
			Trust:      true,
		})
		return string(b)
	}

	// Bad subnet, bad origin, no TLS, trailing JSON all rejected.
	ch := getChallenge("192.168.1.14")
	validBody := makeOffer("invite", ch.Nonce)
	for _, tc := range []struct {
		ip, origin, body string
		secure           bool
		status           int
	}{
		{"192.168.2.14", "", validBody, true, 403},
		{"192.168.1.14", "https://example.org", validBody, true, 403},
		{"192.168.1.14", "", validBody, false, 403},
		{"192.168.1.14", "", validBody + "{}", true, 400},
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

	// Untrusted client without open invite must be rejected (403 invite_closed) and Approve NOT called.
	r := httptest.NewRequest("POST", "/pair", strings.NewReader(validBody))
	r.RemoteAddr = "192.168.1.14:2305"
	r.TLS = &tls.ConnectionState{}
	r.Header.Set("Content-Type", "application/json")
	w := httptest.NewRecorder()
	h.ServeHTTP(w, r)
	if w.Code != 403 || !strings.Contains(w.Body.String(), "invite_closed") || calls != 0 {
		t.Fatal("accepted invite while closed", w.Code, w.Body.String(), calls)
	}

	// Replaying the same nonce must fail even after opening invite.
	h.OpenInvite()
	r = httptest.NewRequest("POST", "/pair", strings.NewReader(validBody))
	r.RemoteAddr = "192.168.1.14:2305"
	r.TLS = &tls.ConnectionState{}
	r.Header.Set("Content-Type", "application/json")
	w = httptest.NewRecorder()
	h.ServeHTTP(w, r)
	if w.Code != 403 || !strings.Contains(w.Body.String(), "invalid_nonce") || calls != 0 {
		t.Fatal("accepted replayed nonce", w.Code, w.Body.String(), calls)
	}

	// Fresh nonce with open invite reaches Approve (which denies here -> 403 denied).
	ch2 := getChallenge("192.168.1.14")
	r = httptest.NewRequest("POST", "/pair", strings.NewReader(makeOffer("invite", ch2.Nonce)))
	r.RemoteAddr = "192.168.1.14:2305"
	r.TLS = &tls.ConnectionState{}
	r.Header.Set("Content-Type", "application/json")
	w = httptest.NewRecorder()
	h.ServeHTTP(w, r)
	if w.Code != 403 || !strings.Contains(w.Body.String(), "denied") || calls != 1 {
		t.Fatal("expected single denial", w.Code, w.Body.String(), calls)
	}

	// Trusted mode request from untrusted client -> 403 untrusted.
	ch3 := getChallenge("192.168.1.14")
	r = httptest.NewRequest("POST", "/pair", strings.NewReader(makeOffer("trusted", ch3.Nonce)))
	r.RemoteAddr = "192.168.1.14:2305"
	r.TLS = &tls.ConnectionState{}
	r.Header.Set("Content-Type", "application/json")
	w = httptest.NewRecorder()
	h.ServeHTTP(w, r)
	if w.Code != 403 || !strings.Contains(w.Body.String(), "untrusted") || calls != 1 {
		t.Fatal("expected untrusted error", w.Code, w.Body.String(), calls)
	}
}

func TestActivation(t *testing.T) {
	for _, tc := range []struct {
		grant      bool
		commands   []string
		sent       int32
		drawCursor bool
	}{
		{false, []string{`{"type":"activate"}`, `{"type":"key","scan":17,"down":true}`}, 0, true},
		{true, []string{`{"type":"key","scan":17,"down":true}`}, 0, true},
		{true, []string{`{"type":"activate"}`, `{"type":"key","scan":17,"down":true}`, `{"type":"pause"}`, `{"type":"key","scan":17,"down":true}`}, 1, true},
		{true, []string{`{"type":"activate"}`, `{"type":"cursor","show":true}`, `{"type":"cursor","show":false}`, `{"type":"bye"}`}, 0, false},
		{true, []string{`{"type":"activate"}`, `{"type":"cursor","show":true}`, `{"type":"bye"}`}, 0, true},
		// Quality change MUST NOT cancel active mouse/keyboard control or re-show remote cursor.
		{true, []string{`{"type":"activate"}`, `{"type":"quality","quality":{"Width":1920,"Height":1080,"FPS":60,"Kbps":20000}}`, `{"type":"key","scan":17,"down":true}`, `{"type":"bye"}`}, 1, false},
	} {
		p := &loopProbe{}
		ctx, cancel := context.WithCancelCause(context.Background())
		s := session{Host: &Host{input: p}, ctx: ctx, cancel: cancel, allowInput: tc.grant, packets: make(chan []byte, 8), resize: make(chan Quality, 1)}
		s.drawCursor.Store(true)
		for _, cmd := range tc.commands {
			s.packets <- []byte(cmd)
		}
		e := s.control(nil)
		if e == nil || p.received.Load() != tc.sent || s.drawCursor.Load() != tc.drawCursor {
			t.Fatal(tc, e, p.received.Load(), s.drawCursor.Load())
		}
		if tc.commands[len(tc.commands)-1] != `{"type":"bye"}` && !strings.Contains(e.Error(), "未授权") {
			t.Fatal(tc, e)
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

func TestClipboardSync(t *testing.T) {
	var written string
	p := &loopProbe{}
	ctx, cancel := context.WithCancelCause(context.Background())
	h := &Host{input: p}
	h.SetDeskSync(DeskSync{WriteClipboard: func(s string) { written = s }})
	s := session{Host: h, ctx: ctx, cancel: cancel, allowInput: true, packets: make(chan []byte, 4), resize: make(chan Quality, 1)}
	s.packets <- []byte(`{"type":"clipboard","text":"hello 璐线"}`)
	s.packets <- []byte(`{"type":"keyframe"}`)
	s.packets <- []byte(`{"type":"bye"}`)
	_ = s.control(nil)
	if written != "hello 璐线" {
		t.Fatalf("expected clipboard write, got %q", written)
	}
	if !s.keyframe.Load() {
		t.Fatal("keyframe command did not arm keyframe flag")
	}
	if !isTransientCaptureErr("桌面采集中断 · DXGI desktop duplication") || isTransientCaptureErr("invalid codec") {
		t.Fatal("transient capture error classification failed")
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

func TestLateByeCannotCloseReplacement(t *testing.T) {
	ctx, cancel := context.WithCancelCause(context.Background())
	defer cancel(nil)
	h := &Host{activePeerPub: "phone", activeSessID: "new", sessionStop: cancel}
	for _, packet := range []string{
		`{"DevicePub":"phone","SessionID":"old"}`,
		`{"DevicePub":"phone"}`,
		`{"DevicePub":"other","SessionID":"new"}`,
	} {
		h.handleBye([]byte(packet))
		if ctx.Err() != nil {
			t.Fatalf("unrelated bye stopped active session: %s", packet)
		}
	}
	h.handleBye([]byte(`{"DevicePub":"phone","SessionID":"new"}`))
	if ctx.Err() == nil {
		t.Fatal("matching bye did not stop active session")
	}
}

func TestNoPrivacyOnAbortedStartup(t *testing.T) {
	ctx, cancel := context.WithCancelCause(context.Background())
	s := session{ctx:ctx, cancel:cancel, firstVideo:make(chan struct{})}
	if err:=s.waitForVideo(5*time.Millisecond); err==nil {t.Fatal("no timeout")}
	cancel(context.Canceled)
	close(s.firstVideo)
	if err:=s.waitForVideo(time.Second);err!=context.Canceled{t.Fatal("canceled session came back to life")}
}

type recordProbe struct {
	loopProbe
	events []string
}

func (r *recordProbe) Apply(b []byte) error {
	r.events = append(r.events, string(b))
	r.received.Add(1)
	return nil
}

func TestWheelAndMoveBurstCoalescing(t *testing.T) {
	p := &recordProbe{}
	ctx, cancel := context.WithCancelCause(context.Background())
	s := session{
		Host:       &Host{input: p},
		ctx:        ctx,
		cancel:     cancel,
		allowInput: true,
		packets:    make(chan []byte, 32),
		resize:     make(chan Quality, 1),
	}
	for _, cmd := range []string{
		`{"type":"activate"}`,
		`{"type":"move","x":0.1,"y":0.2}`,
		`{"type":"move","x":0.3,"y":0.4}`,
		`{"type":"move","x":0.5,"y":0.6}`,
		`{"type":"wheel","dx":4,"dy":-18}`,
		`{"type":"wheel","dx":6,"dy":-22}`,
		`{"type":"wheel","dx":-2,"dy":-15}`,
		`{"type":"button","button":0,"down":true,"x":0.5,"y":0.6}`,
		`{"type":"button","button":0,"down":false,"x":0.5,"y":0.6}`,
		`{"type":"wheel","dx":0,"dy":30}`,
		`{"type":"bye"}`,
	} {
		s.packets <- []byte(cmd)
	}
	_ = s.control(nil)
	// Expect: 1 final move (0.5, 0.6), 1 coalesced wheel (dx=8, dy=-55), button down, button up, 1 wheel (dy=30)
	if len(p.events) != 5 {
		t.Fatalf("expected 5 coalesced events, got %d: %v", len(p.events), p.events)
	}
	if !strings.Contains(p.events[0], `"x":0.5`) || !strings.Contains(p.events[0], `"y":0.6`) {
		t.Fatalf("expected latest move first, got %s", p.events[0])
	}
	var w struct {
		Type   string
		DX, DY int
	}
	if json.Unmarshal([]byte(p.events[1]), &w) != nil || w.Type != "wheel" || w.DX != 8 || w.DY != -55 {
		t.Fatalf("expected coalesced wheel (8, -55), got %s", p.events[1])
	}
	if !strings.Contains(p.events[2], `"down":true`) || !strings.Contains(p.events[3], `"down":false`) {
		t.Fatalf("button ordering broken: %v", p.events)
	}
	if json.Unmarshal([]byte(p.events[4]), &w) != nil || w.DY != 30 {
		t.Fatalf("trailing wheel lost: %s", p.events[4])
	}
}
