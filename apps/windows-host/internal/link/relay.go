package link

import (
	"bufio"
	"bytes"
	"context"
	"crypto/rand"
	"crypto/tls"
	"encoding/base64"
	"encoding/binary"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/netip"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"time"
)

type RelayConfig struct {
	Enabled  bool   `json:"enabled"`
	RelayURL string `json:"relayUrl"`
	TurnURL  string `json:"turnUrl"`
	TurnUser string `json:"turnUser"`
	TurnPass string `json:"turnPass"`
}

var defaultMQTTBrokers = []struct {
	host string
	port string
	path string
}{
	{host: "broker.emqx.io", port: "8084", path: "/mqtt"},
	{host: "broker.hivemq.com", port: "8884", path: "/mqtt"},
}

func LoadRelayConfig(dir string) RelayConfig {
	var cfg RelayConfig
	b, err := os.ReadFile(filepath.Join(dir, "relay.json"))
	if err == nil {
		_ = json.Unmarshal(b, &cfg)
	}
	return cfg
}

func SaveRelayConfig(dir string, cfg RelayConfig) error {
	b, err := json.MarshalIndent(cfg, "", "  ")
	if err != nil {
		return err
	}
	return os.WriteFile(filepath.Join(dir, "relay.json"), b, 0600)
}

func (h *Host) RelayRoomID() string {
	return strings.ToLower(strings.ReplaceAll(h.store.DeviceID(), " ", ""))
}

func (h *Host) SetRelay(cfg RelayConfig) {
	h.mu.Lock()
	if h.relayStop != nil {
		h.relayStop()
		h.relayStop = nil
	}
	cfg.RelayURL = strings.TrimRight(strings.TrimSpace(cfg.RelayURL), "/")
	cfg.TurnURL = strings.TrimSpace(cfg.TurnURL)
	cfg.TurnUser = strings.TrimSpace(cfg.TurnUser)
	cfg.TurnPass = strings.TrimSpace(cfg.TurnPass)
	h.relay = cfg
	isLoopback := h.addr.IsLoopback()
	rCtx, rCancel := context.WithCancel(h.ctx)
	h.relayStop = rCancel
	h.mu.Unlock()

	if isLoopback {
		return
	}
	// Built-in zero-config WSS MQTT auto-relay is always active so 5G / remote Wi-Fi works with zero setup!
	go h.runMQTTRelayLoop(rCtx)
	if cfg.Enabled && (strings.HasPrefix(cfg.RelayURL, "https://") || strings.HasPrefix(cfg.RelayURL, "http://")) {
		go h.runRelayLoop(rCtx, cfg)
	}
}

func (h *Host) RelayParams() (relayURL, roomID string) {
	h.mu.Lock()
	defer h.mu.Unlock()
	if h.relay.Enabled && h.relay.RelayURL != "" {
		return h.relay.RelayURL, h.RelayRoomID()
	}
	return "", h.RelayRoomID()
}

func (h *Host) runRelayLoop(ctx context.Context, cfg RelayConfig) {
	room := h.RelayRoomID()
	base := cfg.RelayURL + "/r/" + room
	httpClient := &http.Client{Timeout: 35 * time.Second}

	if html, err := mobileAssets.ReadFile("mobile_assets/index.html"); err == nil {
		if req, err := http.NewRequestWithContext(ctx, "POST", base+"/upload-mobile", bytes.NewReader(html)); err == nil {
			req.Header.Set("Content-Type", "text/html; charset=utf-8")
			if resp, err := httpClient.Do(req); err == nil {
				resp.Body.Close()
			}
		}
	}

	for ctx.Err() == nil {
		req, err := http.NewRequestWithContext(ctx, "POST", base+"/poll", nil)
		if err != nil {
			return
		}
		resp, err := httpClient.Do(req)
		if err != nil {
			select {
			case <-time.After(3 * time.Second):
			case <-ctx.Done():
				return
			}
			continue
		}
		if resp.StatusCode == 204 {
			resp.Body.Close()
			continue
		}
		bodyBytes, _ := io.ReadAll(io.LimitReader(resp.Body, 160<<10))
		resp.Body.Close()
		if resp.StatusCode != 200 {
			select {
			case <-time.After(2 * time.Second):
			case <-ctx.Done():
				return
			}
			continue
		}
		var job struct {
			ID   string `json:"id"`
			Path string `json:"path"`
			Body string `json:"body"`
		}
		if json.Unmarshal(bodyBytes, &job) != nil || job.ID == "" {
			continue
		}
		go func(jID, jPath, jBody string) {
			status, out := h.dispatchProtocol(ctx, jPath, []byte(jBody), netip.Addr{}, true)
			payload, _ := json.Marshal(map[string]any{
				"id":     jID,
				"status": status,
				"body":   string(out),
			})
			rReq, err := http.NewRequestWithContext(ctx, "POST", base+"/reply", bytes.NewReader(payload))
			if err != nil {
				return
			}
			rReq.Header.Set("Content-Type", "application/json")
			if rResp, err := (&http.Client{Timeout: 10 * time.Second}).Do(rReq); err == nil {
				rResp.Body.Close()
			}
		}(job.ID, job.Path, job.Body)
	}
}

