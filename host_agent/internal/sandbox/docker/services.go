package docker

import (
	"context"
	"fmt"
	"sort"
	"strings"

	"github.com/tonypine/symphony/host_agent/internal/uisession"
)

// appServices are a ticket's app services (uisession.Services): each a container
// symphony-svc-<ticket>-<name> on the sandbox's internal network, reachable from the sandbox at its
// name (--network-alias), labelled with the ticket so Remove finds them. The network's fence keeps
// them in as it keeps the sandbox in: they reach nothing outside it.
type appServices struct {
	ticket string
}

func serviceContainer(ticket, name string) string { return "symphony-svc-" + ticket + "-" + name }

// Start removes the ticket's services, then starts these: a pass starts from fresh databases.
func (s appServices) Start(ctx context.Context, services []uisession.Service) error {
	if err := s.Stop(ctx); err != nil {
		return err
	}
	for _, service := range services {
		if strings.HasPrefix(service.Image, "-") {
			return fmt.Errorf("%q is not an image", service.Image)
		}
		args := []string{
			"run", "-d", "--name", serviceContainer(s.ticket, service.Name),
			"--label", "symphony.ticket=" + s.ticket, "--label", "symphony.service=" + service.Name,
			"--network", networkName(s.ticket), "--network-alias", service.Name,
			"--security-opt", "no-new-privileges",
		}
		names := make([]string, 0, len(service.Env))
		for name := range service.Env {
			names = append(names, name)
		}
		sort.Strings(names)
		for _, name := range names {
			args = append(args, "-e", name+"="+service.Env[name])
		}
		args = append(args, service.Image)
		if _, err := run(ctx, nil, nil, args...); err != nil {
			return fmt.Errorf("app service %s (%s): %w", service.Name, service.Image, err)
		}
	}
	return nil
}

// Stop removes every service container of the ticket.
func (s appServices) Stop(ctx context.Context) error {
	output, err := run(ctx, nil, nil, "ps", "-aq", "--filter", "label=symphony.service", "--filter", "label=symphony.ticket="+s.ticket)
	if err != nil {
		return fmt.Errorf("listing the app services: %w", err)
	}
	ids := strings.Fields(string(output))
	if len(ids) == 0 {
		return nil
	}
	if _, err := run(ctx, nil, nil, append([]string{"rm", "-f"}, ids...)...); err != nil && !isMissing(err) {
		return fmt.Errorf("removing the app services: %w", err)
	}
	return nil
}
