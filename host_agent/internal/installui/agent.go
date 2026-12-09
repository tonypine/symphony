package installui

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"net/url"
	"strings"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/setup"
	"github.com/tonypine/symphony/host_agent/internal/status"
)

// AgentPage is the installed agent's status and setup pages on this machine (status.Address): the
// window reads the agent's progress from /status.json and pairs through /setup/pair, as a person
// on the setup page does.
type AgentPage struct {
	Address string
	HTTP    *http.Client
}

// NewAgentPage is the agent's pages at status.Address.
func NewAgentPage() *AgentPage {
	return &AgentPage{Address: status.Address, HTTP: &http.Client{Timeout: 60 * time.Second}}
}

// Snapshot is the agent's status now; an error when it does not answer.
func (p *AgentPage) Snapshot(ctx context.Context) (*status.Snapshot, error) {
	ctx, cancel := context.WithTimeout(ctx, 3*time.Second)
	defer cancel()
	request, err := http.NewRequestWithContext(ctx, http.MethodGet, "http://"+p.Address+"/status.json", nil)
	if err != nil {
		return nil, err
	}
	response, err := p.HTTP.Do(request)
	if err != nil {
		return nil, err
	}
	defer response.Body.Close()
	if response.StatusCode != http.StatusOK {
		return nil, fmt.Errorf("the agent's status: %d", response.StatusCode)
	}
	var snapshot status.Snapshot
	if err := json.NewDecoder(response.Body).Decode(&snapshot); err != nil {
		return nil, err
	}
	return &snapshot, nil
}

// PairingError is a pairing refused, by Symphony or the agent: the refusal's code (setup.Refusal).
type PairingError struct {
	Code    string
	Message string
}

func (e *PairingError) Error() string { return PlainWords(e.Code, e.Message) }

// Pair sends code to the agent, which trades it with Symphony; a machine paired already is no
// error.
func (p *AgentPage) Pair(ctx context.Context, code string) error {
	form := url.Values{"code": {code}}
	request, err := http.NewRequestWithContext(ctx, http.MethodPost, "http://"+p.Address+"/setup/pair", strings.NewReader(form.Encode()))
	if err != nil {
		return err
	}
	request.Header.Set("Content-Type", "application/x-www-form-urlencoded")
	request.Header.Set("Accept", "application/json")
	request.Header.Set("Origin", "http://"+p.Address)
	response, err := p.HTTP.Do(request)
	if err != nil {
		return &PairingError{Code: codeAgentSilent}
	}
	defer response.Body.Close()
	if response.StatusCode == http.StatusNoContent {
		return nil
	}
	var refusal setup.Refusal
	if err := json.NewDecoder(response.Body).Decode(&refusal); err != nil || refusal.Code == "" {
		return &PairingError{Code: codeAgentSilent}
	}
	if refusal.Code == setup.RefusedAlreadyPaired {
		return nil
	}
	return &PairingError{Code: refusal.Code, Message: refusal.Message}
}

// codeAgentSilent: the agent did not answer the window, or not as the window expects.
const codeAgentSilent = "agent_silent"

// PlainWords is what the window says of a pairing refused with code: Symphony's refusals
// (expired, used, unknown, too_many_attempts) and the agent's own, in the window's words; any other,
// the agent's message.
func PlainWords(code, message string) string {
	switch code {
	case "expired":
		return "This code has expired. Get a new one in Symphony."
	case "used":
		return "This code was already used. Get a new one in Symphony."
	case "unknown":
		return "Symphony doesn't know this code. Check it and try again."
	case "too_many_attempts":
		return "Too many wrong codes. Try again in 10 minutes."
	case setup.RefusedUnreachable:
		return "Symphony didn't answer. Check this PC's connection and try again."
	case codeAgentSilent:
		return "The agent didn't answer. Try again."
	}
	if message != "" {
		return message
	}
	return "Symphony refused the code (" + code + ")."
}

// plainError is what the window says of err from a step it ran.
func plainError(err error) string {
	var pairing *PairingError
	if errors.As(err, &pairing) {
		return pairing.Error()
	}
	return err.Error()
}