func (h *Host) runMQTTRelayLoop(ctx context.Context) {
	room := h.RelayRoomID()
	idx := 0
	backoff := 1500 * time.Millisecond
	for ctx.Err() == nil {
		b := defaultMQTTBrokers[idx%len(defaultMQTTBrokers)]
		err := h.serveMQTTBroker(ctx, b.host, b.port, b.path, room)
		if ctx.Err() != nil {
			return
		}
		if err == nil {
			backoff = 1500 * time.Millisecond
		}
		idx++
		select {
		case <-time.After(backoff):
		case <-ctx.Done():
			return
		}
		if backoff < 10*time.Second {
			backoff = backoff * 3 / 2
		}
	}
}

func (h *Host) serveMQTTBroker(ctx context.Context, host, port, path, room string) error {
	ws, err := dialWSS(ctx, host, port, path, "mqtt")
	if err != nil {
		return err
	}
	defer ws.close()

	stopWatch := make(chan struct{})
	defer close(stopWatch)
	go func() {
		select {
		case <-ctx.Done():
			ws.close()
		case <-stopWatch:
		}
	}()

	var rnd [6]byte
	_, _ = rand.Read(rnd[:])
	clientID := "lxw_" + hex.EncodeToString(rnd[:])
	if err := ws.writeBinary(mqttEncodeConnect(clientID, 30)); err != nil {
		return err
	}

	pingDone := make(chan struct{})
	defer close(pingDone)
	go func() {
		tick := time.NewTicker(20 * time.Second)
		defer tick.Stop()
		for {
			select {
			case <-tick.C:
				if err := ws.writeBinary([]byte{0xC0, 0x00}); err != nil {
					ws.close()
					return
				}
			case <-pingDone:
				return
			case <-ctx.Done():
				return
			}
		}
	}()

	var rxBuf []byte
	reqTopic := "luxian/v1/" + room + "/req"
	for ctx.Err() == nil {
		frame, err := ws.readMessage()
		if err != nil {
			return err
		}
		rxBuf = append(rxBuf, frame...)
		for {
			pktType, payload, rest, ok := mqttPopPacket(rxBuf)
			if !ok {
				break
			}
			rxBuf = rest
			switch pktType {
			case 2: // CONNACK
				if len(payload) < 2 || payload[1] != 0 {
					return errors.New("mqtt connack rejected")
				}
				if err := ws.writeBinary(mqttEncodeSubscribe(1, reqTopic)); err != nil {
					return err
				}
			case 3: // PUBLISH
				_, body, ok := mqttDecodePublish(payload)
				if !ok {
					continue
				}
				var job struct {
					ID   string `json:"id"`
					Path string `json:"path"`
					Body string `json:"body"`
				}
				if json.Unmarshal(body, &job) != nil || job.ID == "" || len(job.ID) > 64 {
					continue
				}
				go func(jID, jPath, jBody string) {
					status, out := h.dispatchProtocol(ctx, jPath, []byte(jBody), netip.Addr{}, true)
					respJSON, err := json.Marshal(map[string]any{
						"id":     jID,
						"status": status,
						"body":   string(out),
					})
					if err != nil {
						return
					}
					resTopic := "luxian/v1/" + room + "/res/" + jID
					_ = ws.writeBinary(mqttEncodePublish(resTopic, respJSON))
				}(job.ID, job.Path, job.Body)
			}
		}
	}
	return ctx.Err()
}

