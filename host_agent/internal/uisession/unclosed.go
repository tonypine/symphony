package uisession

import (
	"encoding/json"
	"errors"
	"log"
	"os"
	"path/filepath"
	"slices"
	"sync"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/manifest"
)

// StillRunning is what a pass left and the host could not end: Detail names each process with its pid, and
// Programs what they run, which stays the same when one starts again under another pid.
type StillRunning struct {
	Programs []string
	Detail   string
}

func (s StillRunning) Error() string { return s.Detail }

// NotChecked is why the host cannot say whether something still runs: nothing is known to.
type NotChecked struct{ Why string }

func (n NotChecked) Error() string { return n.Why }

// notChecked takes out of err, several joined or one, each that says only why no one looked (NotChecked):
// left is the rest, what still runs.
func notChecked(err error) (whys []string, left error) {
	if joined, ok := err.(interface{ Unwrap() []error }); ok {
		var rest []error
		for _, one := range joined.Unwrap() {
			more, still := notChecked(one)
			whys, rest = append(whys, more...), append(rest, still)
		}
		return whys, errors.Join(rest...)
	}
	if errors.As(err, new(NotChecked)) {
		return []string{err.Error()}, nil
	}
	return nil, err
}

// programsNamed are the programs err names as still running (StillRunning), sorted.
func programsNamed(err error) []string {
	var programs []string
	if joined, ok := err.(interface{ Unwrap() []error }); ok {
		for _, one := range joined.Unwrap() {
			programs = append(programs, programsNamed(one)...)
		}
	}
	var still StillRunning
	if errors.As(err, &still) {
		programs = append(programs, still.Programs...)
	}
	slices.Sort(programs)
	return slices.Compact(programs)
}

// ProgramsOf are the programs err names as still running; an error that names none stands for itself, by
// its text.
func ProgramsOf(err error) []string {
	if err == nil {
		return nil
	}
	if programs := programsNamed(err); len(programs) > 0 {
		return programs
	}
	return []string{err.Error()}
}

// SameHold says whether two errors name the same programs, whatever their pids: the same thing still runs.
func SameHold(one, other error) bool { return slices.Equal(ProgramsOf(one), ProgramsOf(other)) }

// Unclosed are the passes a host ended for a runner that is gone (a run cancelled, a runner that died) and
// that are not closed, or were not checked, for its reports. It is kept in File, so an agent started again
// still says whose the app that holds its desktop is, and that it is gone once it is.
type Unclosed struct {
	// File keeps them past the agent's end.
	File string
	// HoldsDesktop answers what holds the host's desktop now, nil when nothing, and the pass that left it,
	// "" when none is known to; nil on a host without one.
	HoldsDesktop func() (pass string, held error)
	// Changed is told each time what the reports say changes.
	Changed func()
	// Every is how often a pass whose app still runs, or was not looked at in time, is looked at again.
	Every time.Duration
	Log   *log.Logger

	mu     sync.Mutex
	loaded bool
	passes []unclosedPass
	// said is what was last said of each pass, for as long as more may be.
	said map[string]manifest.UnclosedPass
}

type unclosedPass struct {
	manifest.UnclosedPass
	reported bool
	// before: nothing of the pass is looked at but the desktop it holds, whose change settles it. An agent
	// before this one ended it, or it holds the desktop and its end is not told (told).
	before bool
}

const (
	// agentStartedAgain is why what a pass left outside the desktop is not known any more.
	agentStartedAgain  = "the host's agent started again and cannot tell what the pass left of its own"
	desktopNotLookedAt = "the host's agent started again and could not look at the desktop the app held"
)

// UntoldAgainEvery is a host's Every.
const UntoldAgainEvery = 10 * time.Second

// End ends passes, those of server's runner, now gone, that it never asked the host about (Server.Untold),
// and keeps what is not closed or not checked, until nothing is left.
func (u *Unclosed) End(server *Server, passes []string) {
	server.endPasses(passes, u.Every, u.told)
}

