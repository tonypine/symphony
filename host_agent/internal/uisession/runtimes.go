package uisession

import (
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"regexp"
)

// RuntimePath is the request that installs one runtime the run needs and its manifest does not
// declare (POST, a RuntimeRequest): the host fills its runtime cache with it, as it fills the
// manifest's runtimes before a run starts, since the sandbox cannot reach the download hosts.
const RuntimePath = "/run/runtime"

// RuntimeRequest is one runtime: a mise tool and the version asked of it (24, 3.12, latest).
type RuntimeRequest struct {
	Tool    string `json:"tool"`
	Version string `json:"version"`
}

var (
	runtimeTool    = regexp.MustCompile(`^[a-z0-9][a-z0-9:_./-]{0,127}$`)
	runtimeVersion = regexp.MustCompile(`^[A-Za-z0-9][A-Za-z0-9_.+-]{0,63}$`)
)

// Check refuses a tool or version that is not one.
func (r RuntimeRequest) Check() error {
	switch {
	case !runtimeTool.MatchString(r.Tool):
		return fmt.Errorf("%q is not a runtime", r.Tool)
	case !runtimeVersion.MatchString(r.Version):
		return fmt.Errorf("%q is not a version", r.Version)
	}
	return nil
}

// Runtimes fills the host's runtime cache with a runtime for the sandbox.
type Runtimes interface {
	Fill(ctx context.Context, tool, version string) error
}

func (s *Server) serveRuntime(writer http.ResponseWriter, request *http.Request) {
	if s.Runtimes == nil {
		http.Error(writer, "this host installs no runtime on request", http.StatusNotImplemented)
		return
	}
	if request.Method != http.MethodPost {
		http.Error(writer, "a runtime is installed with POST", http.StatusMethodNotAllowed)
		return
	}
	var asked RuntimeRequest
	if err := json.NewDecoder(io.LimitReader(request.Body, maxRequestBytes)).Decode(&asked); err != nil {
		http.Error(writer, "the request is not JSON: "+err.Error(), http.StatusBadRequest)
		return
	}
	if err := asked.Check(); err != nil {
		http.Error(writer, err.Error(), http.StatusBadRequest)
		return
	}
	if err := s.Runtimes.Fill(request.Context(), asked.Tool, asked.Version); err != nil {
		http.Error(writer, err.Error(), http.StatusBadGateway)
		return
	}
	s.logf("runtime %s@%s: filled", asked.Tool, asked.Version)
	writer.WriteHeader(http.StatusOK)
}