// Minimal pure-Go RFC 6455 TLS WebSocket client (zero external dependencies)
type wssConn struct {
	conn net.Conn
	br   *bufio.Reader
	wmu  sync.Mutex
}

func dialWSS(ctx context.Context, host, port, path, subproto string) (*wssConn, error) {
	dialer := &net.Dialer{Timeout: 12 * time.Second, KeepAlive: 30 * time.Second}
	raw, err := dialer.DialContext(ctx, "tcp", net.JoinHostPort(host, port))
	if err != nil {
		return nil, err
	}
	tlsConn := tls.Client(raw, &tls.Config{ServerName: host, MinVersion: tls.VersionTLS12})
	if err := tlsConn.HandshakeContext(ctx); err != nil {
		raw.Close()
		return nil, err
	}
	var keyBytes [16]byte
	_, _ = rand.Read(keyBytes[:])
	wsKey := base64.StdEncoding.EncodeToString(keyBytes[:])
	req := fmt.Sprintf("GET %s HTTP/1.1\r\nHost: %s:%s\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: %s\r\nSec-WebSocket-Version: 13\r\nSec-WebSocket-Protocol: %s\r\n\r\n",
		path, host, port, wsKey, subproto)
	_ = tlsConn.SetWriteDeadline(time.Now().Add(10 * time.Second))
	if _, err := tlsConn.Write([]byte(req)); err != nil {
		tlsConn.Close()
		return nil, err
	}
	_ = tlsConn.SetReadDeadline(time.Now().Add(10 * time.Second))
	br := bufio.NewReader(tlsConn)
	statusLine, err := br.ReadString('\n')
	if err != nil || !strings.Contains(statusLine, "101") {
		tlsConn.Close()
		return nil, errors.New("websocket upgrade failed")
	}
	for {
		line, err := br.ReadString('\n')
		if err != nil {
			tlsConn.Close()
			return nil, err
		}
		if line == "\r\n" || line == "\n" {
			break
		}
	}
	_ = tlsConn.SetDeadline(time.Time{})
	return &wssConn{conn: tlsConn, br: br}, nil
}

func (w *wssConn) close() {
	_ = w.conn.Close()
}

func (w *wssConn) writeFrame(opcode byte, payload []byte) error {
	w.wmu.Lock()
	defer w.wmu.Unlock()
	var hdr [14]byte
	hdr[0] = 0x80 | (opcode & 0x0F)
	n := len(payload)
	idx := 2
	switch {
	case n < 126:
		hdr[1] = 0x80 | byte(n)
	case n < 65536:
		hdr[1] = 0x80 | 126
		binary.BigEndian.PutUint16(hdr[2:4], uint16(n))
		idx = 4
	default:
		hdr[1] = 0x80 | 127
		binary.BigEndian.PutUint64(hdr[2:10], uint64(n))
		idx = 10
	}
	var mask [4]byte
	_, _ = rand.Read(mask[:])
	copy(hdr[idx:idx+4], mask[:])
	idx += 4

	masked := make([]byte, n)
	for i := 0; i < n; i++ {
		masked[i] = payload[i] ^ mask[i&3]
	}
	_ = w.conn.SetWriteDeadline(time.Now().Add(10 * time.Second))
	if _, err := w.conn.Write(hdr[:idx]); err != nil {
		return err
	}
	if n > 0 {
		if _, err := w.conn.Write(masked); err != nil {
			return err
		}
	}
	return nil
}

func (w *wssConn) writeBinary(payload []byte) error {
	return w.writeFrame(0x02, payload)
}