func (u *Unclosed) told(end UntoldEnd) {
	u.mu.Lock()
	u.load()
	last, known := u.said[end.Pass]
	now := manifest.UnclosedPass{PassID: end.Pass, State: manifest.PassGone, Detail: "the host looked again"}
	switch {
	case end.Left != nil:
		now.State, now.Programs, now.Detail = manifest.PassStillRunning, ProgramsOf(end.Left), end.Left.Error()
		now.HoldsDesktop = u.holdsDesktop(now.Programs)
	case end.Unchecked != "":
		now.State, now.Detail = manifest.PassNotChecked, end.Unchecked
		now.HoldsDesktop = u.leftHold(end.Pass)
	}
	changed := u.say(now, last, known, false)
	u.mu.Unlock()
	u.tell(changed)
}

// say keeps now as what is said of its pass, and answers whether it is another thing than last. The caller
// holds mu.
func (u *Unclosed) say(now, last manifest.UnclosedPass, known, before bool) bool {
	if now.State == manifest.PassGone && !known {
		return false
	}
	same := known && now.State == last.State && now.HoldsDesktop == last.HoldsDesktop && slices.Equal(now.Programs, last.Programs) &&
		(now.State == manifest.PassStillRunning || now.Detail == last.Detail)
	if same && now.State != manifest.PassStillRunning {
		return false
	}
	u.passes = slices.DeleteFunc(u.passes, func(pass unclosedPass) bool { return pass.PassID == now.PassID })
	u.passes = append(u.passes, unclosedPass{UnclosedPass: now, before: before})
	if now.State == manifest.PassGone {
		delete(u.said, now.PassID)
	} else {
		u.said[now.PassID] = now
	}
	if !same {
		u.save()
	}
	return !same
}

// holdsDesktop: what holds the desktop is among programs.
func (u *Unclosed) holdsDesktop(programs []string) bool {
	if u.HoldsDesktop == nil {
		return false
	}
	_, held := u.HoldsDesktop()
	return held != nil && !slices.ContainsFunc(ProgramsOf(held), func(program string) bool { return !slices.Contains(programs, program) })
}

// leftHold: what holds the desktop was left by pass.
func (u *Unclosed) leftHold(pass string) bool {
	if u.HoldsDesktop == nil {
		return false
	}
	by, held := u.HoldsDesktop()
	return held != nil && by == pass
}

func (u *Unclosed) tell(changed bool) {
	if changed && u.Changed != nil {
		u.Changed()
	}
}

// AgentStarted settles what the agent before this one had said still ran: what held the desktop, which this
// agent's start looked at again (looked, false when another program held it), and the rest, which no one
// can look for any more.
func (u *Unclosed) AgentStarted(looked bool) {
	u.settleBefore(func(pass manifest.UnclosedPass) manifest.UnclosedPass {
		switch {
		case !pass.HoldsDesktop:
			return manifest.UnclosedPass{PassID: pass.PassID, State: manifest.PassNotChecked, Detail: agentStartedAgain}
		case !looked:
			return manifest.UnclosedPass{PassID: pass.PassID, State: manifest.PassNotChecked, Detail: desktopNotLookedAt}
		}
		return u.asTheDesktopIs(pass)
	})
}

// DesktopChanged is told the desktop is held by something else, or by nothing: a pass known by what it
// holds of the desktop alone (before) is gone with it.
func (u *Unclosed) DesktopChanged() {
	u.settleBefore(func(pass manifest.UnclosedPass) manifest.UnclosedPass {
		if !pass.HoldsDesktop {
			return pass
		}
		return u.asTheDesktopIs(pass)
	})
	u.tell(true)
}

func (u *Unclosed) asTheDesktopIs(pass manifest.UnclosedPass) manifest.UnclosedPass {
	by, held := u.HoldsDesktop()
	if held == nil || by != "" && by != pass.PassID {
		return manifest.UnclosedPass{PassID: pass.PassID, State: manifest.PassGone, Detail: "the host looked again"}
	}
	return holdOf(pass.PassID, held)
}

// holdOf is what is said of pass, or of no pass (""), that left held on the desktop.
func holdOf(pass string, held error) manifest.UnclosedPass {
	state := manifest.PassStillRunning
	if errors.As(held, new(NotChecked)) {
		state = manifest.PassNotChecked
	}
	return manifest.UnclosedPass{PassID: pass, State: state, HoldsDesktop: true, Programs: ProgramsOf(held), Detail: held.Error()}
}

