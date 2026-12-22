//go:build !windows

package macuser

import (
	"context"
	"errors"
	"io"
	"log"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"strings"
	"testing"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/desktop"
)

// bareHost is the fixture as a host VM comes from its image: the image's admin and no desktop user.
func bareHost(t *testing.T) *fixture {
	t.Helper()
	f := newFixture(t)
	_ = os.Remove(filepath.Join(f.state, "users", DesktopUser))
	_ = os.WriteFile(filepath.Join(f.state, "console"), []byte("admin\n"), 0o644)
	_ = os.WriteFile(filepath.Join(f.state, "auto-login"), []byte("admin\n"), 0o644)
	return f
}

// passwordSet is the password dscl last read on its standard input.
func (f *fixture) passwordSet(t *testing.T) string {
	t.Helper()
	data, err := os.ReadFile(filepath.Join(f.state, "dscl-stdin"))
	if err != nil {
		t.Fatal(err)
	}
	match := regexp.MustCompile(`\Apasswd /Users/` + DesktopUser + ` ([A-Za-z0-9]{24})\nquit\n\z`).FindSubmatch(data)
	if match == nil {
		t.Fatalf("dscl read %q", data)
	}
	return string(match[1])
}

func decodeKcpassword(encoded []byte) string {
	decoded := make([]byte, 0, len(encoded))
	for i, b := range encoded {
		if c := b ^ kcpasswordKey[i%len(kcpasswordKey)]; c != 0 {
			decoded = append(decoded, c)
		} else {
			break
		}
	}
	return string(decoded)
}

func TestTheDesktopUserIsMadeAStandardHiddenDeveloperLoggedInAtBootWithAPasswordNoOneSees(t *testing.T) {
	f := bareHost(t)
	state, err := f.driver.EnsureDesktopUser(context.Background())
	if err != nil || state != (DesktopState{Made: true, AutoLoginSet: true}) {
		t.Fatalf("%+v %v", state, err)
	}
	home := filepath.Join(f.driver.HomeRoot, DesktopUser)
	argv := f.argv(t)
	for _, want := range []string{
		"sysadminctl -addUser symphony-desktop -fullName Symphony desktop -home " + home,
		"createhomedir -c -u symphony-desktop",
		"dscl . -create /Users/symphony-desktop IsHidden 1",
		"dseditgroup -o edit -a symphony-desktop -t user _developer",
		"defaults write " + f.driver.LoginWindowPreferences + " autoLoginUser symphony-desktop",
	} {
		if !contains(argv, want) {
			t.Fatalf("no %q in\n%s", want, strings.Join(argv, "\n"))
		}
	}
	password := f.passwordSet(t)
	for _, line := range argv {
		if strings.Contains(line, "-admin") || strings.Contains(line, "-password") || strings.Contains(line, password) {
			t.Fatalf("an admin or a password on a command line: %q", line)
		}
	}
	encoded, err := os.ReadFile(f.driver.KcpasswordFile)
	if err != nil || len(encoded)%12 != 0 || decodeKcpassword(encoded) != password {
		t.Fatalf("kcpassword %x %v", encoded, err)
	}
	if info, _ := os.Stat(f.driver.KcpasswordFile); info.Mode().Perm() != 0o600 {
		t.Fatalf("kcpassword mode %v", info.Mode())
	}

	// Again, nothing is made or set: the same password stays.
	f.resetArgv()
	_ = os.WriteFile(filepath.Join(f.state, "console"), []byte(DesktopUser+"\n"), 0o644)
	state, err = f.driver.EnsureDesktopUser(context.Background())
	if err != nil || state != (DesktopState{AtDesktop: true}) {
		t.Fatalf("again: %+v %v", state, err)
	}
	if count(f.argv(t), "sysadminctl") != 0 || count(f.argv(t), "defaults write "+f.driver.LoginWindowPreferences) != 0 || count(f.argv(t), "dseditgroup -o edit") != 0 {
		t.Fatalf("made or set again:\n%s", strings.Join(f.argv(t), "\n"))
	}
	if f.passwordSet(t) != password {
		t.Fatal("the password was set again")
	}
}

