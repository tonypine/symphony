package jobvm

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"maps"
	"os"
	"slices"
	"strings"
	"sync"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/githubrunner"
	"github.com/tonypine/symphony/host_agent/internal/hostvm"
	"github.com/tonypine/symphony/host_agent/internal/runnerrelease"
	"github.com/tonypine/symphony/host_agent/internal/tart"
)

// A job VM's settings are set once, when the job copy is made: a stopped tart VM made from the set-up's copy (which stays as
// it is) with what a job VM has beyond a host VM: its desktop user logged in at boot, an administrator with passwordless
// sudo (as on GitHub's own Mac runners), the job starter with the screen's grants, and GitHub's runner program. Each job
// VM is cloned from it and set nothing at its start.
//
// The job copy's name is the set-up copy's with JobCopyPrefix for its own, and the version of this recipe after it
// (recipeVersion): a new set-up, runner program or recipe names another job copy, which is made in its turn, and the
// older ones are deleted once it is kept.

const (
	// JobCopyPrefix starts the name of every job copy, and of nothing else.
	JobCopyPrefix = "symphony.job."
	// copyMakingName is the VM the job copy is made in; one there when no making goes on was cut short.
	copyMakingName = "symphony.job-making"
	// setUpCopyPrefix starts the set-up copies' names (package tart).
	setUpCopyPrefix = "symphony.set-up."
	// makingCopy is what Ready says while the job copy is made.
	makingCopy = "This Mac is making its job VM's copy."
	// tccDatabase is the system TCC database in the guest: the job starter's grants are written there, as the set-up's
	// own are (the image's SIP is off).
	tccDatabase = "/Library/Application Support/com.apple.TCC/TCC.db"
)

// JobCopyName is the name of the job copy of the set-up copy setUpCopy, its job starter the program whose SHA-256 is
// starter: symphony.job.<the set-up copy's image digest and set-up version>.<recipeVersion>.
func JobCopyName(setUpCopy, starter string) string {
	return JobCopyPrefix + strings.TrimPrefix(setUpCopy, setUpCopyPrefix) + "." + recipeVersion(starter)
}

// recipeVersion names what the job copy is made with and of: GitHub's runner program, the tart guest agent, the job
// starter (the agent's own program, by its SHA-256 starter: a new agent build makes a new job copy) with its place and
// grants, the desktop user, the packet filter it takes away and every script of the recipe. A change of any of them names
// another job copy.
func recipeVersion(starter string) string {
	sum := sha256.Sum256([]byte(recipeParts(starter)))
	return hex.EncodeToString(sum[:])[:12]
}

// recipeParts is everything recipeVersion names, each part led by its length.
func recipeParts(starter string) string {
	var parts strings.Builder
	for _, part := range []string{starter, githubrunner.Version, githubrunner.MacDigest, GuestAgentVersion, GuestAgentArchiveDigest, guestAgentProgram,
		JobStarter, TicketAgent, DesktopUser, jobsFolder, agentProgram, tccDatabase, desktopPfAnchor, desktopPfRules, desktopPfDaemon, desktopPfLabel, buildCommand,
		administratorScript, networkScript, starterScript, grantsScript, approvalScript, programScript, homeScript, guestAgentScript, internetScript, CapabilitiesCommand} {
		fmt.Fprintf(&parts, "%d\n%s\n", len(part), part)
	}
	return parts.String()
}

// copying is what is known of the job copy's making: whether it goes on, and how the last failed, and when.
type copying struct {
	mu       sync.Mutex
	making   bool
	failure  error
	failedAt time.Time
}

func (m *Machine) jobCopyName() string {
	digest, _ := m.starterDigest()
	return JobCopyName(tart.CopyName(m.Image), digest)
}

// starterDigest is the SHA-256 of AgentProgram, the job starter the job copy holds, read once: the agent's program does
// not change while it runs.
func (m *Machine) starterDigest() (string, error) {
	m.starter.once.Do(func() {
		if m.AgentProgram == "" {
			m.starter.err = errors.New("this agent does not know its own program, the job starter")
			return
		}
		m.starter.digest, m.starter.err = FileDigest(m.AgentProgram)
		if m.starter.err != nil {
			m.starter.err = fmt.Errorf("this agent's own program, the job starter: %w", m.starter.err)
		}
	})
	return m.starter.digest, m.starter.err
}

