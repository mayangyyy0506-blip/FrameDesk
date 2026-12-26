//go:build windows && amd64

package main

import (
	"context"
	"errors"
	"sync"

	"framedesk/internal/desk"
	"framedesk/internal/link"
	"framedesk/internal/trust"
	"framedesk/media"
	"golang.org/x/sys/windows"
)

func main() {
	store, err := trust.Open("")
	if err != nil {
		alert("无法初始化设备身份：" + err.Error())
		return
	}
	var mu sync.Mutex
	var active *link.Host
	var activeIP string

	ui := link.UI{
		Approve: func(req link.ApprovalRequest) link.ApprovalResult {
			in, au, tr, ok := desk.Approve(req.PeerIP, req.PeerName, req.PeerID, req.Digits, req.RequestTrust)
			return link.ApprovalResult{Input: in, Audio: au, Trust: tr, OK: ok}
		},
		Connected:      desk.Connected,
		SessionEnded:   desk.Ended,
		TrustedChanged: desk.TrustedChanged,
	}

	bind := func(ip string) error {
		mu.Lock()
		defer mu.Unlock()
		if active != nil && activeIP == ip {
			return nil
		}
		if active != nil {
			active.Stop()
			active = nil
			activeIP = ""
		}
		h, err := link.Listen(ip, store, ui, &desk.Input{}, media.Desktop{Status: desk.Status})
		if err != nil {
			return err
		}
		active = h
		activeIP = ip
		go func(host *link.Host) {
			_ = host.Serve()
		}(h)
		return nil
	}

	openInvite := func() (string, error) {
		mu.Lock()
		h := active
		mu.Unlock()
		if h == nil {
			return "", errors.New("未选择有效的局域网地址")
		}
		return h.OpenInvite(), nil
	}

	closeInvite := func() {
		mu.Lock()
		h := active
		mu.Unlock()
		if h != nil {
			h.CloseInvite()
		}
	}

	stopSession := func() {
		mu.Lock()
		h := active
		mu.Unlock()
		if h != nil {
			h.StopSession()
		}
	}

	shutdown := func() {
		mu.Lock()
		h := active
		active = nil
		activeIP = ""
		mu.Unlock()
		if h != nil {
			h.Stop()
		}
	}

	cb := desk.Callbacks{
		DeviceName:  store.DeviceName(),
		DeviceID:    store.DeviceID(),
		Addresses:   link.Addresses(),
		Bind:        bind,
		OpenInvite:  openInvite,
		CloseInvite: closeInvite,
		StopSession: stopSession,
		Shutdown:    shutdown,
		Check:       func(ctx context.Context) string { return link.LocalVideoCheck(ctx, media.Desktop{}) },
		ListTrusted: store.List,
		Revoke:      store.Revoke,
	}
	if err := desk.Run(cb); err != nil {
		alert(err.Error())
	}
}

func alert(msg string) {
	message, _ := windows.UTF16PtrFromString(msg)
	title, _ := windows.UTF16PtrFromString("FrameDesk")
	windows.MessageBox(0, message, title, 0x10)
}
