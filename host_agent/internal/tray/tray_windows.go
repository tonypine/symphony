//go:build windows

package tray

import (
	"context"
	"net/http"
	"os/exec"
	"time"

	"fyne.io/systray"
)

// Run shows the icon until the person quits it from its menu: it reads the agent's status every
// PollInterval, and its menu opens the status page and the agent's log (logPath).
func Run(logPath string) error {
	systray.Run(func() { ready(logPath) }, func() {})
	return nil
}

func ready(logPath string) {
	systray.SetTitle("Symphony agent")
	openStatus := systray.AddMenuItem("Open status", "The agent's status page")
	openLogs := systray.AddMenuItem("Open logs", "The agent's log")
	systray.AddSeparator()
	quit := systray.AddMenuItem("Quit", "Hide this icon until the next login")
	client := &http.Client{Timeout: 3 * time.Second}
	refresh := func() {
		ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
		defer cancel()
		light, line := View(Read(ctx, client, StatusURL))
		systray.SetIcon(Icon(light))
		systray.SetTooltip(line)
	}
	refresh()
	go func() {
		ticker := time.NewTicker(PollInterval)
		defer ticker.Stop()
		for {
			select {
			case <-ticker.C:
				refresh()
			case <-openStatus.ClickedCh:
				_ = exec.Command("rundll32", "url.dll,FileProtocolHandler", StatusURL).Start()
			case <-openLogs.ClickedCh:
				_ = exec.Command("notepad.exe", logPath).Start()
			case <-quit.ClickedCh:
				systray.Quit()
				return
			}
		}
	}()
}