// A person who made another user the auto-login, or removed the password file, gets the desktop
// user back at the next boot, with a new password and no login keychain the old one locked.
func TestTheAutoLoginAPersonChangedIsSetAgainWithANewPassword(t *testing.T) {
	f := bareHost(t)
	if _, err := f.driver.EnsureDesktopUser(context.Background()); err != nil {
		t.Fatal(err)
	}
	first := f.passwordSet(t)
	keychains := filepath.Join(f.driver.HomeRoot, DesktopUser, "Library", "Keychains")
	_ = os.MkdirAll(keychains, 0o700)
	_ = os.WriteFile(filepath.Join(keychains, "login.keychain-db"), []byte("locked"), 0o600)
	_ = os.WriteFile(filepath.Join(keychains, "other.keychain-db"), []byte("kept"), 0o600)

	for _, change := range []func(){
		func() { _ = os.WriteFile(filepath.Join(f.state, "auto-login"), []byte("admin\n"), 0o644) },
		func() { _ = os.Remove(f.driver.KcpasswordFile) },
	} {
		change()
		state, err := f.driver.EnsureDesktopUser(context.Background())
		if err != nil || state != (DesktopState{AutoLoginSet: true}) {
			t.Fatalf("%+v %v", state, err)
		}
		if again := f.passwordSet(t); again == first {
			t.Fatal("the same password")
		}
		if _, err := os.Stat(filepath.Join(keychains, "login.keychain-db")); !os.IsNotExist(err) {
			t.Fatalf("the login keychain stays: %v", err)
		}
		if _, err := os.Stat(filepath.Join(keychains, "other.keychain-db")); err != nil {
			t.Fatal(err)
		}
		if auto, _ := os.ReadFile(filepath.Join(f.state, "auto-login")); string(auto) != DesktopUser+"\n" {
			t.Fatalf("auto-login %q", auto)
		}
	}
}

func TestADesktopUserThatCannotBeMadeOrLoggedInSaysWhy(t *testing.T) {
	f := bareHost(t)
	_ = os.WriteFile(filepath.Join(f.state, "dscl-says"), []byte("DS Error: -14165 (eDSAuthPasswordQualityCheckFailed)\n"), 0o644)
	_, err := f.driver.EnsureDesktopUser(context.Background())
	if err == nil || !strings.Contains(err.Error(), "setting the password of symphony-desktop: dscl refused the password") {
		t.Fatalf("%v", err)
	}
	if _, err := os.Stat(f.driver.KcpasswordFile); !os.IsNotExist(err) {
		t.Fatal("a password file for a password not set")
	}

	_ = os.Remove(filepath.Join(f.state, "dscl-says"))
	_ = os.WriteFile(filepath.Join(f.state, "defaults-fails"), nil, 0o644)
	if _, err := f.driver.EnsureDesktopUser(context.Background()); err == nil {
		t.Fatal("no error when the auto-login is not set")
	}

	// A login keychain folder that is a link is never followed.
	_ = os.Remove(filepath.Join(f.state, "defaults-fails"))
	_ = os.WriteFile(filepath.Join(f.state, "auto-login"), []byte("admin\n"), 0o644)
	library := filepath.Join(f.driver.HomeRoot, DesktopUser, "Library")
	_ = os.MkdirAll(filepath.Dir(library), 0o755)
	_ = os.Symlink(t.TempDir(), library)
	if _, err := f.driver.EnsureDesktopUser(context.Background()); err == nil || !strings.Contains(err.Error(), "is not a folder") {
		t.Fatalf("a linked Library: %v", err)
	}

	f.driver.Tools.Sysadminctl = "/nonexistent/sysadminctl"
	_ = os.Remove(filepath.Join(f.state, "users", DesktopUser))
	if _, err := f.driver.EnsureDesktopUser(context.Background()); err == nil {
		t.Fatal("no error when sysadminctl fails")
	}
}

