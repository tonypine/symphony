package apply

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"log"
	"net/url"
	"os"
	"path/filepath"
	"slices"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/manifest"
)

// Deployer carries the host's deploys out: each is a Compose project of its own, started beside the one
// it replaces, so a failure takes away only what it started. Its steps (pull, data, migrate, start) are
// each safe to do again, and where a deploy stands is kept on disk: an agent that restarts goes on from
// there. Whether one serves is Symphony's to say, in the manifest, so that a file lost here takes no site down. The migration
// and the undo are containers of the project, found again by their labels, so neither is ever run twice.
type Deployer struct {
	Applier Applier
	// Dir keeps a file for each deploy.
	Dir string
	// Pull pulls image for deploy deployID.
	Pull func(ctx context.Context, deployID, image string) error
	// Retry says whether err is of something that did not answer (Symphony), to be tried again, rather
	// than an answer that fails the deploy.
	Retry func(err error) bool
	// Changed is called when a deploy moved.
	Changed func()
	Log     *log.Logger
	// The bounds of the steps that wait: the data's health, the migration and the services' health.
	DataWithin, MigrateWithin, StartWithin time.Duration

	mu    sync.Mutex
	known map[string]manifest.DeployReport
}

// failure is a step that failed for good, with what the failed part printed.
type failure struct {
	reason, output string
}

func (f *failure) Error() string { return f.reason }

func failed(output, format string, args ...any) error {
	return &failure{reason: fmt.Sprintf(format, args...), output: output}
}

// Reported is where every deploy of the host stands, by id, never nil.
func (d *Deployer) Reported() []manifest.DeployReport {
	d.mu.Lock()
	defer d.mu.Unlock()
	d.load()
	reports := make([]manifest.DeployReport, 0, len(d.known))
	for _, report := range d.known {
		report.Steps = append([]manifest.DeployStep(nil), report.Steps...)
		reports = append(reports, report)
	}
	sort.Slice(reports, func(i, j int) bool { return reports[i].ID < reports[j].ID })
	return reports
}

// Converge brings the host to deploys, one after the other. projects is why the host's other projects
// could not be brought up, nil when they were: a deploy not started yet fails with it, since it needs them.
// The error is of a started deploy whose containers could not be kept up.
func (d *Deployer) Converge(ctx context.Context, deploys []manifest.Deploy, fetchSecrets bool, projects error) error {
	wanted := map[string]bool{}
	var down []string
	for _, deploy := range deploys {
		wanted[deploy.ID] = true
		if err := d.converge(ctx, deploy, fetchSecrets, projects); err != nil {
			down = append(down, fmt.Sprintf("%s: %v", deploy.Project.Name, err))
		}
	}
	d.mu.Lock()
	for id := range d.known {
		if !wanted[id] {
			delete(d.known, id)
			_ = os.Remove(d.file(id))
		}
	}
	d.mu.Unlock()
	if len(down) > 0 {
		return errors.New(strings.Join(down, "; "))
	}
	return nil
}

func (d *Deployer) converge(ctx context.Context, deploy manifest.Deploy, fetchSecrets bool, projects error) error {
	if err := checkName(deploy.ID); err != nil {
		return err
	}
	if err := checkName(deploy.Project.Name); err != nil {
		return err
	}
	report := d.report(deploy.ID)
	serves := deploy.State != manifest.DeployRunning
	if report.Project == "" || serves && report.State != manifest.DeployStarted {
		// What the disk does not take now is kept in memory, and the manifest says it again.
		_ = d.change(deploy.ID, func(report *manifest.DeployReport) {
			report.Project = deploy.Project.Name
			if serves {
				report.State, report.Error, report.Output = manifest.DeployStarted, "", ""
			}
		})
		report = d.report(deploy.ID)
	}
	switch report.State {
	case manifest.DeployFailed:
		if left, err := d.Applier.listed(ctx, deploy.Project.Name); err != nil || len(left) == 0 {
			return err
		}
		return d.Applier.takeDown(ctx, deploy.Project.Name)
	case manifest.DeployStarted:
		if err := d.Applier.write(ctx, deploy.Project, fetchSecrets); err != nil {
			return err
		}
		return d.keepUp(ctx, deploy)
	}
	err := d.start(ctx, deploy, projects)
	if err == nil {
		err = d.change(deploy.ID, func(report *manifest.DeployReport) { report.State = manifest.DeployStarted })
	}
	if err == nil {
		return nil
	}
	if errors.Is(err, errHeld) {
		return nil
	}
	if ctx.Err() != nil || d.unanswered(ctx, err) {
		d.Log.Printf("deploy %s waits: %v", deploy.ID, err)
		return nil
	}
	reason := &failure{reason: err.Error()}
	errors.As(err, &reason)
	redact := d.redactor(deploy.Project)
	_ = d.change(deploy.ID, func(report *manifest.DeployReport) {
		report.State, report.Error, report.Output = manifest.DeployFailed, redact(reason.reason), redact(reason.output)
		endStep(report, manifest.StepFailed)
	})
	d.Log.Printf("deploy %s failed at %s", deploy.ID, lastStep(d.report(deploy.ID)))
	return d.converge(ctx, deploy, false, nil)
}

