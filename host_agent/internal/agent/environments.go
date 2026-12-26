package agent

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net/url"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/apply"
	"github.com/tonypine/symphony/host_agent/internal/capacity"
	"github.com/tonypine/symphony/host_agent/internal/channel"
	"github.com/tonypine/symphony/host_agent/internal/commands"
	"github.com/tonypine/symphony/host_agent/internal/machine"
	"github.com/tonypine/symphony/host_agent/internal/manifest"
	"github.com/tonypine/symphony/host_agent/internal/sandbox"
	dockersandbox "github.com/tonypine/symphony/host_agent/internal/sandbox/docker"
)

// The command stream's types of the host's environments: what the host must run changed, and Symphony's
// two readings of projects a person started, the second with the passwords its adoption takes over.
const (
	commandEnvironmentsChanged = "environments.changed"
	commandReadProjects        = "host.read_projects"
	commandReadPasswords       = "host.read_passwords"
)

// readingWithin bounds one reading.
const readingWithin = 30 * time.Second

// adopted is what became of the projects Symphony took over and how the data of the sites that move is, as the last
// pass left them.
type adopted struct {
	mu       sync.Mutex
	reports  []manifest.AdoptedReport
	siteData []manifest.SiteDataReport
}

func (a *Agent) newDeployer() *apply.Deployer {
	return &apply.Deployer{
		Applier: a.applier, Dir: filepath.Join(a.StateDir, "deploys"), Pull: a.pullForDeploy,
		Retry: symphonyDidNotAnswer, Changed: a.askReport, Log: a.Log,
	}
}

// converge brings the host to m: what it removes goes, then come the images it asks for ahead, its networks, the
// projects Symphony took over, its own projects, its deploys and their undos. A removal that fails stops nothing. A
// project taken over that could not be kept stops what comes after it but the deploys already started: the connector
// must not take traffic for a site it can't reach. One of its own that could not be kept stops only the deploy whose
// data it is (apply.BlockingDeploy).
func (a *Agent) converge(ctx context.Context, m manifest.Manifest, changed bool) error {
	a.converging.Lock()
	defer a.converging.Unlock()
	a.remove(ctx, m)
	applier := a.applier
	for _, removal := range m.Removals {
		// What is left of one that failed is its own to take away.
		applier.Keep = append(applier.Keep, removal.Projects...)
	}
	if m.Deploys == nil {
		// A Symphony from before deploys: it has no word for what serves a site, so nothing is taken away.
		present, err := applier.Projects()
		if err != nil {
			return err
		}
		applier.Keep = present
		return applier.Apply(ctx, m, changed)
	}
	// A site saves again before its idle services start, and stops saving once they stopped.
	again, rest := splitWritable(m.SiteData)
	siteData := applier.SiteData(ctx, again, nil)
	defer func() { a.keepSiteData(append(siteData, applier.SiteData(ctx, rest, m.Deploys)...)) }()
	var reports []manifest.AdoptedReport
	err := applier.EnsureNetworks(ctx, m.Networks)
	if err == nil {
		reports = applier.Adopt(ctx, m.Adopted)
		a.adopted.mu.Lock()
		a.adopted.reports = reports
		a.adopted.mu.Unlock()
		for i, report := range reports {
			if report.State == manifest.AdoptedFailed && !m.Adopted[i].Remove {
				err = fmt.Errorf("%s: %s", report.Project, report.Error)
			}
			if err == nil {
				err = a.unreachable(m, m.Adopted[i], report)
			}
		}
	}
	// An image pulled ahead that is refused is said, and keeps nothing else from being done.
	ahead := applier.PullAhead(ctx, m.PullAhead)
	if err == nil {
		err = applier.Apply(ctx, m, changed)
	}
	err = errors.Join(err, a.deployer.Converge(ctx, m.Deploys, changed, err), ahead)
	a.undo(ctx, m, reports)
	return err
}