// The live defect: a sandbox's home names the desktop user in an access entry, which chmod refuses
// for a user that is not there. A host VM from its image has none, so the user is made first.
func TestASandboxOnAHostWithoutTheDesktopUserMakesItBeforeItsHome(t *testing.T) {
	f := bareHost(t)
	if _, err := f.driver.Create(context.Background(), spec(t)); err != nil {
		t.Fatal(err)
	}
	argv := f.argv(t)
	made, shared := -1, -1
	for i, line := range argv {
		if strings.HasPrefix(line, "sysadminctl -addUser "+DesktopUser+" ") {
			made = i
		}
		if strings.HasPrefix(line, "chmod +a "+f.driver.desktopInherited()[0]) {
			shared = i
		}
	}
	if made < 0 || shared < made {
		t.Fatalf("made at %d, the home shared at %d:\n%s", made, shared, strings.Join(argv, "\n"))
	}

	// A desktop user that cannot be made makes no sandbox, saying so.
	g := bareHost(t)
	g.driver.Tools.Createhomedir = "/nonexistent/createhomedir"
	if _, err := g.driver.Create(context.Background(), spec(t)); err == nil || !strings.Contains(err.Error(), "the desktop user symphony-desktop") {
		t.Fatalf("%v", err)
	}
}

func TestTheDesktopIsOfferedOnlyWhileTheDesktopUserIsAtIt(t *testing.T) {
	f := bareHost(t)
	if _, err := f.driver.EnsureDesktopUser(context.Background()); err != nil {
		t.Fatal(err)
	}
	if _, offered := f.driver.Capabilities()[CapabilityDesktop]; offered {
		t.Fatal("offered with admin at the desktop")
	}
	_ = os.WriteFile(filepath.Join(f.state, "console"), []byte(DesktopUser+"\n"), 0o644)
	if got := f.driver.Capabilities()[CapabilityDesktop]; got != DesktopUser {
		t.Fatalf("offered %q", got)
	}
}

func TestKcpasswordIsThePasswordXoredWithLoginwindowsKeyPaddedToTwelve(t *testing.T) {
	for _, password := range []string{"a", "abcdefghijkl", "0123456789abcdefghijklmn"} {
		encoded := kcpassword(password)
		if len(encoded) != (len(password)/12+1)*12 || decodeKcpassword(encoded) != password {
			t.Fatalf("%q: %x", password, encoded)
		}
	}
	if got := kcpassword("a")[0]; got != 'a'^0x7D {
		t.Fatalf("%x", got)
	}
}

func TestTheDesktopUserTheAgentMakesIsMarkedAsItsOwn(t *testing.T) {
	f := bareHost(t)
	if _, err := f.driver.EnsureDesktopUser(context.Background()); err != nil {
		t.Fatal(err)
	}
	if !contains(f.argv(t), "dscl . -create /Users/symphony-desktop Comment "+madeByAgent) {
		t.Fatalf("not marked:\n%s", strings.Join(f.argv(t), "\n"))
	}
}

// The live defect: with the password file gone, the agent gave a user it never made a new password
// and deleted its login keychain. A person's user of that name is now left as it is.
func TestAPersonsDesktopUserLosesNoPasswordNoKeychainAndNoAutoLogin(t *testing.T) {
	f := newFixture(t)
	_ = os.Remove(filepath.Join(f.state, "users", DesktopUser+".RealName"))
	_ = os.WriteFile(filepath.Join(f.state, "auto-login"), []byte("admin\n"), 0o644)
	keychain := filepath.Join(f.driver.HomeRoot, DesktopUser, "Library", "Keychains", "login.keychain-db")
	_ = os.MkdirAll(filepath.Dir(keychain), 0o700)
	_ = os.WriteFile(keychain, []byte("a person's"), 0o600)

	state, err := f.driver.EnsureDesktopUser(context.Background())
	if err != nil || !state.NotOurs || state.AutoLoginSet || state.Made {
		t.Fatalf("%+v %v", state, err)
	}
	if _, err := os.Stat(filepath.Join(f.state, "dscl-stdin")); !os.IsNotExist(err) {
		t.Fatal("a password was set")
	}
	if _, err := os.Stat(keychain); err != nil {
		t.Fatalf("the keychain went: %v", err)
	}
	if _, err := os.Stat(f.driver.KcpasswordFile); !os.IsNotExist(err) {
		t.Fatal("a password file was written")
	}
	for _, line := range f.argv(t) {
		if strings.HasPrefix(line, "defaults write") || strings.HasPrefix(line, "dscl . -create") || strings.HasPrefix(line, "dseditgroup -o edit") {
			t.Fatalf("changed the person's user: %q", line)
		}
	}
}