// errHeld is a deploy that waits for Symphony before anything of it starts (manifest.Deploy.Hold).
var errHeld = errors.New("the deploy is held")

// keepUp has the services of a deploy that was started run, and those of them that are to be idle not.
func (d *Deployer) keepUp(ctx context.Context, deploy manifest.Deploy) error {
	busy, err := d.Applier.runningIdle(ctx, deploy)
	if err != nil {
		return err
	}
	for _, container := range busy {
		if output, err := d.Applier.Run(ctx, "", "stop", "-t", removeGrace, container.id); err != nil {
			return fmt.Errorf("%s could not be stopped: %w: %s", container.service, err, strings.TrimSpace(string(output)))
		}
	}
	if len(Awake(deploy)) == 0 {
		return nil
	}
	return d.Applier.compose(ctx, deploy.Project.Name, append([]string{"up", "-d", "--pull", "never"}, awake(deploy)...)...)
}

// awake are the services to start of a deploy with idle ones, none named for one without: all of them.
func awake(deploy manifest.Deploy) []string {
	if len(deploy.Idle) == 0 {
		return nil
	}
	return Awake(deploy)
}

// Awake are the services of deploy that are to run.
func Awake(deploy manifest.Deploy) []string {
	return slices.DeleteFunc(slices.Clone(deploy.Project.Services), func(service string) bool { return slices.Contains(deploy.Idle, service) })
}

// unanswered says whether err is of something that will answer later: Symphony (Retry) or a Docker daemon
// that is not there, which a restart of it or of the host makes.
func (d *Deployer) unanswered(ctx context.Context, err error) bool {
	if d.Retry != nil && d.Retry(err) {
		return true
	}
	_, down := d.Applier.Run(ctx, "", "version", "--format", "{{.Server.Version}}")
	return down != nil
}

func (d *Deployer) start(ctx context.Context, deploy manifest.Deploy, projects error) error {
	name := deploy.Project.Name
	if err := d.step(deploy.ID, manifest.DeployStepPull, func() error {
		return d.pullMissing(ctx, deploy)
	}); err != nil {
		return err
	}
	if err := d.step(deploy.ID, manifest.DeployStepData, func() error {
		if err := BlockingDeploy(projects, deploy.Data); err != nil {
			return err
		}
		if err := d.Applier.write(ctx, deploy.Project, true); err != nil {
			return err
		}
		if _, others, err := d.Applier.containers(ctx, name); err != nil {
			return err
		} else if len(others) > 0 {
			return fmt.Errorf("containers the agent did not start have this project's name, and are kept: %s", strings.Join(others, ", "))
		}
		if deploy.Data == "" {
			return nil
		}
		if err := d.healthy(ctx, deploy.Data, d.DataWithin); err != nil {
			return err
		}
		return d.makeBucket(ctx, deploy.Data)
	}); err != nil {
		return err
	}
	if deploy.Hold {
		return errHeld
	}
	if deploy.Migration != "" {
		if err := d.step(deploy.ID, manifest.DeployStepMigrate, func() error { return d.migrate(ctx, deploy) }); err != nil {
			return err
		}
	}
	return d.step(deploy.ID, manifest.DeployStepStart, func() error {
		if len(Awake(deploy)) == 0 {
			return nil
		}
		seconds := strconv.Itoa(int(orDefault(d.StartWithin, 5*time.Minute).Seconds()))
		up := d.Applier.compose(ctx, name, append([]string{"up", "-d", "--wait", "--wait-timeout", seconds, "--pull", "never"}, awake(deploy)...)...)
		if ctx.Err() != nil {
			return ctx.Err()
		}
		project := deploy.Project
		project.Services = Awake(deploy)
		return d.started(ctx, project, up)
	})
}