// copyMaking is the note that is there while the job copy is made: a job copy of its name with the note is not whole.
func (m *Machine) copyMaking() hostvm.Making { return hostvm.MakingIn(m.vmFolder(), m.jobCopyName()) }

// jobCopyReady is nil once the job copy is there, whole. Else it starts making it beside, one making at a time, unless the
// last try failed less than CopyRetry ago, and says which.
func (m *Machine) jobCopyReady(vms map[string]string) error {
	m.copying.mu.Lock()
	defer m.copying.mu.Unlock()
	// First, as a making keeps the whole copy and deletes the older ones a moment before it ends.
	if m.jobCopyThere(vms) {
		return nil
	}
	if m.copying.making {
		return errors.New(makingCopy)
	}
	if m.copying.failure != nil && m.now().Sub(m.copying.failedAt) < m.CopyRetry {
		return fmt.Errorf("This Mac could not make its job VM's copy, and tries again at %s: %w", m.copying.failedAt.Add(m.CopyRetry).Format("15:04"), m.copying.failure)
	}
	m.copying.making = true
	m.tellChanged()
	ctx := m.background
	if ctx == nil {
		ctx = context.Background()
	}
	go func() { m.madeJobCopy(m.MakeJobCopy(ctx)) }()
	return errors.New(makingCopy)
}

// jobCopyThere is whether the job copy is among vms, the Mac's VMs, whole.
func (m *Machine) jobCopyThere(vms map[string]string) bool {
	_, held := vms[m.jobCopyName()]
	return held && !m.copyMaking().Unfinished()
}

// madeJobCopy keeps how a making ended, err. One that found two macOS VMs running is no failed making: nothing of it is
// kept, and the next look asks again at once, not CopyRetry later.
func (m *Machine) madeJobCopy(err error) {
	defer m.tellChanged()
	m.copying.mu.Lock()
	defer m.copying.mu.Unlock()
	m.copying.making = false
	switch {
	case errors.Is(err, errTwoMacOSVMs):
		m.logf("the job VM's copy waits: %v", err)
	case err != nil:
		m.copying.failure, m.copying.failedAt = err, m.now()
		m.logf("the job VM's copy could not be made: %v", err)
	default:
		m.copying.failure = nil
		m.logf("made the job VM's copy %s", m.jobCopyName())
	}
}

func (m *Machine) now() time.Time {
	if m.Now == nil {
		return time.Now()
	}
	return m.Now()
}

