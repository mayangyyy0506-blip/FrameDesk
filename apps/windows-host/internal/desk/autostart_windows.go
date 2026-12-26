//go:build windows && amd64

package desk

import (
	"errors"
	"os"
	"os/exec"
	"syscall"
)

const autoStartTaskName = "LuXianAutoStart"

func runHidden(name string, args ...string) error {
	cmd := exec.Command(name, args...)
	cmd.SysProcAttr = &syscall.SysProcAttr{CreationFlags: 0x08000000} // CREATE_NO_WINDOW
	return cmd.Run()
}

// AutoStartEnabled reports whether the highest-privilege logon task exists.
func AutoStartEnabled() bool {
	return runHidden("schtasks.exe", "/Query", "/TN", autoStartTaskName) == nil
}

// SetAutoStart creates or removes a highest-privilege Windows logon scheduled task
// so LuXian launches elevated directly into the system tray without UAC prompts on reboot.
func SetAutoStart(enable bool) error {
	if !enable {
		_ = runHidden("schtasks.exe", "/Delete", "/TN", autoStartTaskName, "/F")
		return nil
	}
	if !IsElevated() {
		return errors.New("需要管理员权限才能配置免 UAC 开机自启")
	}
	exe, err := os.Executable()
	if err != nil || exe == "" {
		return errors.New("无法定位当前程序路径")
	}
	tr := `"` + exe + `" --minimized`
	if err := runHidden("schtasks.exe", "/Create", "/TN", autoStartTaskName, "/TR", tr, "/SC", "ONLOGON", "/RL", "HIGHEST", "/F"); err != nil {
		return errors.New("创建开机自启任务失败，请确认已授予管理员权限")
	}
	return nil
}
