//go:build windows && amd64

package main

import (
	"context"
	"framedesk/internal/desk"
	"framedesk/internal/link"
	"framedesk/media"
	"golang.org/x/sys/windows"
)

func main() {
	var active *link.Host
	start := func(ip string) (string, error) {
		h, invite, err := link.Listen(ip, link.UI{Approve: desk.Approve, Connected: desk.Connected}, &desk.Input{}, media.Desktop{Status: desk.Status})
		if err == nil {
			active = h
			go func() { desk.Ended(h.Serve()) }()
		}
		return invite, err
	}
	stop := func() {
		if active != nil {
			active.Stop()
		}
	}
	check := func(ctx context.Context) string { return link.LocalVideoCheck(ctx, media.Desktop{}) }
	if err := desk.Run(link.Addresses(), start, stop, check); err != nil {
		message, _ := windows.UTF16PtrFromString(err.Error())
		title, _ := windows.UTF16PtrFromString("FrameDesk")
		windows.MessageBox(0, message, title, 0x10)
	}
}