// A desktop user the agent made before it marked what it makes is known by its full name, marked,
// and its auto-login is mended as before.
func TestADesktopUserTheAgentMadeBeforeTheMarkIsStillItsOwn(t *testing.T) {
	f := newFixture(t)
	_ = os.WriteFile(filepath.Join(f.state, "auto-login"), []byte("admin\n"), 0o644)
	state, err := f.driver.EnsureDesktopUser(context.Background())
	if err != nil || state.NotOurs || !state.AutoLoginSet {
		t.Fatalf("%+v %v", state, err)
	}
	if !contains(f.argv(t), "dscl . -create /Users/symphony-desktop Comment "+madeByAgent) {
		t.Fatalf("not marked:\n%s", strings.Join(f.argv(t), "\n"))
	}
}

// -desktop-user: a user already at the desktop (a CI VM's runner user) is used as it is.
func TestAnExistingDesktopUserIsUsedAsItIsAndNeverChanged(t *testing.T) {
	f := newFixture(t)
	f.driver.UseExistingDesktopUser("admin")
	_ = os.WriteFile(filepath.Join(f.state, "console"), []byte("admin\n"), 0o644)
	_ = os.WriteFile(filepath.Join(f.state, "auto-login"), []byte("someone\n"), 0o644)

	state, err := f.driver.EnsureDesktopUser(context.Background())
	if err != nil || state != (DesktopState{Existing: true, NotDeveloper: true, AtDesktop: true}) {
		t.Fatalf("%+v %v", state, err)
	}
	for _, line := range f.argv(t) {
		for _, changing := range []string{"sysadminctl", "createhomedir", "defaults write", "dscl . -create", "dseditgroup -o edit"} {
			if strings.HasPrefix(line, changing) {
				t.Fatalf("changed the existing user: %q", line)
			}
		}
	}
	if _, err := os.Stat(f.driver.KcpasswordFile); !os.IsNotExist(err) {
		t.Fatal("a password file was written")
	}
	if auto, _ := os.ReadFile(filepath.Join(f.state, "auto-login")); string(auto) != "someone\n" {
		t.Fatalf("auto-login moved: %q", auto)
	}
	if f.driver.DesktopUserName() != "admin" || f.driver.desktopOpen() != "user:admin allow "+folderRights {
		t.Fatalf("name %q, entry %q", f.driver.DesktopUserName(), f.driver.desktopOpen())
	}

	_ = os.WriteFile(filepath.Join(f.state, "developer-admin"), nil, 0o644)
	if state, _ := f.driver.EnsureDesktopUser(context.Background()); state.NotDeveloper {
		t.Fatal("a developer said not to be one")
	}

	g := newFixture(t)
	g.driver.UseExistingDesktopUser("nobody-here")
	if _, err := g.driver.EnsureDesktopUser(context.Background()); err == nil || !strings.Contains(err.Error(), "nobody-here named to the agent is not a user") {
		t.Fatalf("%v", err)
	}
}

