//go:build windows && amd64

package main

import (
	"os"
	"os/exec"
	"syscall"
)

const createNoWindow = 0x08000000

// ensureFirewallAllowed silently registers inbound UDP & TCP allow rules for LuXian.exe
// in Windows Defender Firewall without flashing any console window or requiring UAC prompts.
func ensureFirewallAllowed() {
	exe, err := os.Executable()
	if err != nil || exe == "" {
		return
	}
	const ruleName = "LuXian Remote Desktop"
	check := exec.Command("netsh", "advfirewall", "firewall", "show", "rule", "name="+ruleName)
	check.SysProcAttr = &syscall.SysProcAttr{CreationFlags: createNoWindow}
	if out, err := check.CombinedOutput(); err == nil && len(out) > 0 && containsString(string(out), exe) {
		return
	}
	del := exec.Command("netsh", "advfirewall", "firewall", "delete", "rule", "name="+ruleName)
	del.SysProcAttr = &syscall.SysProcAttr{CreationFlags: createNoWindow}
	_ = del.Run()

	for _, proto := range []string{"UDP", "TCP"} {
		add := exec.Command("netsh", "advfirewall", "firewall", "add", "rule",
			"name="+ruleName,
			"dir=in",
			"action=allow",
			"program="+exe,
			"enable=yes",
			"profile=any",
			"protocol="+proto,
		)
		add.SysProcAttr = &syscall.SysProcAttr{CreationFlags: createNoWindow}
		_ = add.Run()
	}
}

func containsString(haystack, needle string) bool {
	if len(needle) == 0 || len(haystack) < len(needle) {
		return false
	}
	for i := 0; i <= len(haystack)-len(needle); i++ {
		if haystack[i:i+len(needle)] == needle {
			return true
		}
	}
	return false
}