// MakeJobCopy makes the job copy: it clones the set-up's copy into a VM of its own, runs it behind the fence, sets it up through `tart exec` as root (this agent's set-up, the desktop user logged in at boot,
// the desktop provisioned as a tickets VM's, an administrator with passwordless sudo, the job starter granted the screen, GitHub's runner program), shuts it down and keeps it as the job
// copy. A making that fails, or one an earlier agent cut short, leaves nothing: its VM is deleted, and so is a job copy
// its note says is not whole.
func (m *Machine) MakeJobCopy(ctx context.Context) (err error) {
	name := m.jobCopyName()
	vms, err := m.localVMs(ctx)
	if err != nil {
		return err
	}
	// Whoever asked for the making may have read the Mac's VMs before the making before this one kept its copy: the copy
	// is there, whole, and making it again would fail at the keeping and take the good copy away with what it made.
	if _, held := vms[name]; held && !m.copyMaking().Unfinished() {
		return nil
	}
	setUp := m.setUpCopy(vms)
	if setUp == "" {
		return errors.New("This Mac has no set-up copy of a VM yet.")
	}
	// Every macOS VM that runs or starts counts: the making's VM would be one more.
	started, err := m.TakePlace(ctx, copyMakingName)
	if err != nil {
		return err
	}
	defer started()
	program, err := m.Program(ctx)
	if err != nil {
		return fmt.Errorf("GitHub's runner program: %w", err)
	}
	guestAgent, err := m.GuestAgent(ctx)
	if err != nil {
		return err
	}
	if _, err := m.starterDigest(); err != nil {
		return err
	}
	if err := m.removeHalfMadeCopy(ctx); err != nil {
		return err
	}
	making := m.copyMaking()
	if err := making.Begin(); err != nil {
		return err
	}
	defer func() {
		if err == nil {
			return
		}
		if removeErr := m.removeHalfMadeCopy(context.WithoutCancel(ctx)); removeErr != nil {
			err = fmt.Errorf("%w (and what it made could not be removed: %w)", err, removeErr)
		}
	}()
	if _, err := m.Run.Run(ctx, nil, m.Tart, "clone", setUp, copyMakingName); err != nil {
		return fmt.Errorf("the set-up's copy could not be cloned: %w", err)
	}
	var options []string
	if info, err := os.Stat(m.ImagesDir); err == nil && info.IsDir() {
		options = append(options, tart.ShareImages(m.ImagesDir))
	}
	if err := m.writeJob(copyMakingName, "", options...); err != nil {
		return err
	}
	if _, err := m.Run.Run(ctx, nil, m.Launchctl, "bootstrap", m.domain(), m.jobPath(copyMakingName)); err != nil {
		return fmt.Errorf("the job copy's VM could not be started: %w", err)
	}
	if err := m.awaitGuest(ctx, copyMakingName, m.GuestWait); err != nil {
		return err
	}
	if err := m.setUpJobCopy(ctx, program, guestAgent); err != nil {
		return err
	}
	if err := m.readOffered(ctx); err != nil {
		return err
	}
	if err := m.shutDown(ctx, copyMakingName); err != nil {
		return err
	}
	if _, err := m.Run.Run(ctx, nil, m.Tart, "clone", copyMakingName, name); err != nil {
		return fmt.Errorf("the job copy could not be kept: %w", err)
	}
	if err := m.destroy(ctx, copyMakingName); err != nil {
		return fmt.Errorf("the job copy's VM could not be deleted: %w", err)
	}
	if err := making.End(); err != nil {
		return err
	}
	m.deleteOlderJobCopies(ctx, name)
	return nil
}

// agentSteps bring the set-up's copy the VM was cloned from, whichever release made it, to what this agent gives a tickets
// VM: its set-up again, whose steps skip what is done, the desktop user logged in at boot, and what a tests' driver of the
// screen needs, which a set-up's copy goes without (macuser.ProvisionOwnDesktop). The certificate that last one makes is
// in every job VM of this Mac: a job is an administrator of its VM anyway, and nothing outside the job VMs trusts it.
var agentSteps = []struct{ command, failure string }{
	{"set-up", "the set-up's copy could not be brought up to this agent's set-up"},
	{"desktop-user", "the desktop user could not be logged in at boot"},
	{"provision-desktop", "the desktop could not be provisioned"},
}

// setUpCopy is the set-up's copy, among vms, the job copy is made from: this agent's, else one of an earlier set-up, which
// agentSteps bring up to date, so a release that changes the set-up needs no new tickets VM for the jobs to go on; ""
// with none.
func (m *Machine) setUpCopy(vms map[string]string) string {
	return tart.AnyCopy(slices.Collect(maps.Keys(vms)), m.Image)
}