// The desktop user the agent made gets a desktop a test can use: the Mac's part of the desktop
// scripts runs as root, the user's as the user with its own home, and the lock at login is gone.
func TestTheDesktopUserTheAgentMadeGetsADesktopATestCanUse(t *testing.T) {
	f := bareHost(t)
	f.write(t, "defaults-"+lockedAtLogin, "1\n")
	if _, err := f.driver.EnsureDesktopUser(context.Background()); err != nil {
		t.Fatal(err)
	}
	if f.read(t, "defaults-"+lockedAtLogin) != "" {
		t.Fatal("the auto-login still logs in behind the lock screen")
	}
	argv := f.argv(t)
	for _, want := range []string{
		"defaults delete " + f.driver.LoginWindowPreferences + " " + lockedAtLogin,
		"launchctl disable user/501/com.apple.notificationcenterui",
		"launchctl bootout gui/501/com.apple.notificationcenterui",
		"pmset -a sleep 0 displaysleep 0 disksleep 0",
		"defaults write /Library/Preferences/com.apple.SoftwareUpdate AutomaticallyInstallMacOSUpdates -bool false",
		"mdutil -a -i off",
		"sntp -t 5 -sS time.apple.com",
		"launchctl asuser 501 /opt/symphony/symphony-agent as-user 501 20 -- /usr/bin/env HOME=" +
			filepath.Join(f.driver.HomeRoot, DesktopUser) + " USER=symphony-desktop PATH=" + f.driver.ScriptPath + " DESKTOP_STEPS=1 /bin/bash -s",
	} {
		if !contains(argv, want) {
			t.Fatalf("no %q in\n%s", want, strings.Join(argv, "\n"))
		}
	}
	if f.read(t, "user-script") != desktopUserScript {
		t.Fatal("the user's part is not desktop-user.sh")
	}
}

// What is the whole Mac's is left as it is on a person's Mac; the lock at login is still removed.
func TestAPersonsMacKeepsItsOwnSleepUpdatesSpotlightAndClock(t *testing.T) {
	f := bareHost(t)
	f.write(t, "not-vm", "")
	f.write(t, "defaults-"+lockedAtLogin, "1\n")
	if _, err := f.driver.EnsureDesktopUser(context.Background()); err != nil {
		t.Fatal(err)
	}
	for _, tool := range []string{"pmset", "mdutil", "sntp", "systemsetup", "defaults write /Library/Preferences/com.apple.SoftwareUpdate"} {
		if count(f.argv(t), tool) != 0 {
			t.Fatalf("%s ran on a person's Mac", tool)
		}
	}
	if f.read(t, "defaults-"+lockedAtLogin) != "" {
		t.Fatal("the lock at login stayed")
	}
}

// A step that fails is logged and stops nothing here; it is answered as unset, which fails a host VM's
// provisioning.
func TestADesktopStepThatFailsStopsNothing(t *testing.T) {
	f := newFixture(t)
	var logged strings.Builder
	f.driver.Log = log.New(&logged, "", 0)
	f.write(t, "mdutil-fails", "")
	f.write(t, "user-script-fails", "")
	state, err := f.driver.EnsureDesktopUser(context.Background())
	if err != nil {
		t.Fatal(err)
	}
	if state.Unset == nil || !strings.Contains(state.Unset.Error(), "!! mdutil -a -i off: exit 4: mdutil cannot") || !strings.Contains(state.Unset.Error(), "the user's part") {
		t.Fatalf("unset: %v", state.Unset)
	}
	if !strings.Contains(logged.String(), "!! mdutil -a -i off") || !strings.Contains(logged.String(), "the user's part") {
		t.Fatalf("logged %q", logged.String())
	}

	_ = os.Remove(filepath.Join(f.state, "mdutil-fails"))
	_ = os.Remove(filepath.Join(f.state, "user-script-fails"))
	if state, err := f.driver.EnsureDesktopUser(context.Background()); err != nil || state.Unset != nil {
		t.Fatalf("all set: %v, %v", state.Unset, err)
	}

	// The time server is the network's: one that does not answer is said, and nothing is unset.
	logged.Reset()
	f.write(t, "sntp-fails", "")
	if state, err := f.driver.EnsureDesktopUser(context.Background()); err != nil || state.Unset != nil || !strings.Contains(logged.String(), "sntp cannot") {
		t.Fatalf("%v, %v, logged %q", state.Unset, err, logged.String())
	}
}