func (u *Unclosed) settleBefore(settle func(manifest.UnclosedPass) manifest.UnclosedPass) {
	u.mu.Lock()
	u.load()
	changed := false
	for _, pass := range slices.Clone(u.passes) {
		if pass.before && pass.State != manifest.PassGone && (pass.State == manifest.PassStillRunning || pass.HoldsDesktop) {
			changed = u.say(settle(pass.UnclosedPass), pass.UnclosedPass, true, true) || changed
		}
	}
	u.mu.Unlock()
	u.tell(changed)
}

// Passes are what the host's next report says: each pass, and what holds the desktop when no pass says it.
// The desktop is held before the pass's end is told (told), which waits for its runner to be gone: the pass
// that left it is said from then on, and that it is gone too.
func (u *Unclosed) Passes() []manifest.UnclosedPass {
	u.mu.Lock()
	defer u.mu.Unlock()
	u.load()
	hold := u.untoldHold()
	if hold != nil && hold.PassID != "" {
		last, known := u.said[hold.PassID]
		u.say(*hold, last, known, true)
		hold = nil
	}
	var passes []manifest.UnclosedPass
	for at := range u.passes {
		u.passes[at].reported = true
		passes = append(passes, u.passes[at].UnclosedPass)
	}
	if hold != nil {
		passes = append(passes, *hold)
	}
	return passes
}

// untoldHold is what holds the desktop, nil when nothing does or the pass that left it says it (any pass that
// holds the desktop, when none is known to have left it). The caller holds mu.
func (u *Unclosed) untoldHold() *manifest.UnclosedPass {
	if u.HoldsDesktop == nil {
		return nil
	}
	by, held := u.HoldsDesktop()
	said := func(pass unclosedPass) bool { return pass.HoldsDesktop && (by == "" || pass.PassID == by) }
	if held == nil || slices.ContainsFunc(u.passes, said) {
		return nil
	}
	hold := holdOf(by, held)
	return &hold
}

// Reported is told a report reached Symphony: what it carried is said once, but for what still runs or holds
// the desktop, which is said as long as it does.
func (u *Unclosed) Reported() {
	u.mu.Lock()
	defer u.mu.Unlock()
	before := len(u.passes)
	u.passes = slices.DeleteFunc(u.passes, func(pass unclosedPass) bool {
		return pass.reported && pass.State != manifest.PassStillRunning && !pass.HoldsDesktop
	})
	if len(u.passes) != before {
		u.save()
	}
}

// load reads what the agent before this one kept, once. The caller holds mu.
func (u *Unclosed) load() {
	if u.loaded {
		return
	}
	u.loaded, u.said = true, map[string]manifest.UnclosedPass{}
	data, err := os.ReadFile(u.File)
	var passes []manifest.UnclosedPass
	if err == nil {
		err = json.Unmarshal(data, &passes)
	}
	if err != nil && !errors.Is(err, os.ErrNotExist) {
		u.logf("ui session: the unclosed passes of the agent before this one are not known: %v", err)
	}
	for _, pass := range passes {
		u.passes = append(u.passes, unclosedPass{UnclosedPass: pass, before: true})
		if pass.State != manifest.PassGone {
			u.said[pass.PassID] = pass
		}
	}
}

// save keeps what is said now, whole or not at all. The caller holds mu.
func (u *Unclosed) save() {
	passes := make([]manifest.UnclosedPass, len(u.passes))
	for at, pass := range u.passes {
		passes[at] = pass.UnclosedPass
	}
	data, err := json.Marshal(passes)
	if err == nil {
		err = os.MkdirAll(filepath.Dir(u.File), 0o700)
	}
	if err == nil {
		err = os.WriteFile(u.File+".partial", data, 0o600)
	}
	if err == nil {
		err = os.Rename(u.File+".partial", u.File)
	}
	if err != nil {
		u.logf("ui session: the unclosed passes could not be kept: %v", err)
	}
}

func (u *Unclosed) logf(format string, args ...any) {
	if u.Log != nil {
		u.Log.Printf(format, args...)
	}
}
