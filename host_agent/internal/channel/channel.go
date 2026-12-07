// Package channel is the agent's side of Symphony's agent channel (/agent/*): enrolment with the
// cloud-init token, then the manifest, the secrets and the reports, each with the agent's
// credential as a bearer token.
package channel

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"strings"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/manifest"
)

// ErrUnauthorized is Symphony refusing the credential or the token: retrying will not help.
var ErrUnauthorized = errors.New("symphony refused the agent's credential")

// Client talks to one Symphony's agent channel, rooted at BaseURL (".../agent").
type Client struct {
	BaseURL    string
	Credential string
	HTTP       *http.Client
}

// New is a client of the channel at baseURL, with a timeout on every request.
func New(baseURL, credential string) *Client {
	return &Client{
		BaseURL:    strings.TrimRight(baseURL, "/"),
		Credential: credential,
		HTTP:       &http.Client{Timeout: 30 * time.Second},
	}
}

// Enrolment is what a token trades for: the host Symphony made and the agent's credential.
type Enrolment struct {
	HostID     string `json:"host_id"`
	Credential string `json:"agent_credential"`
}

// Enrol trades the cloud-init token for the host and its credential, once. kind is "machine" for
// a machine's agent (a Windows PC that owns a host VM), empty for a host's.
func (c *Client) Enrol(ctx context.Context, token, name, version, kind string) (Enrolment, error) {
	var enrolment Enrolment
	body := map[string]string{"token": token, "name": name, "agent_version": version}
	if kind != "" {
		body["kind"] = kind
	}
	err := c.do(ctx, http.MethodPost, "/enrol", body, false, &enrolment)
	return enrolment, err
}

// Manifest is everything the host should run now.
func (c *Client) Manifest(ctx context.Context) (manifest.Manifest, error) {
	var m manifest.Manifest
	err := c.do(ctx, http.MethodGet, "/manifest", nil, true, &m)
	return m, err
}

// Secret is the value of the secret `name`, one of the host's projects'.
func (c *Client) Secret(ctx context.Context, name string) (string, error) {
	var answer struct {
		Value string `json:"value"`
	}
	err := c.do(ctx, http.MethodGet, "/secrets?name="+url.QueryEscape(name), nil, true, &answer)
	return answer.Value, err
}

// RunSecret is the value of the secret `name` for run runID: a credential its spec names or one
// of its repository's secrets.
func (c *Client) RunSecret(ctx context.Context, runID, name string) (string, error) {
	var answer struct {
		Value string `json:"value"`
	}
	query := url.Values{"name": {name}, "run_id": {runID}}
	err := c.do(ctx, http.MethodGet, "/secrets?"+query.Encode(), nil, true, &answer)
	return answer.Value, err
}

// ReportAnswer is Symphony's answer to a report. A machine's carries what Symphony knows of its
// host VM (nil before the VM's host is made).
type ReportAnswer struct {
	HostVM *HostVMSummary `json:"host_vm"`
}

// HostVMSummary is the machine's host VM as Symphony sees it: its host, its status beside its
// heartbeat ("Restarting host", "Recreating host"; empty when none), when its agent last reported
// and the run slots it holds.
type HostVMSummary struct {
	HostID         string `json:"host_id"`
	Name           string `json:"name"`
	Status         string `json:"status"`
	LastReportedAt string `json:"last_reported_at"`
	SlotsUsed      int    `json:"slots_used"`
}

// Report sends one pass's report.
func (c *Client) Report(ctx context.Context, report manifest.Report) (ReportAnswer, error) {
	var answer ReportAnswer
	err := c.do(ctx, http.MethodPost, "/report", report, true, &answer)
	return answer, err
}

// HostVMEnrolment is the cloud-init user data a machine's host VM boots with: it installs the host
// agent with a fresh enrolment token for the VM's host.
type HostVMEnrolment struct {
	HostID   string `json:"host_id"`
	UserData string `json:"user_data"`
}

// HostVMEnrolment mints the host VM's enrolment (a machine's agent only), for a new VM or a
// recreated one.
func (c *Client) HostVMEnrolment(ctx context.Context) (HostVMEnrolment, error) {
	var enrolment HostVMEnrolment
	err := c.do(ctx, http.MethodPost, "/host_vm/enrolment", map[string]string{}, true, &enrolment)
	return enrolment, err
}

func (c *Client) do(ctx context.Context, method, path string, body any, authorized bool, answer any) error {
	var reader io.Reader
	if body != nil {
		encoded, err := json.Marshal(body)
		if err != nil {
			return err
		}
		reader = bytes.NewReader(encoded)
	}
	request, err := http.NewRequestWithContext(ctx, method, c.BaseURL+path, reader)
	if err != nil {
		return err
	}
	if body != nil {
		request.Header.Set("Content-Type", "application/json")
	}
	if authorized {
		request.Header.Set("Authorization", "Bearer "+c.Credential)
	}
	response, err := c.HTTP.Do(request)
	if err != nil {
		return err
	}
	defer response.Body.Close()
	data, err := io.ReadAll(io.LimitReader(response.Body, 16<<20))
	if err != nil {
		return err
	}
	if response.StatusCode == http.StatusUnauthorized {
		return fmt.Errorf("%w: %s", ErrUnauthorized, refusal(data))
	}
	if response.StatusCode/100 != 2 {
		return fmt.Errorf("%s %s: %d %s", method, strings.SplitN(path, "?", 2)[0], response.StatusCode, refusal(data))
	}
	if answer == nil {
		return nil
	}
	return json.Unmarshal(data, answer)
}

// refusal is the channel's error code and message, or the body as it came.
func refusal(data []byte) string {
	var answer struct {
		Error struct {
			Code    string `json:"code"`
			Message string `json:"message"`
		} `json:"error"`
	}
	if json.Unmarshal(data, &answer) == nil && answer.Error.Code != "" {
		return answer.Error.Code + ": " + answer.Error.Message
	}
	return strings.TrimSpace(string(data))
}