// pullMissing pulls the images of deploy the host does not have.
func (d *Deployer) pullMissing(ctx context.Context, deploy manifest.Deploy) error {
	for _, image := range deploy.Images {
		if _, err := d.Applier.Run(ctx, "", "image", "inspect", "--format", "{{.Id}}", image); err == nil {
			continue
		}
		if err := d.Pull(ctx, deploy.ID, image); err != nil {
			return err
		}
	}
	return nil
}

// started fails unless every service of project is healthy, naming each that is not and what it printed.
func (d *Deployer) started(ctx context.Context, project manifest.Project, up error) error {
	health, err := d.Applier.Health(ctx, map[string][]string{project.Name: project.Services})
	if err != nil {
		return err
	}
	var down []string
	var output strings.Builder
	for _, service := range project.Services {
		state := health[project.Name+"/"+service]
		if state == Healthy {
			continue
		}
		if state == Running {
			state = "running with no health check"
		}
		down = append(down, service+" is "+state)
		logs, _ := d.Applier.Run(ctx, filepath.Join(d.Applier.Root, project.Name), "compose", "-p", project.Name, "logs", "--no-color", "--no-log-prefix", "--tail", "40", service)
		fmt.Fprintf(&output, "%s:\n%s\n", service, strings.TrimSpace(string(logs)))
		if check := d.lastHealthCheck(ctx, project.Name, service); check != "" {
			fmt.Fprintf(&output, "%s's health check:\n%s\n", service, check)
		}
	}
	if len(down) > 0 {
		return failed(output.String(), "%s.", strings.Join(down, ", "))
	}
	// Healthy all the same: `up` had something else to say, such as a container replaced meanwhile.
	if up != nil {
		d.Log.Printf("%s is healthy, though: %v", project.Name, up)
	}
	return nil
}

func (d *Deployer) lastHealthCheck(ctx context.Context, project, service string) string {
	id, err := d.Applier.containerOf(ctx, project, service)
	if err != nil || id.id == "" {
		return ""
	}
	output, err := d.Applier.Run(ctx, "", "inspect", "--format", "{{json .State.Health}}", id.id)
	if err != nil {
		return ""
	}
	var health struct {
		Log []struct {
			Output string `json:"Output"`
		} `json:"Log"`
	}
	if json.Unmarshal(output, &health) != nil || len(health.Log) == 0 {
		return ""
	}
	return strings.TrimSpace(health.Log[len(health.Log)-1].Output)
}

// healthy waits until every container of the project name is healthy.
func (d *Deployer) healthy(ctx context.Context, name string, within time.Duration) error {
	deadline := time.Now().Add(orDefault(within, 3*time.Minute))
	for {
		all, err := d.Applier.listed(ctx, name)
		if err != nil {
			return err
		}
		containers := serving(all)
		var waiting []string
		for _, container := range containers {
			if !strings.Contains(container.status, "(healthy)") {
				waiting = append(waiting, container.service+" ("+container.status+")")
			}
		}
		if len(containers) > 0 && len(waiting) == 0 {
			return nil
		}
		if time.Now().After(deadline) {
			if len(containers) == 0 {
				return fmt.Errorf("%s has no containers", name)
			}
			return fmt.Errorf("%s is not healthy: %s", name, strings.Join(waiting, ", "))
		}
		if err := pause(ctx, time.Second); err != nil {
			return err
		}
	}
}

