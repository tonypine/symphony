package gui

import (
	"context"

	"github.com/tonypine/symphony/host_agent/internal/installui"
)

// Alert shows text in a message box: an error before the window can open.
func Alert(text string) { alert(text) }

// stepRow is one step's row: its dot, its title and its detail.
type stepRow struct{ dot, title, detail uintptr }

// RunInstall opens the install window for the Symphony whose agent channel is at address (shown as
// a person knows it: installui.DisplayAddress) and runs flow until the person closes it. The flow reads the agent's progress while the window is open; closing the window
// leaves the agent going.
func RunInstall(address string, flow *installui.Flow) {
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	const width, left, labelWidth = 460, 20, 70
	field := int32(left + labelWidth + 6)
	steps := installui.Steps(installui.Local{}, nil)
	height := int32(276 + 24*len(steps))
	w := newWindow("Symphony", width, height)
	w.headingLabel("Add this PC to Symphony", left, 16, width-2*left)
	w.label("Server", left, 58, labelWidth, colorSecondary, 0)
	w.label(installui.DisplayAddress(address), field, 58, width-field-left, colorPrimary, 0)
	codeLabel := w.label("Code", left, 90, labelWidth, colorSecondary, 0)
	code := w.edit(field, 86, 130, esUppercase)
	sendMessage(code, emLimitText, 12, 0)
	sendMessage(code, emSetCueBanner, 0, uintptrOf(utf16("XXXX-XXXX")))
	codeProblem := w.label("", field, 114, width-field-left, colorProblem, 0)

	rows := make([]stepRow, len(steps))
	y := int32(144)
	for i, step := range steps {
		rows[i] = stepRow{
			dot:    w.label("●", left, y, 16, colorTertiary, 0),
			title:  w.label(step.Title, left+20, y, 170, colorSecondary, 0),
			detail: w.label("", left+196, y, width-left-196-left, colorSecondary, 0),
		}
		y += 24
	}
	problem := w.paragraph(left, y+8, width-2*left, 40, colorProblem)
	result := w.label("", left, y+56, width-2*left, colorSecondary, 0)
	buttons := y + 92
	var primary uintptr
	closeWindow := func() {
		if flow.View().CanClose {
			cancel()
			w.close()
		}
	}
	primary = w.button(idOK, "Install", width-left-96-8-96, buttons, 96, func() { flow.Submit(ctx, getText(code)) })
	closeButton := w.button(idCancel, "Close", width-left-96, buttons, 96, closeWindow)
	w.onClose = closeWindow

	focused := false
	w.onRefresh = func() {
		view := flow.View()
		// The code row is there only while a code is wanted: never on a paired machine.
		for _, control := range []uintptr{codeLabel, code, codeProblem} {
			show(control, view.CodeShown)
		}
		sendMessage(code, emSetReadOnly, boolean(!view.CodeOpen), 0)
		setText(codeProblem, view.CodeProblem)
		failure := ""
		for i, step := range view.Steps {
			drawStep(w, rows[i], step)
			if step.State == installui.Failed && failure == "" {
				failure = step.Detail
			}
		}
		setText(problem, failure)
		switch {
		case view.Joined:
			setText(result, "This PC is joined")
			w.setColor(result, colorDone)
		case view.RestartNeeded:
			setText(result, "Restart Windows to finish.")
			w.setColor(result, colorYou)
		case len(view.Steps) > 1 && view.Steps[1].State == installui.Done:
			setText(result, "Setup goes on if you close this window.")
			w.setColor(result, colorSecondary)
		default:
			setText(result, "")
		}
		show(primary, view.Action != installui.ActionNone)
		setText(primary, string(view.Action))
		enable(closeButton, view.CanClose)
		if view.CodeShown && view.CodeOpen && !focused {
			procSetFocus.Call(code)
			focused = true
		}
	}
	flow.Changed = w.refresh
	go flow.Run(ctx)
	w.open()
}

// drawStep shows step in row: a dot in the state's colour, the title, and the detail (a
// percentage, what the step waits for) or the state's word.
func drawStep(w *window, row stepRow, step installui.Step) {
	dot, title, detailColor := uint32(colorTertiary), uint32(colorPrimary), uint32(colorSecondary)
	detail := step.Detail
	switch step.State {
	case installui.Pending:
		title = colorSecondary
	case installui.Waiting:
		dot, detailColor = colorYou, colorYou
	case installui.Running:
		dot = colorWorking
		if detail == "" {
			detail = step.State.Word()
		}
	case installui.Done:
		dot, detail = colorDone, step.State.Word()
	case installui.Failed:
		dot, detailColor, detail = colorProblem, colorProblem, step.State.Word()
	}
	w.setColor(row.dot, dot)
	w.setColor(row.title, title)
	w.setColor(row.detail, detailColor)
	setText(row.detail, detail)
}
