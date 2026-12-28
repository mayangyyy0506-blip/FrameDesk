package link

import (
	"bytes"
	"context"
	"encoding/json"
	"io"
	"net/http"
	"net/netip"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"time"
)

type RelayConfig struct {
	Enabled  bool   `json:"enabled"`
	RelayURL string `json:"relayUrl"`
	TurnURL  string `json:"turnUrl"`
	TurnUser string `json:"turnUser"`
	TurnPass string `json:"turnPass"`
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
	if !cfg.Enabled || (!strings.HasPrefix(cfg.RelayURL, "https://") && !strings.HasPrefix(cfg.RelayURL, "http://")) {
		h.mu.Unlock()
		return
	}
	rCtx, rCancel := context.WithCancel(h.ctx)
	h.relayStop = rCancel
	h.mu.Unlock()

	go h.runRelayLoop(rCtx, cfg)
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

	// Upload embedded mobile UI once so 5G phone can load it over Cloudflare trusted HTTPS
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

func appendRelayFragment(mobileURL, relayURL, roomID string) string {
	if relayURL == "" || roomID == "" {
		return mobileURL
	}
	return mobileURL + "&relay=" + url.QueryEscape(relayURL) + "&room=" + url.QueryEscape(roomID)
}