func (w *wssConn) readMessage() ([]byte, error) {
	var msg []byte
	for {
		_ = w.conn.SetReadDeadline(time.Now().Add(65 * time.Second))
		var h [2]byte
		if _, err := io.ReadFull(w.br, h[:]); err != nil {
			return nil, err
		}
		fin := (h[0] & 0x80) != 0
		opcode := h[0] & 0x0F
		masked := (h[1] & 0x80) != 0
		length := uint64(h[1] & 0x7F)
		switch length {
		case 126:
			var ext [2]byte
			if _, err := io.ReadFull(w.br, ext[:]); err != nil {
				return nil, err
			}
			length = uint64(binary.BigEndian.Uint16(ext[:]))
		case 127:
			var ext [8]byte
			if _, err := io.ReadFull(w.br, ext[:]); err != nil {
				return nil, err
			}
			length = binary.BigEndian.Uint64(ext[:])
		}
		if length > 256<<10 {
			return nil, errors.New("websocket frame too large")
		}
		var mask [4]byte
		if masked {
			if _, err := io.ReadFull(w.br, mask[:]); err != nil {
				return nil, err
			}
		}
		payload := make([]byte, length)
		if length > 0 {
			if _, err := io.ReadFull(w.br, payload); err != nil {
				return nil, err
			}
			if masked {
				for i := range payload {
					payload[i] ^= mask[i&3]
				}
			}
		}
		switch opcode {
		case 0x08: // close
			return nil, io.EOF
		case 0x09: // ping
			_ = w.writeFrame(0x0A, payload)
			continue
		case 0x0A: // pong
			continue
		default:
			msg = append(msg, payload...)
			if fin {
				return msg, nil
			}
		}
	}
}

// Minimal RFC-compliant MQTT 3.1.1 Codec
func mqttEncodeRemLen(n int) []byte {
	var out []byte
	for {
		b := byte(n & 0x7F)
		n >>= 7
		if n > 0 {
			b |= 0x80
		}
		out = append(out, b)
		if n == 0 {
			break
		}
	}
	return out
}

func mqttEncodeStr(s string) []byte {
	out := make([]byte, 2+len(s))
	binary.BigEndian.PutUint16(out[0:2], uint16(len(s)))
	copy(out[2:], s)
	return out
}

func mqttEncodeConnect(clientID string, keepAlive uint16) []byte {
	var body []byte
	body = append(body, mqttEncodeStr("MQTT")...)
	body = append(body, 0x04, 0x02, byte(keepAlive>>8), byte(keepAlive))
	body = append(body, mqttEncodeStr(clientID)...)
	pkt := []byte{0x10}
	pkt = append(pkt, mqttEncodeRemLen(len(body))...)
	pkt = append(pkt, body...)
	return pkt
}

func mqttEncodeSubscribe(packetID uint16, topic string) []byte {
	var body []byte
	body = append(body, byte(packetID>>8), byte(packetID))
	body = append(body, mqttEncodeStr(topic)...)
	body = append(body, 0x00)
	pkt := []byte{0x82}
	pkt = append(pkt, mqttEncodeRemLen(len(body))...)
	pkt = append(pkt, body...)
	return pkt
}

func mqttEncodePublish(topic string, payload []byte) []byte {
	body := mqttEncodeStr(topic)
	body = append(body, payload...)
	pkt := []byte{0x30}
	pkt = append(pkt, mqttEncodeRemLen(len(body))...)
	pkt = append(pkt, body...)
	return pkt
}

func mqttPopPacket(buf []byte) (pktType byte, payload, rest []byte, ok bool) {
	if len(buf) < 2 {
		return 0, nil, buf, false
	}
	pktType = buf[0] >> 4
	mult := 1
	remLen := 0
	idx := 1
	for {
		if idx >= len(buf) {
			return 0, nil, buf, false
		}
		b := buf[idx]
		remLen += int(b&0x7F) * mult
		idx++
		if (b & 0x80) == 0 {
			break
		}
		mult *= 128
		if idx > 4 {
			return 0, nil, nil, false
		}
	}
	total := idx + remLen
	if len(buf) < total {
		return 0, nil, buf, false
	}
	return pktType, buf[idx:total], buf[total:], true
}

func mqttDecodePublish(payload []byte) (topic string, body []byte, ok bool) {
	if len(payload) < 2 {
		return "", nil, false
	}
	tLen := int(binary.BigEndian.Uint16(payload[0:2]))
	if len(payload) < 2+tLen {
		return "", nil, false
	}
	return string(payload[2 : 2+tLen]), payload[2+tLen:], true
}

func appendRelayFragment(mobileURL, relayURL, roomID string) string {
	if roomID != "" {
		mobileURL += "&room=" + url.QueryEscape(roomID)
	}
	if relayURL != "" {
		mobileURL += "&relay=" + url.QueryEscape(relayURL)
	}
	return mobileURL
}
