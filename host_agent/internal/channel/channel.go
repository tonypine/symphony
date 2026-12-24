// Package channel is the agent's side of Symphony's agent channel (/agent/*): enrolment with the
// cloud-init token, or a machine's pairing with the code a person typed on its setup page, then the
// manifest, the secrets, the reports and the runner release, each with the agent's credential as a
// bearer token.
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
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/capacity"
	"github.com/tonypine/symphony/host_agent/internal/download"
	"github.com/tonypine/symphony/host_agent/internal/hostvm"
	"github.com/tonypine/symphony/host_agent/internal/manifest"
	"github.com/tonypine/symphony/host_agent/internal/sandbox"
)

// ErrUnauthorized is Symphony refusing the credential or the token: retrying will not help.
var ErrUnauthorized = errors.New("symphony refused the agent's credential")

// RefusedError is Symphony answering a request with a refusal: its HTTP status, and the channel's
// error code and message for a person. Any other error is Symphony not answering at all. A 401
// is ErrUnauthorized.
type RefusedError struct {
	Method  string
	Path    string
	Status  int
	Code    string
	Message string
	Body    string
}

func (e *RefusedError) Error() string {
	text := e.Body
	if e.Code != "" {
		text = e.Code + ": " + e.Message
	}
	if e.Status == http.StatusUnauthorized {
		return ErrUnauthorized.Error() + ": " + text
	}
	return fmt.Sprintf("%s %s: %d %s", e.Method, e.Path, e.Status, text)
}

// Unwrap makes a 401 ErrUnauthorized.
func (e *RefusedError) Unwrap() error {
	if e.Status == http.StatusUnauthorized {
		return ErrUnauthorized
	}
	return nil
}

// Client talks to one Symphony's agent channel, rooted at BaseURL (".../agent"), which Move
// changes when Symphony's address moves (agent.address).
type Client struct {
	BaseURL    string
	baseMu     sync.RWMutex
	Credential string
	HTTP       *http.Client
	// RunnerStall is how long a runner download may go without a byte before it is cancelled
	// (download.StallTimeout when zero): a stream that stalls is cancelled, so the run.start
	// waiting on it is declined rather than hold the host's commands.
	RunnerStall time.Duration
	// SessionSilentAfter is how long a session's input may bring nothing before it is broken off (30 seconds when
	// zero): Symphony writes to it every 10 seconds, so a silent one is a dead connection.
	SessionSilentAfter time.Duration
}

// New is a client of the channel at baseURL, with a timeout on every request.
func New(baseURL, credential string) *Client {
	return &Client{
		BaseURL:    strings.TrimRight(baseURL, "/"),
		Credential: credential,
		HTTP:       &http.Client{Timeout: 30 * time.Second},
	}
}

// Move roots the client at baseURL: every request from now on goes there.
func (c *Client) Move(baseURL string) {
	c.baseMu.Lock()
	defer c.baseMu.Unlock()
	c.BaseURL = strings.TrimRight(baseURL, "/")
}