// setUpJobCopy gives the job copy's VM, as root, what every job VM has.
func (m *Machine) setUpJobCopy(ctx context.Context, program, guestAgent string) error {
	// First, for what follows is this agent's own: its program does it.
	if err := m.pushStarter(ctx); err != nil {
		return err
	}
	for _, step := range agentSteps {
		if _, err := m.Run.Run(ctx, nil, m.Tart, "exec", copyMakingName, "/usr/bin/sudo", "-n", agentProgram, step.command); err != nil {
			return fmt.Errorf("%s: %w", step.failure, err)
		}
	}
	if _, err := m.asRoot(ctx, copyMakingName, nil, homeScript, "home", DesktopUser, "/Users/"+DesktopUser); err != nil {
		return fmt.Errorf("the desktop user's home: %w", err)
	}
	if _, err := m.asRoot(ctx, copyMakingName, nil, administratorScript, "administrator", DesktopUser); err != nil {
		return fmt.Errorf("the desktop user could not be made an administrator with passwordless sudo: %w", err)
	}
	if _, err := m.asRoot(ctx, copyMakingName, nil, networkScript, "network", desktopPfRules, desktopPfDaemon, desktopPfLabel, desktopPfAnchor); err != nil {
		return fmt.Errorf("the desktop user's packet filter could not be taken away: %w", err)
	}
	if _, err := m.asRoot(ctx, copyMakingName, nil, grantsScript, "grants", JobStarter, tccDatabase); err != nil {
		return fmt.Errorf("the job starter could not be granted the screen: %w", err)
	}
	if _, err := m.asRoot(ctx, copyMakingName, nil, grantsScript, "grants", TicketAgent, tccDatabase); err != nil {
		return fmt.Errorf("the agent of a ticket's VM could not be granted the screen: %w", err)
	}
	if _, err := m.asRoot(ctx, copyMakingName, nil, approvalScript, "approval", TicketAgent, DesktopUser); err != nil {
		return fmt.Errorf("macOS would ask, over the desktop, whether the agent of a ticket's VM may picture it: %w", err)
	}
	tarball, writer := io.Pipe()
	go func() { writer.CloseWithError(runnerrelease.Pack(writer, program)) }()
	_, err := m.asRoot(ctx, copyMakingName, tarball, programScript, "program", DesktopUser, jobsFolder)
	tarball.Close()
	if err != nil {
		return fmt.Errorf("GitHub's runner program could not be put in place: %w", err)
	}
	agent, err := os.Open(guestAgent)
	if err != nil {
		return fmt.Errorf("the tart guest agent %s: %w", GuestAgentVersion, err)
	}
	_, err = m.asRoot(ctx, copyMakingName, agent, guestAgentScript, "guest-agent", guestAgentProgram, GuestAgentVersion)
	agent.Close()
	if err != nil {
		return fmt.Errorf("the tart guest agent %s could not be put in place: %w", GuestAgentVersion, err)
	}
	if _, err := m.asRoot(ctx, copyMakingName, nil, internetScript, "internet", DesktopUser); err != nil {
		return fmt.Errorf("as %s, the job copy's VM could not reach github.com on port 443, as every job must: %w", DesktopUser, err)
	}
	return nil
}

// pushStarter puts this agent's program in the job copy's VM as the job starter, and checks that what went there is what
// the job copy is named for: the program is opened once and hashed as it is sent. An update installs the next build at
// the same path before this agent ends, and a copy named for this build must not hold that one.
func (m *Machine) pushStarter(ctx context.Context) error {
	named, err := m.starterDigest()
	if err != nil {
		return err
	}
	starter, err := os.Open(m.AgentProgram)
	if err != nil {
		return fmt.Errorf("this agent's own program, the job starter: %w", err)
	}
	defer starter.Close()
	sent := sha256.New()
	if _, err := m.asRoot(ctx, copyMakingName, io.TeeReader(starter, sent), starterScript, "starter", JobStarter, agentProgram, buildCommand); err != nil {
		return fmt.Errorf("the job starter could not be put in place: %w", err)
	}
	if sum := hex.EncodeToString(sent.Sum(nil)); sum != named {
		return fmt.Errorf("the job starter put in the job copy is not the program the copy is named for: this agent's program at %s changed since it started (an update was installed), its SHA-256 is now %s, not %s; the next agent makes its own copy", m.AgentProgram, sum, named)
	}
	return nil
}

// The desktop user's packet filter, which the set-up's desktop provisioning gives every Mac VM (macuser's
// ensureDesktopNetwork): its rules file, the LaunchDaemon that loads it into the anchor and turns pf on at each boot, and
// the anchor, which the system's pf.conf evaluates (com.apple/*; pf.conf itself is not changed). It keeps a tickets VM's
// screen sessions off the network, and would keep every job off GitHub.
const (
	desktopPfRules  = "/etc/pf.anchors/symphony.desktop"
	desktopPfDaemon = "/Library/LaunchDaemons/com.symphony.desktop-pf.plist"
	desktopPfLabel  = "com.symphony.desktop-pf"
	desktopPfAnchor = "com.apple/symphony.desktop"
)