// restoreVolumes mounts the volumes with a size limit again after the host's restart, and starts what waits for them:
// beside the passes, which need Symphony's answer, and again every Interval until all of them are.
func (a *Agent) restoreVolumes(ctx context.Context) {
	told := ""
	for {
		a.converging.Lock()
		err := a.applier.RestoreVolumes(ctx)
		a.converging.Unlock()
		if err == nil || ctx.Err() != nil {
			return
		}
		if err.Error() != told {
			told = err.Error()
			a.Log.Printf("the volumes at the agent's start: %v", err)
		}
		select {
		case <-ctx.Done():
			return
		case <-time.After(a.Interval):
		}
	}
}

func splitWritable(all []manifest.SiteData) (writable, others []manifest.SiteData) {
	for _, data := range all {
		if data.State == manifest.SiteDataWritable {
			writable = append(writable, data)
		} else {
			others = append(others, data)
		}
	}
	return writable, others
}

func (a *Agent) keepSiteData(reports []manifest.SiteDataReport) {
	a.adopted.mu.Lock()
	defer a.adopted.mu.Unlock()
	a.adopted.siteData = reports
}

// unreachable is why the connector must not start beside a project taken over: it could not reach it by the name
// its address has, and would answer a share of the requests with errors. One that runs already stays, and so does
// what comes after it: a deploy then replaces the project.
func (a *Agent) unreachable(m manifest.Manifest, project manifest.Adopted, report manifest.AdoptedReport) error {
	present, err := a.applier.Projects()
	if err != nil {
		return err
	}
	for _, join := range project.Joins {
		starts := slices.ContainsFunc(m.Projects, func(own manifest.Project) bool { return own.Name == join.Network })
		has, read := report.Aliases[join.Alias]
		if starts && read && !has && !slices.Contains(present, join.Network) {
			return fmt.Errorf("%s: %s is on the network %s without the alias %s", project.Project, join.Service, join.Network, join.Alias)
		}
	}
	return nil
}

// spares is why an update is declined, nil when it may come. A host with projects takes it once its manifest
// says it knows deploys, or has a shape this agent can't read, which is a newer Symphony's. One that did not come,
// as while Symphony starts, may be anyone's: Symphony sends the update again. A Symphony from before deploys serves an agent from
// before them too, which takes down every project its manifest does not name, a live site and its connector first.
func (a *Agent) spares(ctx context.Context) error {
	if a.EnvironmentsOff {
		return nil
	}
	present, err := a.applier.Projects()
	if err != nil || len(present) == 0 {
		return err
	}
	m, err := a.client.Manifest(ctx)
	var shape *json.UnmarshalTypeError
	if errors.As(err, &shape) {
		return nil
	}
	if err != nil {
		return fmt.Errorf("whether this Symphony knows deploys could not be read: %w", err)
	}
	if m.Deploys != nil {
		return nil
	}
	for _, project := range m.Projects {
		present = slices.DeleteFunc(present, func(name string) bool { return name == project.Name })
	}
	if len(present) > 0 {
		return fmt.Errorf("this Symphony is from before deploys, and the agent it serves would take down %s", strings.Join(present, ", "))
	}
	return nil
}

// services are those whose health the host reports, by project: its own projects', the ones it keeps of a
// project taken over and the started deploys'. A deploy on its way says its own state.
func (a *Agent) services(m manifest.Manifest) map[string][]string {
	services := map[string][]string{}
	for _, project := range m.Projects {
		services[project.Name] = project.Services
	}
	for _, project := range m.Adopted {
		if !project.Remove && len(project.Services) > 0 {
			services[project.Project] = project.Services
		}
	}
	started := map[string]bool{}
	for _, report := range a.deployer.Reported() {
		started[report.ID] = report.State == manifest.DeployStarted
	}
	for _, deploy := range m.Deploys {
		if started[deploy.ID] {
			services[deploy.Project.Name] = apply.Awake(deploy)
		}
	}
	return services
}

// markPaused says paused, not stopped, of the services m has idle.
func (a *Agent) markPaused(m manifest.Manifest, services map[string]string) {
	for _, deploy := range m.Deploys {
		for _, idle := range deploy.Idle {
			if at := deploy.Project.Name + "/" + idle; services[at] == apply.Stopped {
				services[at] = apply.Paused
			}
		}
	}
}