func (c *Client) base() string {
	c.baseMu.RLock()
	defer c.baseMu.RUnlock()
	return c.BaseURL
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

// Settings are what a machine gives its host VM: cores, memory and disk in GB.
type Settings struct {
	CPUCores int `json:"cpu_cores"`
	MemoryGB int `json:"memory_gb"`
	DiskGB   int `json:"disk_gb"`
}

// Limit is the least and the most a setting may be on the machine.
type Limit struct {
	Min int `json:"min"`
	Max int `json:"max"`
}

// VMSettings is what Symphony keeps of the host VM's settings: the ones the VM has (nil before it is
// made), a change waiting or being applied (nil for none) or its failure, what each may be on this
// machine (cpu_cores, memory_gb, disk_gb) and what a new VM is offered.
type VMSettings struct {
	Current   *Settings        `json:"current"`
	Wanted    *Settings        `json:"wanted"`
	Failed    string           `json:"failed"`
	Limits    map[string]Limit `json:"limits"`
	Suggested Settings         `json:"suggested"`
}

// MachineFacts are what a machine says of itself when it pairs: its name, its agent's version, and
// the cores, memory and free disk its host VM's settings are chosen within.
type MachineFacts struct {
	Name         string  `json:"name"`
	AgentVersion string  `json:"agent_version"`
	CPUCores     int     `json:"cpu_cores"`
	MemoryGB     float64 `json:"memory_gb"`
	DiskFreeGB   float64 `json:"disk_free_gb"`
}

// Pairing is what a pairing code trades for: the machine Symphony made, the agent's credential and
// the host VM's settings as they start.
type Pairing struct {
	HostID     string      `json:"host_id"`
	Credential string      `json:"agent_credential"`
	VMSettings *VMSettings `json:"vm_settings"`
}

// Pair trades the pairing code a person typed on the machine's setup page for the machine and its
// credential, once. The code goes in the body, never in the URL.
func (c *Client) Pair(ctx context.Context, code string, facts MachineFacts) (Pairing, error) {
	var pairing Pairing
	body := struct {
		Code string `json:"code"`
		MachineFacts
	}{code, facts}
	err := c.do(ctx, http.MethodPost, "/pairing", body, false, &pairing)
	return pairing, err
}

// ChangeVMSettings asks Symphony to give the machine's host VM hostID settings (a machine's agent only), as a person
// on the machine's page did: Symphony keeps them and applies them once the VM has no run. An empty hostID is the first
// VM, whose host is not made yet.
func (c *Client) ChangeVMSettings(ctx context.Context, hostID string, settings Settings) (VMSettings, error) {
	var answer struct {
		VMSettings VMSettings `json:"vm_settings"`
	}
	body := struct {
		HostID string `json:"host_id,omitempty"`
		Settings
	}{hostID, settings}
	err := c.do(ctx, http.MethodPut, "/vm_settings", body, true, &answer)
	return answer.VMSettings, err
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

// ImagePullCredential is the registry login run runID's image pull needs, which Symphony hands
// over for a run placed on this host only (GET /agent/image_pull_credential). It is used for that
// pull and never kept.
func (c *Client) ImagePullCredential(ctx context.Context, runID string) (sandbox.RegistryCredential, error) {
	var credential sandbox.RegistryCredential
	query := url.Values{"run_id": {runID}}
	err := c.do(ctx, http.MethodGet, "/image_pull_credential?"+query.Encode(), nil, true, &credential)
	return credential, err
}

// GitHubRunnerConfiguration is what the runner id starts with, made for this call: it works once, and a second call undoes the
// first (GET /agent/github_runners/:id/configuration).
func (c *Client) GitHubRunnerConfiguration(ctx context.Context, id string) (string, error) {
	var answer struct {
		Configuration string `json:"configuration"`
	}
	err := c.do(ctx, http.MethodGet, "/github_runners/"+url.PathEscape(id)+"/configuration", nil, true, &answer)
	return answer.Configuration, err
}

// RefuseImagePullCredential tells Symphony the registry refused the image pull credential set at
// setAt, for run runID's pull (POST /agent/image_pull_credential/refused): Symphony stops handing
// it out and holds the runs that need a pull until a person replaces it.
func (c *Client) RefuseImagePullCredential(ctx context.Context, runID, setAt string) error {
	return c.do(ctx, http.MethodPost, "/image_pull_credential/refused", map[string]string{"run_id": runID, "set_at": setAt}, true, nil)
}

// DeployPullCredential is the registry login deploy deployID's images need, which Symphony hands over for a
// deploy of this host that is going on only. It is used for those pulls and never kept.
func (c *Client) DeployPullCredential(ctx context.Context, deployID string) (sandbox.RegistryCredential, error) {
	var credential sandbox.RegistryCredential
	query := url.Values{"deploy_id": {deployID}}
	err := c.do(ctx, http.MethodGet, "/image_pull_credential?"+query.Encode(), nil, true, &credential)
	return credential, err
}

// RefuseDeployPullCredential is RefuseImagePullCredential for deploy deployID's pull.
func (c *Client) RefuseDeployPullCredential(ctx context.Context, deployID, setAt string) error {
	return c.do(ctx, http.MethodPost, "/image_pull_credential/refused", map[string]string{"deploy_id": deployID, "set_at": setAt}, true, nil)
}

// HostReading is the answer to a reading Symphony asked of the host (host.read_projects,
// host.read_passwords): the projects' facts or the passwords by service, or why neither.
type HostReading struct {
	Projects  []manifest.ProjectFacts `json:"projects,omitempty"`
	Passwords map[string]string       `json:"passwords,omitempty"`
	Error     string                  `json:"error,omitempty"`
}

// AnswerReading gives Symphony the reading requestID.
func (c *Client) AnswerReading(ctx context.Context, requestID string, reading HostReading) error {
	return c.do(ctx, http.MethodPost, "/readings/"+url.PathEscape(requestID), reading, true, nil)
}

// HostCommandInput is the next of a host command's standard input: Data from the offset asked for
// (none when there was none in time) and whether its end comes right after it.
type HostCommandInput struct {
	Data []byte `json:"data"`
	End  bool   `json:"end"`
}

// HostCommandOutput is one piece of a host command's output: its number, from 1, and its stream
// ("stdout" or "stderr").
type HostCommandOutput struct {
	Number int64  `json:"number"`
	Stream string `json:"stream"`
	Data   []byte `json:"data"`
}

// ClaimHostCommand takes the command of session sessionID to run, once: the same claim is taken again
// (an answer that was lost), another is refused (409).
func (c *Client) ClaimHostCommand(ctx context.Context, sessionID, claim string) error {
	return c.do(ctx, http.MethodPost, hostCommandPath(sessionID, "claim"), map[string]string{"claim": claim}, true, nil)
}

// HostCommandInput is the command's standard input from offset, waited for a few seconds. Asking from
// an offset says all before it was taken.
func (c *Client) HostCommandInput(ctx context.Context, sessionID string, offset int64) (HostCommandInput, error) {
	var input HostCommandInput
	err := c.do(ctx, http.MethodGet, hostCommandPath(sessionID, "input")+"?offset="+strconv.FormatInt(offset, 10), nil, true, &input)
	return input, err
}

// SendHostCommandOutput gives Symphony one piece of the command's output; 503 while it has no room for it.
func (c *Client) SendHostCommandOutput(ctx context.Context, sessionID string, output HostCommandOutput) error {
	return c.do(ctx, http.MethodPost, hostCommandPath(sessionID, "output"), output, true, nil)
}

// HostCommandStopAsked is whether the command must end, waited for a few seconds.
func (c *Client) HostCommandStopAsked(ctx context.Context, sessionID string) (bool, error) {
	var answer struct {
		Stop bool `json:"stop"`
	}
	err := c.do(ctx, http.MethodGet, hostCommandPath(sessionID, "stop"), nil, true, &answer)
	return answer.Stop, err
}

// EndHostCommand tells Symphony the command ended, and why when it did not end by itself.
func (c *Client) EndHostCommand(ctx context.Context, sessionID string, exitStatus int, cause string) error {
	body := struct {
		ExitStatus int    `json:"exit_status"`
		Cause      string `json:"cause,omitempty"`
	}{exitStatus, cause}
	return c.do(ctx, http.MethodPost, hostCommandPath(sessionID, "end"), body, true, nil)
}

func hostCommandPath(sessionID, part string) string {
	return "/host_commands/" + url.PathEscape(sessionID) + "/" + part
}

// SessionSize is a live session's window: its columns and rows.
type SessionSize struct {
	Cols int `json:"cols"`
	Rows int `json:"rows"`
}

// SessionInput is one frame of what a person sends a live session (vmsession): what is typed, the window's size,
// taking or giving back the desktop, a pointer or key event while it is held, or the session's end.
type SessionInput struct {
	Input   []byte       `json:"input,omitempty"`
	Size    *SessionSize `json:"size,omitempty"`
	Control string       `json:"control,omitempty"`
	// View is what the window shows: the whole desktop ("desktop", the default) or the front app's window ("app").
	View  string          `json:"view,omitempty"`
	Event json.RawMessage `json:"event,omitempty"`
	End   bool            `json:"end,omitempty"`
}

// SessionDesktop is the desktop's state a Watch window shows: whether a person holds it, and whether a run waits
// for it meanwhile.
type SessionDesktop struct {
	RunWaiting bool `json:"run_waiting"`
	Controlled bool `json:"controlled"`
	// Refusal is why the person does not hold control: it was not given when asked, or it stopped. Symphony takes
	// it as control let go.
	Refusal string `json:"refusal,omitempty"`
	// Notice is a note for the person that changes nothing about who holds the desktop.
	Notice string `json:"notice,omitempty"`
}

// SessionOutput is one frame a live session puts out: what the shell printed, a picture of the desktop (JPEG),
// the desktop's state, or the session's end with its exit status and why.
type SessionOutput struct {
	Output  []byte          `json:"output,omitempty"`
	Picture []byte          `json:"picture,omitempty"`
	Desktop *SessionDesktop `json:"desktop,omitempty"`
	Exit    *int            `json:"exit,omitempty"`
	Cause   string          `json:"cause,omitempty"`
}

// SessionInputStream reads a live session's frames from Symphony, one at a time, as they come. One that brings
// nothing for silentAfter is broken off: Next answers why.
type SessionInputStream struct {
	body        io.ReadCloser
	decoder     *json.Decoder
	silentAfter time.Duration
	silence     *time.Timer
	silent      atomic.Bool
}

// Next is the next frame; io.EOF once Symphony ended the stream. An empty frame is Symphony saying the stream lives.
func (s *SessionInputStream) Next() (SessionInput, error) {
	var frame SessionInput
	err := s.decoder.Decode(&frame)
	if err == nil {
		// A frame read whole is the person's, even one read as the silence was called: the next read answers it.
		if s.silence.Stop() {
			s.silence.Reset(s.silentAfter)
		}
		return frame, nil
	}
	if s.silent.Load() {
		return frame, fmt.Errorf("Symphony sent nothing on the session's input for %s: its connection is taken as lost", s.silentAfter)
	}
	return frame, err
}

// Close ends the stream.
func (s *SessionInputStream) Close() error {
	s.silence.Stop()
	return s.body.Close()
}

// SessionInput opens the session's input: one long request whose answer is the frames the person sends, the
// window's size first, kept open for as long as the session is. It is the session's own connection, never the
// command stream's.
func (c *Client) SessionInput(ctx context.Context, sessionID string) (*SessionInputStream, error) {
	request, err := http.NewRequestWithContext(ctx, http.MethodGet, c.base()+sessionPath(sessionID, "input"), nil)
	if err != nil {
		return nil, err
	}
	request.Header.Set("Authorization", "Bearer "+c.Credential)
	// No timeout on the whole answer: it lasts the session. Symphony writes to it every 10 seconds.
	client := &http.Client{Transport: c.HTTP.Transport, CheckRedirect: c.HTTP.CheckRedirect, Jar: c.HTTP.Jar}
	response, err := client.Do(request)
	if err != nil {
		return nil, err
	}
	if response.StatusCode/100 != 2 {
		defer response.Body.Close()
		data, _ := io.ReadAll(io.LimitReader(response.Body, 64<<10))
		return nil, refusal(http.MethodGet, sessionPath(sessionID, "input"), response.StatusCode, data)
	}
	stream := &SessionInputStream{body: response.Body, decoder: json.NewDecoder(response.Body), silentAfter: c.SessionSilentAfter}
	if stream.silentAfter <= 0 {
		stream.silentAfter = 30 * time.Second
	}
	stream.silence = time.AfterFunc(stream.silentAfter, func() {
		stream.silent.Store(true)
		_ = response.Body.Close()
	})
	return stream, nil
}

// SendSessionOutput gives Symphony the frames the session put out since the last send.
func (c *Client) SendSessionOutput(ctx context.Context, sessionID string, frames []SessionOutput) error {
	body := struct {
		Frames []SessionOutput `json:"frames"`
	}{frames}
	return c.do(ctx, http.MethodPost, sessionPath(sessionID, "output"), body, true, nil)
}

func sessionPath(sessionID, part string) string {
	return "/sessions/" + url.PathEscape(sessionID) + "/" + part
}

// CopyPiece is one piece of a site's data on its way to another host: its number in the copy, from 1, the service it is
// of and, with End, the SHA-256 (lowercase hex) of all that service's bytes, after which the next service's come.
type CopyPiece struct {
	Number  int64  `json:"number"`
	Service string `json:"service"`
	Data    []byte `json:"data"`
	End     bool   `json:"end,omitempty"`
	SHA256  string `json:"sha256,omitempty"`
}

// CopyResult is how a copy went on one of its two hosts: what it read or wrote of each service, or why it failed.
type CopyResult struct {
	Services map[string]CopiedService `json:"services,omitempty"`
	Error    string                   `json:"error,omitempty"`
}

// CopiedService is one service's data as a host read or wrote it. Counts are the rows of each table, or the keys that
// do not expire of each Redis database.
type CopiedService struct {
	SHA256 string           `json:"sha256"`
	Bytes  int64            `json:"bytes"`
	Counts map[string]int64 `json:"counts"`
}

// SendCopyPiece gives Symphony one piece of the copy copyID; 503 while it has no room for it.
func (c *Client) SendCopyPiece(ctx context.Context, copyID string, piece CopyPiece) error {
	return c.do(ctx, http.MethodPost, copyPath(copyID, "pieces"), piece, true, nil)
}

// CopyPiece is the piece number of the copy copyID, waited for a few seconds, nil when it was not there in time.
// Asking for it says those before it were taken.
func (c *Client) CopyPiece(ctx context.Context, copyID string, number int64) (*CopyPiece, error) {
	var answer struct {
		Piece *CopyPiece `json:"piece"`
	}
	err := c.do(ctx, http.MethodGet, copyPath(copyID, "pieces")+"/"+strconv.FormatInt(number, 10), nil, true, &answer)
	return answer.Piece, err
}

// KeepCopy says this host goes on with the copy copyID. It is refused once the copy failed elsewhere.
func (c *Client) KeepCopy(ctx context.Context, copyID string) error {
	return c.do(ctx, http.MethodPost, copyPath(copyID, "alive"), nil, true, nil)
}

// EndCopy tells Symphony how the copy copyID went on this host.
func (c *Client) EndCopy(ctx context.Context, copyID string, result CopyResult) error {
	return c.do(ctx, http.MethodPost, copyPath(copyID, "end"), result, true, nil)
}

func copyPath(copyID, part string) string {
	return "/data_copies/" + url.PathEscape(copyID) + "/" + part
}

// Runner writes the tarball of the runner release of tree for platform (linux-amd64, linux-arm64,
// darwin-arm64) to out, as Symphony serves it (GET /agent/runner/<tree>/<platform>). A release is
// tens of megabytes, past the client's timeout: the download is bounded by ctx and by its progress,
// cancelled once no byte came for RunnerStall (download.Guarded).
func (c *Client) Runner(ctx context.Context, tree, platform string, out io.Writer) error {
	return c.stream(ctx, c.base()+"/runner/"+url.PathEscape(tree)+"/"+url.PathEscape(platform), "the runner download", out)
}

// AgentBinary writes the agent's binary for arch (amd64, arm64, windows-amd64: as Symphony serves
// it, GET /agent/binary/<arch>) to out, bounded as Runner's download is.
func (c *Client) AgentBinary(ctx context.Context, arch string, out io.Writer) error {
	return c.stream(ctx, c.base()+"/binary/"+url.PathEscape(arch), "the agent's download", out)
}

// WindowsInstaller writes the Windows installer to out, as Symphony's onboarding page serves it beside the
// agent channel (GET /join/windows/installer.exe), bounded as Runner's download is.
func (c *Client) WindowsInstaller(ctx context.Context, out io.Writer) error {
	return c.stream(ctx, strings.TrimSuffix(c.base(), "/agent")+"/join/windows/installer.exe", "the installer's download", out)
}

// stream writes what GET address answers to out: bounded by ctx and by its progress, cancelled once no
// byte came for RunnerStall (download.Guarded).
func (c *Client) stream(ctx context.Context, address, what string, out io.Writer) error {
	return download.Guarded(ctx, c.RunnerStall, what, func(ctx context.Context, moved func()) error {
		request, err := http.NewRequestWithContext(ctx, http.MethodGet, address, nil)
		if err != nil {
			return err
		}
		request.Header.Set("Authorization", "Bearer "+c.Credential)
		client := &http.Client{Transport: c.HTTP.Transport, CheckRedirect: c.HTTP.CheckRedirect, Jar: c.HTTP.Jar}
		response, err := client.Do(request)
		if err != nil {
			return err
		}
		defer response.Body.Close()
		if response.StatusCode/100 != 2 {
			data, _ := io.ReadAll(io.LimitReader(response.Body, 64<<10))
			return refusal(http.MethodGet, strings.TrimPrefix(address, c.base()), response.StatusCode, data)
		}
		_, err = io.Copy(out, download.Progress{Reader: response.Body, Moved: moved})
		return err
	})
}

// ReportAnswer is Symphony's answer to a report. A machine's carries what Symphony knows of its
// first host VM (nil before the VM's host is made) and its settings, and of every one it has (none from a Symphony
// that knows one for each machine).
type ReportAnswer struct {
	HostVM     *HostVMSummary `json:"host_vm"`
	HostVMs    []HostVMAnswer `json:"host_vms"`
	VMSettings *VMSettings    `json:"vm_settings"`
	// ClaudeCode is the Claude Code Symphony pins, for the platform the host reported: the host
	// fetches it ahead of its runs. Nil when the host reported no platform Symphony pins one for.
	ClaudeCode *ClaudeCodePin `json:"claude_code"`
	// VMLimits are the limits a person set on the host's work; nil while nobody did, and from a Symphony before them.
	VMLimits *capacity.Limits `json:"vm_limits"`
	// InstallerSHA256 is the digest of the installer Symphony serves, without the address after it, which a
	// Windows machine keeps to uninstall with; empty for any other and from a Symphony that has none.
	InstallerSHA256 string `json:"installer_sha256"`
	// JobVM is what a Mac's machine gives its job VM (package jobvm); nil from a Symphony that says nothing of it, and to
	// any other agent.
	JobVM *JobVMSettings `json:"job_vm"`
	// JobVMKeep are the repositories whose job VM a Mac's machine keeps while none of its runners is left (jobvm.Keep):
	// those with a runner Symphony has not ended on it, or macOS jobs queued or running. nil from a Symphony that says
	// nothing of it; an empty list keeps none.
	JobVMKeep []string `json:"job_vm_keep"`
	// TicketVM is what a Mac's machine makes its ticket VMs with; nil from a Symphony that says nothing of it, and to any
	// other agent.
	TicketVM *TicketVMSettings `json:"ticket_vm"`
	// FirstVMDeleted: a person deleted the machine's first VM, which is never made again.
	FirstVMDeleted bool `json:"first_vm_deleted"`
}

// TicketVMSettings are the cores and the memory a Mac's ticket VM is made with.
type TicketVMSettings struct {
	CPU      int `json:"cpu"`
	MemoryMB int `json:"memory_mb"`
}

// JobVMSettings are a Mac's job VM's cores, memory, the runners it runs at once and its cache disk's size; zero for any
// left out.
type JobVMSettings struct {
	CPU      int `json:"cpu"`
	MemoryMB int `json:"memory_mb"`
	Slots    int `json:"slots"`
	CacheGB  int `json:"cache_gb"`
}

// ClaudeCodePin is a Claude Code version, the platform it is for and its binary's SHA-256.
type ClaudeCodePin struct {
	Version  string `json:"version"`
	Platform string `json:"platform"`
	SHA256   string `json:"sha256"`
}

// HostVMSummary is the machine's host VM as Symphony sees it: its host, its status beside its
// heartbeat ("Restarting host", "Recreating host"; empty when none), when its agent last reported
// and the run slots it holds, and what a recreate would erase.
type HostVMSummary struct {
	HostID         string `json:"host_id"`
	Name           string `json:"name"`
	Status         string `json:"status"`
	LastReportedAt string `json:"last_reported_at"`
	SlotsUsed      int    `json:"slots_used"`
	// Recreate is what a recreate, or the VM's removal, erases; nil from a Symphony that does not say.
	Recreate *Erasure `json:"recreate"`
}

// HostVMAnswer is one of the machine's VMs in host_vms: what Symphony knows of it, its settings, and its fixed address on
// the machine; empty for the first one's and where the machine gives none.
type HostVMAnswer struct {
	HostVMSummary
	Address    string      `json:"address"`
	VMSettings *VMSettings `json:"vm_settings"`
	// Deleting: a person deletes the VM for good: it is not made, and its deletion comes as vm.delete.
	Deleting bool `json:"deleting"`
}

// What a VM holds (Erasure.Holds).
const (
	HoldsNothing   = "nothing"
	HoldsSomething = "something"
	HoldsUnknown   = "unknown"
)

// Erasure is what erasing the host VM deletes, in Symphony's words: the question, and what it holds.
type Erasure struct {
	Holds   string `json:"holds"`
	Title   string `json:"title"`
	Message string `json:"message"`
}

// Report sends one pass's report.
func (c *Client) Report(ctx context.Context, report manifest.Report) (ReportAnswer, error) {
	var answer ReportAnswer
	err := c.do(ctx, http.MethodPost, "/report", report, true, &answer)
	return answer, err
}

// HostVMEnrolment is the user data a machine's host VM is provisioned with (cloud-init for a Linux
// VM, a shell script for a macOS one): it installs the host agent with a fresh enrolment token for
// the VM's host.
type HostVMEnrolment struct {
	HostID   string `json:"host_id"`
	UserData string `json:"user_data"`
	// SetUp installs what every VM of the platform has, before UserData; empty from a Symphony that has none.
	SetUp string `json:"set_up"`
	// Allowed says Symphony looked at what the VM holds: an older one answers any ask.
	Allowed bool `json:"allowed"`
}

// Provisioning is what the VM is made with.
func (e HostVMEnrolment) Provisioning() hostvm.Provisioning {
	return hostvm.Provisioning{SetUp: e.SetUp, Identity: e.UserData}
}

// ErrNoYes is an answer of a Symphony that does not say whether the VM may be erased.
var ErrNoYes = errors.New("the host VM is kept: this Symphony can't say whether it may be erased")

// What a machine is about to do when it asks for its host VM's enrolment (Making.What).
const (
	// MakingNew: there is no VM and no disk of one.
	MakingNew = "create"
	// MakingOver: there is one whose making never ended, which the new one replaces.
	MakingOver = "replace"
	// MakingAgain: the VM is erased and made again, as the step Symphony sent says.
	MakingAgain = "recreate"
)

// Making is what a machine is about to do to a host VM, for MakingAgain the step it carries out, and which VM: its name on
// the machine, and its host when the machine knows it.
type Making struct{ What, StepID, HostID, Name string }

// HostVMEnrolment mints the host VM's enrolment (a machine's agent only), for a VM that runs platform
// (hostvm.PlatformLinux: cloud-init; hostvm.PlatformMacOS: a provisioning script). It is also Symphony's yes
// to erase the VM there is, so it is asked right before: KeepsHostVM reads its no, and an answer that is neither
// is ErrNoYes.
func (c *Client) HostVMEnrolment(ctx context.Context, platform string, making Making) (HostVMEnrolment, error) {
	var enrolment HostVMEnrolment
	body := map[string]string{"platform": platform, "making": making.What}
	if making.StepID != "" {
		body["step_id"] = making.StepID
	}
	if making.HostID != "" {
		body["host_id"] = making.HostID
	}
	if making.Name != "" {
		body["name"] = making.Name
	}
	if err := c.do(ctx, http.MethodPost, "/host_vm/enrolment", body, true, &enrolment); err != nil {
		return enrolment, err
	}
	if making.What != MakingNew && !enrolment.Allowed {
		return enrolment, ErrNoYes
	}
	return enrolment, nil
}

// KeepsHostVM is why Symphony has the machine keep its host VM when err is that answer; empty when not.
func KeepsHostVM(err error) string {
	var refused *RefusedError
	if errors.As(err, &refused) && refused.Code == "keep_host_vm" {
		return refused.Message
	}
	return ""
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
	request, err := http.NewRequestWithContext(ctx, method, c.base()+path, reader)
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
	if response.StatusCode/100 != 2 {
		return refusal(method, strings.SplitN(path, "?", 2)[0], response.StatusCode, data)
	}
	if answer == nil {
		return nil
	}
	return json.Unmarshal(data, answer)
}

// refusal is the channel's error code and message, or the body as it came.
func refusal(method, path string, status int, data []byte) *RefusedError {
	var answer struct {
		Error struct {
			Code    string `json:"code"`
			Message string `json:"message"`
		} `json:"error"`
	}
	refused := &RefusedError{Method: method, Path: path, Status: status, Body: strings.TrimSpace(string(data))}
	if json.Unmarshal(data, &answer) == nil && answer.Error.Code != "" {
		refused.Code, refused.Message = answer.Error.Code, answer.Error.Message
	}
	return refused
}
