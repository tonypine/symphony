//go:build windows

package service

import (
	"context"

	"golang.org/x/sys/windows/svc"
)

// Run runs run as the Windows service Name when the service manager started the process, until it
// is stopped or Windows shuts down; started any other way, until an interrupt. A run that ends in
// error ends the service with a failure exit, so the service manager restarts it (the installer's
// recovery actions).
func Run(run func(context.Context) error) error {
	inService, err := svc.IsWindowsService()
	if err != nil || !inService {
		return runProcess(run)
	}
	return svc.Run(Name, &handler{run: run})
}

type handler struct {
	run func(context.Context) error
	err error
}

func (h *handler) Execute(_ []string, requests <-chan svc.ChangeRequest, changes chan<- svc.Status) (bool, uint32) {
	changes <- svc.Status{State: svc.StartPending}
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	done := make(chan error, 1)
	go func() { done <- h.run(ctx) }()
	changes <- svc.Status{State: svc.Running, Accepts: svc.AcceptStop | svc.AcceptShutdown}
	for {
		select {
		case h.err = <-done:
			changes <- svc.Status{State: svc.StopPending}
			if h.err != nil {
				return true, 1
			}
			return false, 0
		case request := <-requests:
			switch request.Cmd {
			case svc.Interrogate:
				changes <- request.CurrentStatus
			case svc.Stop, svc.Shutdown:
				changes <- svc.Status{State: svc.StopPending}
				cancel()
				h.err = <-done
				return false, 0
			}
		}
	}
}
