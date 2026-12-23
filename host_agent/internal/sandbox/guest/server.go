// Package guest is a sandbox driver on the other side of a VM's wall: Server serves a driver inside the VM, on a
// Unix socket there, and Client is that driver for the agent on the Mac, whose calls reach the socket through a program run
// in the VM (`tart exec`, Bridge). The VM has no way of its own to the Mac: every call goes from the Mac to the VM.
//
// Server outlives the agent: a run goes on while the agent is replaced by its next build, which connects again and learns
// from Server how a runner ended meanwhile.
package guest

import (
	"encoding/json"
	"errors"
	"net/http"
	"os"
	"path/filepath"
	"sync"

	"github.com/tonypine/symphony/host_agent/internal/runnerrelease"
	"github.com/tonypine/symphony/host_agent/internal/sandbox"
	"github.com/tonypine/symphony/host_agent/internal/vmsession"
)

// The calls of the link: each is a POST with a JSON body and a JSON answer.
const (
	createPath  = "/sandbox/create"
	startPath   = "/sandbox/start-runner"
	deliverPath = "/sandbox/deliver"
	stopPath    = "/sandbox/stop"
	removePath  = "/sandbox/remove"
	healthPath  = "/sandbox/health"
	endPath     = "/sandbox/await-runner-end"
	hasPath     = "/release/has"
	putPath     = "/release/put"
	sessionPath = "/session"
)

// requestLimit bounds one call's body: a run spec and its environment are far under it.
const requestLimit = 16 << 20

// Driver is what Server serves: a driver that knows how its runners ended.
type Driver interface {
	sandbox.Driver
	sandbox.RunnerEnds
}

type startRequest struct {
	Key               string            `json:"key"`
	Spec              []byte            `json:"spec"`
	Env               map[string]string `json:"env"`
	RunnerTree        string            `json:"runner_tree"`
	ClaudeCodeVersion string            `json:"claude_code_version"`
}

type deliverRequest struct {
	Key     string                 `json:"key"`
	Message sandbox.ControlMessage `json:"message"`
}

type sandboxRequest struct {
	Key string `json:"key"`
}

type healthAnswer struct {
	State sandbox.State `json:"state"`
}

// endAnswer is how a sandbox's last runner ended; Known is false when no runner of it was started since Server started, so
// its end can't be known.
type endAnswer struct {
	Known bool              `json:"known"`
	End   sandbox.RunnerEnd `json:"end"`
}

// failure is why a call failed. Runtime says the reason is a sandbox.RuntimeError's, which is told as it stands.
type failure struct {
	Reason  string `json:"reason"`
	Runtime bool   `json:"runtime,omitempty"`
}

// releaseRequest names a release: a runner's tree or a Claude Code's folder.
type releaseRequest struct {
	Name string `json:"name"`
}

type hasAnswer struct {
	Has bool `json:"has"`
}

// Server serves Driver's sandboxes, and takes the releases the Mac sends into Releases.
type Server struct {
	Driver   Driver
	Releases string
	// Sessions opens a person's sessions in the VM: its account's shell and its desktop.
	Sessions *vmsession.Sessions

	mu sync.Mutex
	// ended holds, for each sandbox a runner was started in, the channel closed at that runner's end.
	ended map[string]chan struct{}
}