// networkScript takes the desktop user's packet filter away ($1 its rules, $2 its LaunchDaemon, $3 that daemon's label,
// $4 its anchor): the daemon unloaded and deleted, the rules deleted, the anchor emptied and pf turned off, as macOS
// leaves it. It then checks that no rule of Symphony's is left: no such file, no LaunchDaemon that names pf among
// Symphony's, nothing of Symphony's in /etc/pf.conf, and the anchor empty.
const networkScript = `set -eu
/bin/launchctl bootout "system/$3" 2> /dev/null || true
rm -f "$2" "$1"
/sbin/pfctl -a "$4" -F all 2> /dev/null || true
/sbin/pfctl -d 2> /dev/null || true
for left in "$1" "$2"; do [ ! -e "$left" ] || { echo "$left is still there"; exit 1; }; done
if grep -il symphony /etc/pf.conf > /dev/null 2>&1; then echo "/etc/pf.conf names Symphony"; exit 1; fi
if grep -il pfctl /Library/LaunchDaemons/com.symphony.* > /dev/null 2>&1; then echo "a LaunchDaemon of Symphony's still runs pfctl"; exit 1; fi
if [ -n "$(/sbin/pfctl -a "$4" -s rules 2> /dev/null)" ]; then echo "the anchor $4 still holds rules"; exit 1; fi`

// internetScript proves, as user $1 (the one jobs run as), that the VM reaches github.com on port 443; nc says why when
// it does not.
const internetScript = `/usr/bin/sudo -n -u "$1" /usr/bin/nc -z -v -G 5 -w 5 github.com 443 2>&1`

// homeScript checks that user $1's home is $2, where the runners' folders are.
const homeScript = `home=$(/usr/bin/dscl . -read "/Users/$1" NFSHomeDirectory | /usr/bin/awk '{print $2}')
[ "$home" = "$2" ] || { echo "the home of $1 is $home, not $2"; exit 1; }`

// administratorScript makes user $1 an administrator with passwordless sudo: a rule of its own in /etc/sudoers.d, checked
// by visudo before it is moved in, and sudo asked whether it holds.
const administratorScript = `set -eu
/usr/sbin/dseditgroup -o checkmember -m "$1" admin > /dev/null 2>&1 || /usr/sbin/dseditgroup -o edit -a "$1" -t user admin
mkdir -p /etc/sudoers.d
rule=$(mktemp /etc/sudoers.d/.symphony-job.XXXXXX)
printf '%s ALL=(ALL) NOPASSWD: ALL\n' "$1" > "$rule"
chown root:wheel "$rule"
chmod 0440 "$rule"
/usr/sbin/visudo -cf "$rule" || { rm -f "$rule"; exit 1; }
mv -f "$rule" /etc/sudoers.d/symphony-job
/usr/bin/sudo -l -U "$1" | grep -q 'NOPASSWD: ALL' || { echo "sudo does not take the rule"; exit 1; }`

// starterScript puts the program on its standard input at $1, and at $2 too, root's, each whole or not at all.
const starterScript = `set -eu
mkdir -p "$(dirname "$1")"
cat > "$1.new"
chown root:wheel "$1.new"
chmod 0755 "$1.new"
cp -p "$1.new" "$2.new"
mv -f "$2.new" "$2"
mv -f "$1.new" "$1"
mkdir -p "$(dirname "$3")"
ln -sfn "$2" "$3"`

// grantsScript grants the program at $1, by its path, the screen's accessibility, its capture and posting events, in the
// TCC database $2, and checks the three are there.
const grantsScript = `set -eu
for service in kTCCServiceAccessibility kTCCServiceScreenCapture kTCCServicePostEvent; do
  /usr/bin/sqlite3 "$2" "INSERT OR REPLACE INTO access (service, client, client_type, auth_value, auth_reason, auth_version, csreq, flags, last_modified) VALUES ('$service', '$1', 1, 2, 4, 1, NULL, 0, CAST(strftime('%s', 'now') AS INTEGER))"
done
granted=$(/usr/bin/sqlite3 "$2" "SELECT count(*) FROM access WHERE client = '$1' AND client_type = 1 AND auth_value = 2")
[ "$granted" = 3 ] || { echo "the TCC database holds $granted of the 3 grants of $1"; exit 1; }`