// A desktop script stopped for taking too long says what failed before and the step it was at.
func TestADesktopScriptThatTakesTooLongSaysWhereItWas(t *testing.T) {
	driver := &Driver{Log: log.New(io.Discard, "", 0)}
	ctx, cancel := context.WithTimeout(context.Background(), 300*time.Millisecond)
	defer cancel()
	err := driver.runDesktopScript(exec.CommandContext(ctx, "/bin/bash", "-s"), "echo '-- one'; echo '!! one: exit 1: no'; echo '-- two'; exec sleep 5", "the Mac's part")
	if err == nil || !strings.Contains(err.Error(), "!! one: exit 1: no\nstopped at: two") {
		t.Fatalf("%v", err)
	}
}

// A lock at login that cannot be removed stops the agent's start and the sandbox, saying why.
func TestALockAtLoginThatCannotBeRemovedSaysWhy(t *testing.T) {
	f := newFixture(t)
	f.write(t, "defaults-"+lockedAtLogin, "1\n")
	f.write(t, "defaults-fails", "")
	f.write(t, "auto-login", DesktopUser+"\n")
	_ = os.WriteFile(f.driver.KcpasswordFile, []byte("x"), 0o600)
	if _, err := f.driver.EnsureDesktopUser(context.Background()); err == nil || !strings.Contains(err.Error(), "lock screen") {
		t.Fatalf("%v", err)
	}
}

// A desktop behind the lock screen is not offered, refuses a job and is said at the agent's start.
func TestALockedDesktopIsNotOfferedAndRefusesAJob(t *testing.T) {
	f := newFixture(t)
	f.write(t, "ioreg", `"IOConsoleUsers" = ({"kCGSSessionUserNameKey"="other","kCGSSessionUserIDKey"=503},{"kCGSSessionOnConsoleKey"=Yes,"kCGSSessionUserNameKey"="symphony-desktop","CGSSessionScreenIsLocked"=Yes,"kCGSSessionUserIDKey"=502})`)
	if _, offered := f.driver.Capabilities()[CapabilityDesktop]; offered {
		t.Fatal("a locked desktop was offered")
	}
	if _, err := opening(f.driver.openDesktop("sy46", f.driver.home("sy46")))(); err == nil || !strings.Contains(err.Error(), "lock screen") {
		t.Fatalf("a job on a locked desktop: %v", err)
	}
	if strings.Contains(f.read(t, "argv"), "/swift -") {
		t.Fatal("the screen of a locked desktop was set")
	}
	state, err := f.driver.EnsureDesktopUser(context.Background())
	if err != nil || !state.Locked || !state.AtDesktop {
		t.Fatalf("%+v %v", state, err)
	}

	// Another user's lock screen is not the desktop user's.
	f.write(t, "ioreg", `"IOConsoleUsers" = ({"kCGSSessionUserNameKey"="other","CGSSessionScreenIsLocked"=Yes,"kCGSSessionUserIDKey"=503},{"kCGSSessionOnConsoleKey"=Yes,"kCGSSessionUserNameKey"="symphony-desktop","kCGSSessionUserIDKey"=502})`)
	if got := f.driver.Capabilities()[CapabilityDesktop]; got != DesktopUser {
		t.Fatalf("offered %q", got)
	}

	// The desktop user's locked session that is not on the console is not the desktop.
	f.write(t, "ioreg", `"IOConsoleUsers" = ({"kCGSSessionOnConsoleKey"=No,"CGSSessionScreenIsLocked"=Yes,"kCGSSessionUserIDKey"=502})`)
	if got := f.driver.Capabilities()[CapabilityDesktop]; got != DesktopUser {
		t.Fatalf("offered %q", got)
	}
}