// makeBucket has the file storage of the data project, when it has one, hold the bucket the app uses.
func (d *Deployer) makeBucket(ctx context.Context, data string) error {
	err := d.Applier.ensureBucket(ctx, data)
	if err == nil || ctx.Err() != nil {
		return err
	}
	// The server's own words, without its keys.
	project := manifest.Project{Name: data}
	secrets, _ := filepath.Glob(filepath.Join(d.Applier.Root, data, "secrets", "*"))
	for _, secret := range secrets {
		project.Secrets = append(project.Secrets, manifest.Secret{File: filepath.Join("secrets", filepath.Base(secret))})
	}
	return failed("", "The file storage's bucket could not be made: %s", d.redactor(project)(err.Error()))
}

// migrate runs the deploy's migration once.
func (d *Deployer) migrate(ctx context.Context, deploy manifest.Deploy) error {
	printed, err := d.runOnce(ctx, deploy, deploy.Migration, "migration")
	if err != nil {
		return err
	}
	redact := d.redactor(deploy.Project)
	return d.change(deploy.ID, func(report *manifest.DeployReport) { report.MigrationOutput = redact(printed) })
}

// errOutOfSight is a container that was started and whose end could not be read.
var errOutOfSight = errors.New("docker wait")

// runOnce runs the one-shot service of the deploy once, and answers the end of what it printed: its container is made and
// started when the project has none, and waited for when it has one, whatever made the agent lose sight of it. what is
// its name in a person's words.
func (d *Deployer) runOnce(ctx context.Context, deploy manifest.Deploy, service, what string) (string, error) {
	name := deploy.Project.Name
	found, err := d.Applier.containerOf(ctx, name, service)
	if err != nil {
		return "", err
	}
	if found.id == "" || found.state == "created" {
		if err := d.Applier.compose(ctx, name, "up", "-d", "--no-deps", "--no-recreate", "--pull", "never", service); err != nil {
			return "", err
		}
		if found, err = d.Applier.containerOf(ctx, name, service); err != nil {
			return "", err
		}
	}
	within := orDefault(d.MigrateWithin, 30*time.Minute)
	waiting, cancel := context.WithTimeout(ctx, within)
	defer cancel()
	output, err := d.Applier.Run(waiting, "", "wait", found.id)
	if ctx.Err() != nil {
		return "", ctx.Err()
	}
	logs, _ := d.Applier.Run(ctx, "", "logs", "--tail", "40", found.id)
	printed := strings.TrimSpace(string(logs))
	if waiting.Err() != nil {
		if output, err := d.Applier.Run(ctx, "", "stop", "-t", "10", found.id); err != nil {
			return "", failed(printed, "The %s did not end within %s, and could not be stopped: %s", what, within, strings.TrimSpace(string(output)))
		}
		return "", failed(printed, "The %s did not end within %s, and was stopped.", what, within)
	}
	if err != nil {
		return "", fmt.Errorf("%w: %w: %s", errOutOfSight, err, strings.TrimSpace(string(output)))
	}
	if status := strings.TrimSpace(string(output)); status != "0" {
		return "", failed(printed, "The %s ended with status %s.", what, status)
	}
	return printed, nil
}

// step runs do as the deploy's step name, unless it is done already. One whose state can't be kept fails.
func (d *Deployer) step(id, name string, do func() error) error {
	for _, step := range d.report(id).Steps {
		if step.Name == name && step.State == manifest.StepDone {
			return nil
		}
	}
	if err := d.change(id, func(report *manifest.DeployReport) {
		if last := len(report.Steps) - 1; last < 0 || report.Steps[last].Name != name {
			report.Steps = append(report.Steps, manifest.DeployStep{Name: name, State: manifest.StepRunning, StartedAt: time.Now().UTC()})
		}
	}); err != nil {
		return err
	}
	if err := do(); err != nil {
		return err
	}
	return d.change(id, func(report *manifest.DeployReport) { endStep(report, manifest.StepDone) })
}

func endStep(report *manifest.DeployReport, state string) {
	if len(report.Steps) == 0 {
		return
	}
	step := &report.Steps[len(report.Steps)-1]
	step.State, step.Seconds = state, int(time.Since(step.StartedAt).Seconds())
}