// putDeploys adds to report where the host's deploys and the projects taken over stand.
func (a *Agent) putDeploys(report *manifest.Report) {
	if a.EnvironmentsOff || a.deployer == nil {
		return
	}
	report.CarriesDeploys, report.Deploys = true, a.deployer.Reported()
	a.adopted.mu.Lock()
	report.Adopted = a.adopted.reports
	report.MovesSites, report.SiteData = true, a.adopted.siteData
	a.adopted.mu.Unlock()
	if a.VM == nil {
		report.FileStorage = apply.ReadFileStorageReadiness()
	}
	a.putLeaving(report)
}

// slots are the host's for runs: the limits a person set on the host say them outright; else what its environments may
// use is taken off its memory first, and none is left on a host whose memory is promised to them, as Symphony computes
// it too.
func (a *Agent) slots(figures machine.Figures) int {
	if a.runs != nil {
		if limits := a.runs.limits.Load(); limits != nil {
			return limits.TicketPlaces()
		}
	}
	return capacity.Slots(a.MaxSlots, figures.VCPU, figures.RAMGB-float64(a.reservedMemoryMB.Load())/1024)
}

// pullForDeploy pulls image with the credential Symphony hands over for the deploy deployID.
func (a *Agent) pullForDeploy(ctx context.Context, deployID, image string) error {
	credential, err := a.client.DeployPullCredential(ctx, deployID)
	if err != nil {
		return fmt.Errorf("the image pull credential: %w", err)
	}
	pull := a.PullDigest
	if pull == nil {
		pull = (&dockersandbox.Driver{}).PullDigest
	}
	err = pull(ctx, image, credential)
	if errors.Is(err, sandbox.ErrPullRefused) {
		if told := a.client.RefuseDeployPullCredential(ctx, deployID, credential.SetAt); told != nil {
			a.Log.Printf("telling Symphony the image pull credential was refused: %v", told)
		}
	}
	return err
}

// symphonyDidNotAnswer says whether err is a request no one answered, or one Symphony could not serve.
func symphonyDidNotAnswer(err error) bool {
	var refused *channel.RefusedError
	if errors.As(err, &refused) {
		return refused.Status >= 500
	}
	var unanswered *url.Error
	return errors.As(err, &unanswered)
}

// askPass asks for a pass now: what the host must run changed. A request already waiting covers it.
func (a *Agent) askPass() {
	select {
	case a.passNow <- struct{}{}:
	default:
	}
}

// read answers a reading beside the stream. It changes nothing on the host, and its answer is in no log.
func (a *Agent) read(ctx context.Context, command commands.Command) error {
	var asked struct {
		RequestID string            `json:"request_id"`
		Projects  []string          `json:"projects"`
		Project   string            `json:"project"`
		Secrets   map[string]string `json:"secrets"`
		// Sizes asks for what the data services hold too.
		Sizes bool `json:"sizes"`
	}
	if err := json.Unmarshal(command.Data, &asked); err != nil || asked.RequestID == "" {
		return commands.Decline(command.Type + " carries no request")
	}
	if a.EnvironmentsOff {
		return commands.Decline("environments are off on this host")
	}
	a.readings.Add(1)
	go func() {
		defer a.readings.Done()
		ctx, cancel := context.WithTimeout(ctx, readingWithin)
		defer cancel()
		var reading channel.HostReading
		var err error
		if command.Type == commandReadProjects {
			reading.Projects, err = a.applier.ReadProjects(ctx, asked.Projects)
			if asked.Sizes {
				a.applier.PutDataSizes(ctx, reading.Projects)
			}
		} else {
			reading.Passwords, err = a.applier.ReadPasswords(ctx, asked.Project, asked.Secrets)
		}
		if err != nil {
			reading = channel.HostReading{Error: strings.TrimSpace(err.Error())}
		}
		if err := a.client.AnswerReading(ctx, asked.RequestID, reading); err != nil {
			a.Log.Printf("reading %s was not taken: %v", asked.RequestID, err)
		}
	}()
	return nil
}