// A desktop whose lock no one can read refuses a job: it is not known to be usable.
func TestADesktopWhoseLockCannotBeReadRefusesAJob(t *testing.T) {
	f := newFixture(t)
	if err := os.WriteFile(f.driver.Tools.Ioreg, []byte("#!/bin/sh\nexit 1\n"), 0o755); err != nil {
		t.Fatal(err)
	}
	if _, err := opening(f.driver.openDesktop("sy46", f.driver.home("sy46")))(); err == nil || !strings.Contains(err.Error(), "locked") {
		t.Fatalf("%v", err)
	}
	if _, offered := f.driver.Capabilities()[CapabilityDesktop]; offered {
		t.Fatal("offered")
	}
}

// A QA pass ends the desktop user's leftover processes only when the agent made that user. An
// existing user's (a CI VM's runner, a person's apps) and a same-named account a person made are
// never swept.
func TestOnlyADesktopUserTheAgentMadeHasItsLeftoverProcessesEnded(t *testing.T) {
	listed := []desktop.Process{{PID: 4242, Path: "/Users/symphony-desktop/app"}}
	listing := func(context.Context) ([]desktop.Process, error) { return listed, nil }

	made := newFixture(t)
	made.driver.DesktopProcesses = listing
	if _, err := made.driver.EnsureDesktopUser(context.Background()); err != nil {
		t.Fatal(err)
	}
	sweep := made.driver.sessions().Processes
	if sweep == nil {
		t.Fatal("the agent's own desktop user is not swept")
	}
	if got, err := sweep(context.Background()); err != nil || len(got) != 1 || got[0].PID != 4242 {
		t.Fatalf("listed %+v %v", got, err)
	}

	persons := newFixture(t)
	persons.driver.DesktopProcesses = listing
	_ = os.Remove(filepath.Join(persons.state, "users", DesktopUser+".RealName"))
	var unswept desktop.NotSwept
	if got, err := persons.driver.sessions().Processes(context.Background()); !errors.As(err, &unswept) || len(got) != 0 || !strings.Contains(unswept.Why, "not one the agent knows it made") {
		t.Fatalf("a person's account of the same name was swept: %+v %v", got, err)
	}

	existing := newFixture(t)
	existing.driver.DesktopProcesses = listing
	existing.driver.UseExistingDesktopUser("admin")
	if got, err := existing.driver.sessions().Processes(context.Background()); !errors.As(err, &unswept) || len(got) != 0 || !strings.Contains(unswept.Why, "desktop user admin was given") {
		t.Fatalf("an existing desktop user is swept: %+v %v", got, err)
	}
}

func TestTheAgentsStartLooksForWhatADeadOneLeftOnTheDesktop(t *testing.T) {
	f := newFixture(t)
	listed := 0
	f.driver.DesktopProcesses = func(context.Context) ([]desktop.Process, error) { listed++; return nil, nil }
	f.driver.SweepDesktop(context.Background())
	if listed == 0 {
		t.Fatal("the desktop user's processes were not looked at")
	}
}

// A user with no Comment is simply not the agent's; a dscl that fails otherwise is logged, and the
// user taken for not the agent's.
func TestADesktopUserWhoseAttributesDoNotReadIsNotTheAgentsAndSaysWhy(t *testing.T) {
	f := newFixture(t)
	var logged strings.Builder
	f.driver.Log = log.New(&logged, "", 0)
	if ours, err := f.driver.madeByAgentUser(context.Background(), "admin"); ours || err != nil || logged.Len() != 0 {
		t.Fatalf("no Comment: ours %v, %v, logged %q", ours, err, logged.String())
	}
	f.driver.Tools.Dscl = filepath.Join(t.TempDir(), "dscl-not-there")
	if ours, err := f.driver.madeByAgentUser(context.Background(), DesktopUser); ours || err != nil {
		t.Fatalf("ours %v, %v", ours, err)
	}
	for _, attribute := range []string{"Comment", "RealName"} {
		if !strings.Contains(logged.String(), "desktop user symphony-desktop: reading its "+attribute+": dscl-not-there") {
			t.Fatalf("logged %q", logged.String())
		}
	}
}
