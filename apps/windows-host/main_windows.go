//go:build windows && amd64

package main

import (
	"context"
	"errors"
	"os"
	"sync"
	"sync/atomic"

	"framedesk/internal/client"
	"framedesk/internal/desk"
	"framedesk/internal/display"
	"framedesk/internal/link"
	"framedesk/internal/trust"
	"framedesk/media"
	"golang.org/x/sys/windows"
)

func main() {
	startMinimized := false
	for _, arg := range os.Args[1:] {
		if arg == "--minimized" {
			startMinimized = true
		}
	}

	stateDir, _ := trust.DefaultDir()
	go ensureFirewallAllowed()
	disp := display.NewController(stateDir)
	disp.RecoverPending()
	defer disp.Close()

	store, err := trust.Open(stateDir)
	if err != nil {
		alert("无法初始化设备身份：" + err.Error())
		return
	}
	var mu sync.Mutex
	var active *link.Host
	var activeIP string
	var clientBusy atomic.Bool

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
		h.SetDisplay(disp)
		h.SetDeskSync(link.DeskSync{
			CursorShape:    desk.CurrentCursorShape,
			ClipboardSeq:   desk.ClipboardSequence,
			ReadClipboard:  desk.ReadClipboardText,
			WriteClipboard: desk.WriteClipboardText,
			KeepAwake:      desk.SetKeepAwake,
			ShowDesktop:    desk.ShowDesktop,
		})
		h.SetExternalBusy(clientBusy.Load)
		h.SetRelay(link.LoadRelayConfig(stateDir))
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
		disp.Close()
	}

	launchViewer := func(target client.Target) error {
		mu.Lock()
		h := active
		mu.Unlock()
		if h != nil && h.Active() {
			return errors.New("本机正在被远程控制，请先断开当前共享后再连接对方")
		}
		if !clientBusy.CompareAndSwap(false, true) {
			return errors.New("已有正在进行的远程控制窗口")
		}
		go func() {
			defer clientBusy.Store(false)
			// Pass zero Quality so RunViewerWindow auto-picks the monitor's native crisp resolution!
			reason := client.RunViewerWindow(context.Background(), target, store, link.Quality{})
			desk.TrustedChanged()
			desk.Ended(reason)
		}()
		return nil
	}

	connectInvite := func(addr, code string, requestTrust bool) error {
		target, err := client.ParseInvite(addr, code, false)
		if err != nil {
			return err
		}
		target.RequestTrust = requestTrust
		return launchViewer(target)
	}

	connectTrusted := func(peer trust.Peer) error {
		host, port, err := client.ParseEndpoint(peer.LastAddr, false)
		if err != nil {
			return errors.New("该已信任设备缺少有效的局域网地址，请重新配对或核对地址")
		}
		p := peer
		return launchViewer(client.Target{
			Host:         host,
			Port:         port,
			TrustedPeer:  &p,
			RequestTrust: true,
		})
	}

	cb := desk.Callbacks{
		DeviceName:     store.DeviceName(),
		DeviceID:       store.DeviceID(),
		Addresses:      link.Addresses(),
		StartMinimized: startMinimized,
		Bind:           bind,
		OpenInvite:     openInvite,
		MobileInvite: func(invite string) string {
			mu.Lock()
			defer mu.Unlock()
			if active == nil {
				return ""
			}
			return active.MobileInviteURL(invite)
		},
		CloseInvite:    closeInvite,
		StopSession:    stopSession,
		SaveLayout:     func() error { return display.SaveCurrentLayout(stateDir) },
		RestoreLayout:  func() error { return display.RestoreSavedLayout(stateDir) },
		HasLayout:      func() bool { return display.HasSavedLayout(stateDir) },
		Shutdown:       shutdown,
		Check:          func(ctx context.Context) string { return link.LocalVideoCheck(ctx, media.Desktop{}) },
		ListTrusted:    store.List,
		Revoke:         store.Revoke,
		ConnectInvite:  connectInvite,
		ConnectTrusted: connectTrusted,
	}
	if err := desk.Run(cb); err != nil {
		alert(err.Error())
	}
}

func alert(msg string) {
	message, _ := windows.UTF16PtrFromString(msg)
	title, _ := windows.UTF16PtrFromString("璐线")
	windows.MessageBox(0, message, title, 0x10)
}
