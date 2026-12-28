package link

import (
	"bytes"
	"strings"
	"testing"
)

func TestMQTTCodecRoundTrip(t *testing.T) {
	// Test Connect, Subscribe, and multi-byte Publish (>128 bytes, like an SDP offer)
	conn := mqttEncodeConnect("lxw_test1234", 30)
	typ, payload, rest, ok := mqttPopPacket(conn)
	if !ok || typ != 1 || len(rest) != 0 || !bytes.Contains(payload, []byte("lxw_test1234")) {
		t.Fatalf("unexpected connect decode: ok=%v typ=%d rest=%d", ok, typ, len(rest))
	}

	sub := mqttEncodeSubscribe(7, "luxian/v1/abc123/req")
	typ, _, rest, ok = mqttPopPacket(sub)
	if !ok || typ != 8 || len(rest) != 0 {
		t.Fatalf("unexpected subscribe decode: ok=%v typ=%d rest=%d", ok, typ, len(rest))
	}

	bigBody := []byte(`{"id":"req1","path":"/pair","body":"` + strings.Repeat("A", 4200) + `"}`)
	pub := mqttEncodePublish("luxian/v1/abc123/res/req1", bigBody)
	typ, payload, rest, ok = mqttPopPacket(pub)
	if !ok || typ != 3 || len(rest) != 0 {
		t.Fatalf("unexpected publish decode: ok=%v typ=%d rest=%d", ok, typ, len(rest))
	}
	topic, body, ok := mqttDecodePublish(payload)
	if !ok || topic != "luxian/v1/abc123/res/req1" || !bytes.Equal(body, bigBody) {
		t.Fatalf("publish body mismatch: ok=%v topic=%q len=%d", ok, topic, len(body))
	}
}

func TestAppendRelayFragmentAlwaysIncludesRoom(t *testing.T) {
	u := appendRelayFragment("https://192.168.1.5:47988/mobile#code=abc", "", "deadbeef12345678")
	if !strings.Contains(u, "&room=deadbeef12345678") || strings.Contains(u, "&relay=") {
		t.Fatalf("unexpected url without custom relay: %s", u)
	}
	u2 := appendRelayFragment("https://192.168.1.5:47988/mobile#code=abc", "https://r.example.dev", "deadbeef12345678")
	if !strings.Contains(u2, "&room=deadbeef12345678") || !strings.Contains(u2, "&relay=https%3A%2F%2Fr.example.dev") {
		t.Fatalf("unexpected url with custom relay: %s", u2)
	}
}

func TestMQTTDedupExecutesOnce(t *testing.T) {
	c := newMQTTDedupCache()
	calls := 0
	s1, b1 := c.executeOnce("req-1", func() (int, []byte) {
		calls++
		return 200, []byte(`{"ok":true}`)
	})
	s2, b2 := c.executeOnce("req-1", func() (int, []byte) {
		calls++
		return 500, []byte(`{"error":"duplicate"}`)
	})
	if calls != 1 || s1 != 200 || s2 != 200 || !bytes.Equal(b1, b2) {
		t.Fatalf("dedup failed: calls=%d s1=%d s2=%d", calls, s1, s2)
	}
}

func TestParseTurnAPIResponse(t *testing.T) {
	metered := []byte(`[
		{"urls":"stun:stun.relay.metered.ca:80"},
		{"urls":"turns:global.relay.metered.ca:443?transport=tcp","username":"u1","credential":"p1"}
	]`)
	out := parseTurnAPIResponse(metered)
	if len(out) != 2 || out[1].Username != "u1" || out[1].Credential != "p1" || out[1].URLs[0] != "turns:global.relay.metered.ca:443?transport=tcp" {
		t.Fatalf("unexpected metered parse: %+v", out)
	}
	wrapped := []byte(`{"iceServers":[{"urls":["turns:a.turnix.io:443"],"username":"t","credential":"c"}]}`)
	out2 := parseTurnAPIResponse(wrapped)
	if len(out2) != 1 || out2[0].URLs[0] != "turns:a.turnix.io:443" {
		t.Fatalf("unexpected wrapped parse: %+v", out2)
	}
}