func lastStep(report manifest.DeployReport) string {
	if len(report.Steps) == 0 {
		return "its start"
	}
	return report.Steps[len(report.Steps)-1].Name
}

// report is where deploy id stands; one never seen is running with no step yet.
func (d *Deployer) report(id string) manifest.DeployReport {
	d.mu.Lock()
	defer d.mu.Unlock()
	d.load()
	if report, ok := d.known[id]; ok {
		return report
	}
	return manifest.DeployReport{ID: id, State: manifest.DeployRunning}
}

// change keeps the deploy id as edit leaves it and says it moved. Its error is of the disk: in memory it moved.
func (d *Deployer) change(id string, edit func(*manifest.DeployReport)) error {
	report := d.report(id)
	report.Steps = append([]manifest.DeployStep(nil), report.Steps...)
	edit(&report)
	d.mu.Lock()
	d.known[id] = report
	data, err := json.Marshal(report)
	if err == nil {
		if err = privateDir(d.Dir); err == nil {
			err = writeFile(d.file(id), string(data), 0o600)
		}
	}
	d.mu.Unlock()
	if err != nil {
		err = fmt.Errorf("where the deploy stands could not be kept: %w", err)
		d.Log.Printf("deploy %s: %v", id, err)
	}
	if d.Changed != nil {
		d.Changed()
	}
	return err
}

// load reads the deploys kept on disk, once; d.mu is held.
func (d *Deployer) load() {
	if d.known != nil {
		return
	}
	d.known = map[string]manifest.DeployReport{}
	files, _ := filepath.Glob(filepath.Join(d.Dir, "*.json"))
	for _, file := range files {
		data, err := os.ReadFile(file)
		var report manifest.DeployReport
		if err == nil {
			err = json.Unmarshal(data, &report)
		}
		if err != nil || report.ID == "" {
			d.Log.Printf("deploy kept in %s does not read: %v", file, err)
			continue
		}
		d.known[report.ID] = report
	}
}

func (d *Deployer) file(id string) string { return filepath.Join(d.Dir, id+".json") }

// maxOutput is how much of what a deploy's parts printed is kept: its end.
const maxOutput = 8 << 10

// minBlankedLine is how long a line of a secret of several must be to be blanked by itself: a shorter one is no secret
// and may be a word of the text.
const minBlankedLine = 8

// redactor blanks the project's secrets out of a text, and the password inside one that is an address, and
// keeps the text's end.
func (d *Deployer) redactor(project manifest.Project) func(string) string {
	var blanked []string
	for _, secret := range project.Secrets {
		data, err := os.ReadFile(filepath.Join(d.Applier.Root, project.Name, secret.File))
		value := strings.TrimSpace(string(data))
		if err != nil || value == "" {
			continue
		}
		blanked = append(blanked, value)
		// One of several lines, such as a key, may be printed a line at a time.
		for _, line := range strings.Split(value, "\n") {
			if line = strings.TrimSpace(line); len(line) >= minBlankedLine {
				blanked = append(blanked, line)
			}
		}
		if address, err := url.Parse(value); err == nil && address.User != nil {
			if password, _ := address.User.Password(); password != "" {
				blanked = append(blanked, password, url.QueryEscape(password))
			}
		}
	}
	// The longest first: a value that starts with another is blanked whole.
	slices.SortStableFunc(blanked, func(a, b string) int { return len(b) - len(a) })
	var pairs []string
	for _, value := range blanked {
		pairs = append(pairs, value, "…")
	}
	blank := strings.NewReplacer(pairs...)
	return func(text string) string {
		text = blank.Replace(text)
		if len(text) > maxOutput {
			text = text[len(text)-maxOutput:]
		}
		return strings.ToValidUTF8(text, "")
	}
}

func orDefault(value, fallback time.Duration) time.Duration {
	if value > 0 {
		return value
	}
	return fallback
}

func pause(ctx context.Context, wait time.Duration) error {
	select {
	case <-ctx.Done():
		return ctx.Err()
	case <-time.After(wait):
		return nil
	}
}
