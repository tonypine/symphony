package uisession

import (
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"regexp"
)

// ServicesPath is the request that starts a QA pass's app services (POST, a ServicesRequest) and
// removes them (DELETE): the databases, caches and mail catchers the manifest's products name in
// app.services, run beside the sandbox on its network, each reachable at its name.
const ServicesPath = "/run/app-services"

// maxServices bounds a request: a manifest names a handful.
const maxServices = 32

// Service is one service to start: its name, which is its address on the sandbox's network, its
// image (name:tag) and its environment.
type Service struct {
	Name  string            `json:"name"`
	Image string            `json:"image"`
	Env   map[string]string `json:"env"`
	// Port is the port the service listens on, which its start waits to answer; 0 when none is known.
	Port int `json:"port,omitempty"`
}

// ServicesRequest is what the runner asks for: the pass's services.
type ServicesRequest struct {
	Services []Service `json:"services"`
	PassID   string    `json:"pass_id"`
}

var (
	serviceName  = regexp.MustCompile(`^[a-z0-9][a-z0-9_.-]{0,62}$`)
	imageName    = regexp.MustCompile(`^[A-Za-z0-9][A-Za-z0-9_./:@-]{0,254}$`)
	variableName = regexp.MustCompile(`^[A-Za-z_][A-Za-z0-9_.]{0,127}$`)
)

// Check refuses a request with no service, too many, or a name, image or variable that is not one.
func (r ServicesRequest) Check() error {
	if len(r.Services) == 0 || len(r.Services) > maxServices {
		return fmt.Errorf("a request names 1 to %d services, not %d", maxServices, len(r.Services))
	}
	if r.PassID != "" && !passName.MatchString(r.PassID) {
		return fmt.Errorf("%q is not a pass id", r.PassID)
	}
	seen := map[string]bool{}
	for _, service := range r.Services {
		switch {
		case !serviceName.MatchString(service.Name):
			return fmt.Errorf("%q is not a service name", service.Name)
		case seen[service.Name]:
			return fmt.Errorf("service %q is named twice", service.Name)
		case !imageName.MatchString(service.Image):
			return fmt.Errorf("%q is not an image", service.Image)
		case service.Port < 0 || service.Port > 65535:
			return fmt.Errorf("service %q: %d is not a port", service.Name, service.Port)
		}
		seen[service.Name] = true
		for name := range service.Env {
			if !variableName.MatchString(name) {
				return fmt.Errorf("%q is not a variable name", name)
			}
		}
	}
	return nil
}

// Services starts and removes the app services of the sandbox the server answers for.
type Services interface {
	// Start replaces the sandbox's services with these, started: it pulls the images the host
	// lacks, runs each, and returns once every one is running, healthy where its image declares a
	// healthcheck and, where it has a Port, answering a connect on it. Each step has its own bound;
	// an error names the service that did not start or get ready in time, and its port.
	Start(ctx context.Context, services []Service) error
	// Stop removes the sandbox's services; with none it is done.
	Stop(ctx context.Context) error
}

func (s *Server) serveServices(writer http.ResponseWriter, request *http.Request) {
	if s.Services == nil {
		http.Error(writer, "app.services need a Linux host: this host starts no service containers", http.StatusNotImplemented)
		return
	}
	switch request.Method {
	case http.MethodPost:
		var asked ServicesRequest
		if err := json.NewDecoder(io.LimitReader(request.Body, maxRequestBytes)).Decode(&asked); err != nil {
			http.Error(writer, "the request is not JSON: "+err.Error(), http.StatusBadRequest)
			return
		}
		if err := asked.Check(); err != nil {
			http.Error(writer, err.Error(), http.StatusBadRequest)
			return
		}
		if err := s.Services.Start(request.Context(), asked.Services); err != nil {
			http.Error(writer, err.Error(), http.StatusBadGateway)
			return
		}
		s.logf("app services: %d started", len(asked.Services))
	case http.MethodDelete:
		if err := s.Services.Stop(request.Context()); err != nil {
			http.Error(writer, err.Error(), http.StatusBadGateway)
			return
		}
		s.logf("app services: removed")
	default:
		http.Error(writer, "app services are started with POST and removed with DELETE", http.StatusMethodNotAllowed)
		return
	}
	writer.WriteHeader(http.StatusOK)
}
