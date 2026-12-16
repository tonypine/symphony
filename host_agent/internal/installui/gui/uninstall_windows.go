package gui

import (
	"context"
	"strings"

	"github.com/tonypine/symphony/host_agent/internal/installui"
)

// RunUninstall opens the uninstall window and runs flow until the person closes it. The host VM
// stays unless the person ticks "Also remove the host VM".
func RunUninstall(flow *installui.UninstallFlow) {
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	const width, left = 420, 20
	rowsMax := len(installui.UninstallSteps(true, nil))
	height := int32(336 + 24*rowsMax)
	w := newWindow("Symphony", width, height)
	w.headingLabel("Remove Symphony agent", left, 16, width-2*left)
	withVM := w.checkBox("Also remove the host VM", left, 58, width-2*left, func() { w.onRefresh() })

	rows := make([]stepRow, rowsMax)
	y := int32(92)
	for i := range rows {
		rows[i] = stepRow{
			dot:    w.label("", left, y, 16, colorTertiary, 0),
			title:  w.label("", left+20, y, 170, colorSecondary, 0),
			detail: w.label("", left+196, y, width-left-196-left, colorSecondary, 0),
		}
		y += 24
	}
	problem := w.paragraph(left, y+8, width-2*left, 180, colorProblem)
	result := w.label("", left, y+192, width-2*left, colorDone, 0)
	buttons := y + 224
	closeWindow := func() {
		if flow.View(checked(withVM)).CanClose {
			cancel()
			w.close()
		}
	}
	primary := w.button(idAction, "Remove", width-left-96-8-96, buttons, 96, func() { flow.Start(ctx, checked(withVM)) })
	closeButton := w.button(idCancel, "Close", width-left-96, buttons, 96, closeWindow)
	w.onClose = closeWindow

	w.onRefresh = func() {
		view := flow.View(checked(withVM))
		enable(withVM, view.ChoiceOpen)
		failure := ""
		for i, row := range rows {
			if i >= len(view.Steps) {
				setText(row.dot, "")
				setText(row.title, "")
				setText(row.detail, "")
				continue
			}
			step := view.Steps[i]
			setText(row.dot, "●")
			setText(row.title, step.Title)
			drawStep(w, row, step)
			if step.State == installui.Pending {
				setText(row.detail, "")
			}
			if step.State == installui.Failed && failure == "" {
				failure = step.Detail
			}
		}
		if failure != "" && view.Warning != "" {
			failure += "\r\n\r\n"
		}
		// A label breaks a line at CR LF only.
		setText(problem, failure+strings.ReplaceAll(view.Warning, "\n", "\r\n"))
		if view.Removed {
			setText(result, "Symphony agent removed")
		} else {
			setText(result, "")
		}
		show(primary, view.Action != "")
		setText(primary, view.Action)
		enable(closeButton, view.CanClose)
	}
	flow.Changed = w.refresh
	go flow.LookAtHostVM(ctx)
	w.open()
}