// approvalScript records, in the home of the desktop user $2, that macOS asked whether the program at $1 may picture the
// screen without its window picker, and is not to ask again before 2100: its question would stay over the desktop. macOS
// (replayd) reads the record once a session, so it holds from the next boot, a clone's first.
const approvalScript = `set -eu
folder="/Users/$2/Library/Group Containers/group.com.apple.replayd"
file="$folder/ScreenCaptureApprovals.plist"
[ -e "$folder" ] || /usr/bin/install -d -o "$2" -g staff -m 700 "$folder"
[ -e "$file" ] || /usr/bin/plutil -create xml1 "$file"
never='<date>2100-01-01T00:00:00Z</date>'
/usr/bin/plutil -replace "$1" -xml "<dict><key>kScreenCaptureApprovalLastAlerted</key>$never<key>kScreenCaptureApprovalLastUsed</key>$never<key>kScreenCapturePrivacyHintDate</key>$never<key>kScreenCapturePrivacyHintPolicy</key><integer>2592000</integer></dict>" "$file"
/usr/sbin/chown "$2:staff" "$file"
/usr/bin/plutil -extract "$1.kScreenCaptureApprovalLastAlerted" raw "$file" | grep -q '^2100-' || { echo "$file does not hold the approval of $1"; exit 1; }`

// programScript unpacks the tarball on its standard input as user $1's program in $2, whole or not at all.
const programScript = `set -eu
user=$1 jobs=$2
mkdir -p "$jobs"
chown "$user" "$jobs"
chmod 700 "$jobs"
rm -rf "$jobs/program.partial"
mkdir "$jobs/program.partial"
tar -xzf - -C "$jobs/program.partial"
chown -R "$user" "$jobs/program.partial"
rm -rf "$jobs/program"
mv "$jobs/program.partial" "$jobs/program"`

// shutDown has VM name's guest shut down, and waits until tart says the VM stopped, at most GuestWait.
func (m *Machine) shutDown(ctx context.Context, name string) error {
	if _, err := m.inGuest(ctx, name, "/bin/sync"); err != nil {
		return fmt.Errorf("the job copy's VM could not write its disk: %w", err)
	}
	// The guest may end the command's connection as it goes down.
	_, _ = m.inGuest(ctx, name, "/usr/bin/sudo", "-n", "/sbin/shutdown", "-h", "now")
	deadline := m.now().Add(m.GuestWait)
	for {
		vms, err := m.localVMs(ctx)
		if err == nil && vms[name] != "running" {
			m.stop(ctx, name)
			return nil
		}
		if !m.now().Before(deadline) || ctx.Err() != nil {
			return fmt.Errorf("the job copy's VM did not shut down within %s%s", m.GuestWait, m.runSaid(name))
		}
		m.Sleep(m.Poll)
	}
}

// removeHalfMadeCopy deletes what a making that did not end left: its VM, and the job copy when its note says it is not
// whole; the note goes once they are gone.
func (m *Machine) removeHalfMadeCopy(ctx context.Context) error {
	vms, err := m.localVMs(ctx)
	if err != nil {
		return err
	}
	making := m.copyMaking()
	var failures []error
	if _, there := vms[copyMakingName]; there {
		failures = append(failures, m.destroy(ctx, copyMakingName))
	}
	if _, there := vms[m.jobCopyName()]; there && making.Unfinished() {
		if _, err := m.Run.Run(ctx, nil, m.Tart, "delete", m.jobCopyName()); err != nil {
			failures = append(failures, err)
		}
	}
	if err := errors.Join(failures...); err != nil {
		return err
	}
	return making.End()
}

// deleteOlderJobCopies deletes the job copies of other set-ups and recipes than kept's. One that can't be deleted is
// logged: it costs disk, not the jobs.
func (m *Machine) deleteOlderJobCopies(ctx context.Context, kept string) {
	m.copies.Lock()
	defer m.copies.Unlock()
	vms, err := m.localVMs(ctx)
	if err != nil {
		m.logf("the older job copies could not be listed: %v", err)
		return
	}
	for name := range vms {
		if strings.HasPrefix(name, JobCopyPrefix) && name != kept {
			if _, err := m.Run.Run(ctx, nil, m.Tart, "delete", name); err != nil {
				m.logf("the older job copy %s could not be deleted: %v", name, err)
				continue
			}
			if err := removeIfThere(m.offeredPath(name)); err != nil {
				m.logf("the older job copy %s left a file: %v", name, err)
			}
		}
	}
}