// ServeHTTP answers one call of the link.
func (s *Server) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		http.Error(w, "a call of the link is a POST", http.StatusMethodNotAllowed)
		return
	}
	switch r.URL.Path {
	case putPath:
		s.putRelease(w, r)
		return
	case sessionPath:
		s.serveSession(w, r)
		return
	}
	r.Body = http.MaxBytesReader(w, r.Body, requestLimit)
	ctx := r.Context()
	switch r.URL.Path {
	case createPath:
		serve(w, r, func(spec sandbox.Spec) (sandbox.Sandbox, error) { return s.Driver.Create(ctx, spec) })
	case startPath:
		serve(w, r, func(start startRequest) (struct{}, error) { return struct{}{}, s.startRunner(r, start) })
	case deliverPath:
		serve(w, r, func(asked deliverRequest) (struct{}, error) {
			return struct{}{}, s.Driver.Deliver(ctx, sandbox.Sandbox{Key: asked.Key}, asked.Message)
		})
	case stopPath:
		serve(w, r, func(asked sandboxRequest) (struct{}, error) {
			return struct{}{}, s.Driver.Stop(ctx, sandbox.Sandbox{Key: asked.Key})
		})
	case removePath:
		serve(w, r, func(asked sandboxRequest) (struct{}, error) {
			return struct{}{}, s.Driver.Remove(ctx, sandbox.Sandbox{Key: asked.Key})
		})
	case healthPath:
		serve(w, r, func(asked sandboxRequest) (healthAnswer, error) {
			state, err := s.Driver.Health(ctx, sandbox.Sandbox{Key: asked.Key})
			return healthAnswer{State: state}, err
		})
	case endPath:
		serve(w, r, func(asked sandboxRequest) (endAnswer, error) { return s.awaitRunnerEnd(r, asked.Key) })
	case hasPath:
		serve(w, r, func(asked releaseRequest) (hasAnswer, error) {
			if err := sandbox.CheckName(asked.Name); err != nil {
				return hasAnswer{}, err
			}
			_, err := os.Stat(filepath.Join(s.Releases, asked.Name))
			return hasAnswer{Has: err == nil}, nil
		})
	default:
		http.NotFound(w, r)
	}
}

// putRelease unpacks the call's body, a tarball, as the release its name says.
func (s *Server) putRelease(w http.ResponseWriter, r *http.Request) {
	name := r.URL.Query().Get("name")
	err := sandbox.CheckName(name)
	if err == nil {
		err = runnerrelease.Unpack(r.Body, filepath.Join(s.Releases, name))
	}
	if err != nil {
		answerJSON(w, http.StatusUnprocessableEntity, failure{Reason: err.Error()})
		return
	}
	answerJSON(w, http.StatusOK, struct{}{})
}

func (s *Server) startRunner(r *http.Request, start startRequest) error {
	ended := make(chan struct{})
	var once sync.Once
	s.mu.Lock()
	before := s.ended[start.Key]
	if s.ended == nil {
		s.ended = map[string]chan struct{}{}
	}
	s.ended[start.Key] = ended
	s.mu.Unlock()
	err := s.Driver.StartRunner(r.Context(), sandbox.Sandbox{Key: start.Key}, sandbox.RunStart{
		Spec: start.Spec, Env: start.Env, RunnerTree: start.RunnerTree, ClaudeCodeVersion: start.ClaudeCodeVersion,
		Ended: func() { once.Do(func() { close(ended) }) },
	})
	if err != nil {
		// No runner started: the end to wait for is the one before it, if any.
		s.mu.Lock()
		if s.ended[start.Key] == ended {
			if before == nil {
				delete(s.ended, start.Key)
			} else {
				s.ended[start.Key] = before
			}
		}
		s.mu.Unlock()
	}
	return err
}

// awaitRunnerEnd answers once the sandbox's last runner ended, or its caller went away.
func (s *Server) awaitRunnerEnd(r *http.Request, key string) (endAnswer, error) {
	s.mu.Lock()
	ended := s.ended[key]
	s.mu.Unlock()
	if ended == nil {
		return endAnswer{}, nil
	}
	select {
	case <-ended:
	case <-r.Context().Done():
		return endAnswer{}, r.Context().Err()
	}
	end, known := s.Driver.RunnerEnd(sandbox.Sandbox{Key: key})
	return endAnswer{Known: known, End: end}, nil
}

func serve[Asked, Answer any](w http.ResponseWriter, r *http.Request, call func(Asked) (Answer, error)) {
	var asked Asked
	if err := json.NewDecoder(r.Body).Decode(&asked); err != nil {
		answerJSON(w, http.StatusBadRequest, failure{Reason: "the call is not JSON: " + err.Error()})
		return
	}
	answer, err := call(asked)
	if err != nil {
		said := failure{Reason: err.Error()}
		var runtime *sandbox.RuntimeError
		if errors.As(err, &runtime) {
			said = failure{Reason: runtime.Reason, Runtime: true}
		}
		answerJSON(w, http.StatusUnprocessableEntity, said)
		return
	}
	answerJSON(w, http.StatusOK, answer)
}

func answerJSON(w http.ResponseWriter, status int, answer any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(answer)
}
