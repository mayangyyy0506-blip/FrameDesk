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
