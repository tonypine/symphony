//go:build !windows

package macuser

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"slices"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"testing"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/beneath"
	"github.com/tonypine/symphony/host_agent/internal/desktop"
	"github.com/tonypine/symphony/host_agent/internal/egress"
	"github.com/tonypine/symphony/host_agent/internal/manifest"
	"github.com/tonypine/symphony/host_agent/internal/sandbox"
)

// fakeTool is every system tool the driver runs, told apart by the name it is called by. Each keeps
// its command line in <root>/s/argv; the users are files in <root>/s/users/, and the user at the
// desktop is <root>/s/console (symphony-desktop when it is not there). chmod refuses an access entry
// naming a user that is not there, as macOS's does; loginwindow's auto-login is <root>/s/auto-login
// (defaults) and the _developer group's members <root>/s/developer-<user>. launchctl keeps its
// environment in <root>/s/env, runs an adapter as cat (it exits at once while <root>/s/adapter-exits
// is there) and, for a desktop job, prints its command line. The tools are in
// <root>/bin: the state folder is found from there, since launchctl gets only the run's variables.
const fakeTool = `#!/bin/sh
state="$(dirname "$(dirname "$0")")/s"
tool=$(basename "$0")
printf '%s %s\n' "$tool" "$*" >> "$state/argv"
mkdir -p "$state/users"
case "$tool" in
id)
  [ -f "$state/users/$2" ] || { echo "id: $2: no such user" >&2; exit 1; }
  case "$1" in -u) cat "$state/users/$2" ;; -g) cat "$state/users/$2.gid" 2> /dev/null || echo 20 ;; esac
  exit 0 ;;
sysadminctl)
  case "$1" in
  -addUser)
    # As macOS's: a user whose full name another has is not made, and it says so but exits 0. Two
    # at once are found when <root>/s/one-at-a-time is there: the second fails, saying so.
    if [ -f "$state/one-at-a-time" ]; then
      mkdir "$state/adding" 2> /dev/null || { echo "sysadminctl: two at once" >&2; exit 1; }
      sleep 0.3
    fi
    taken=
    for other in "$state"/users/*.RealName; do
      [ -f "${other%.RealName}" ] && [ "$(cat "$other")" = "$4" ] && taken=1
    done
    # A refused user leaves a record with no id behind, a bare one (<root>/s/users/<name>.RecordName).
    if [ -f "$state/users/$2" ] || [ -f "$state/users/$2.RecordName" ]; then
      echo "User named '$2' already exists." >&2
    elif [ "$3" = -fullName ] && [ -n "$taken" ]; then
      echo "User with full name '$4' already exists." >&2
      touch "$state/users/$2.RecordName"
    else
      echo 501 > "$state/users/$2"; [ "$3" = -fullName ] && printf '%s' "$4" > "$state/users/$2.RealName"
    fi
    rmdir "$state/adding" 2> /dev/null
    ;;
  -deleteUser)
    rm -f "$state/users/$2" "$state/users/$2.gid"
    # Killed once the record is gone, as the agent's stop does to it.
    [ -f "$state/delete-cut" ] && kill -KILL $$ ;;
  esac
  exit 0 ;;
dscl)
  mkdir -p "$state/groups"
  # dscl . reading its commands on standard input (a password): what it says is <root>/s/dscl-says.
  [ $# -eq 1 ] && { cat > "$state/dscl-stdin"; cat "$state/dscl-says" 2> /dev/null; exit 0; }
  case "$2 $3" in
  "-read /Groups/"*) [ -f "$state/groups/${3#/Groups/}" ] || exit 56 ;;
  "-search /Groups") cat "$state/groups-taken" 2> /dev/null ;;
  "-create /Groups/"*) touch "$state/groups/${3#/Groups/}" ;;
  "-delete /Groups/"*) rm -f "$state/groups/${3#/Groups/}" ;;
  "-delete /Users/"*) [ $# -eq 3 ] && rm -f "$state/users/${3#/Users/}" "$state/users/${3#/Users/}".* ;;
  "-create /Users/"*) case "$4" in PrimaryGroupID) echo "$5" > "$state/users/${3#/Users/}.gid" ;; Comment|RealName) printf '%s' "$5" > "$state/users/${3#/Users/}.$4" ;; esac ;;
  "-read /Users/"*)
    # As macOS's: a key a record has not is said on standard error, exiting 0; no record exits 56.
    user="$state/users/${3#/Users/}"
    if [ "$4" = UniqueID ]; then
      if [ -f "$user" ]; then printf 'UniqueID: %s\n' "$(cat "$user")"
      elif [ -f "$user.RecordName" ]; then echo "No such key: UniqueID" >&2
      else echo "<dscl_cmd> DS Error: -14136 (eDSRecordNotFound)" >&2; exit 56; fi
      exit 0
    fi
    [ -f "$state/users/${3#/Users/}.$4" ] || { echo "No such key: $4" >&2; exit 181; }; printf '%s: %s\n' "$4" "$(cat "$state/users/${3#/Users/}.$4")" ;;
  esac
  exit 0 ;;
chmod)
  # With <root>/s/take-back-fails an entry is not taken away, and with <root>/s/grant-fails one is given and said not to be.
  [ "$1" = -a ] && [ -f "$state/take-back-fails" ] && { echo "chmod: timed out" >&2; exit 1; }
  [ "$1" = +a ] && [ -f "$state/grant-fails" ] && { echo "chmod: timed out" >&2; exit 1; }
  # As macOS's: an access entry naming a user that is not there is refused.
  case "$1" in +a|-a)
    name=$(printf '%s' "$2" | sed -n 's/^user:\([^ ]*\) .*/\1/p')
    [ -z "$name" ] || [ -f "$state/users/$name" ] || { echo "chmod: Unable to translate '$name' to a UUID" >&2; exit 1; }
  esac
  exit 0 ;;
defaults)
  # The auto-login is <root>/s/auto-login; loginwindow's other keys are <root>/s/defaults-<key>.
  case "$1 $3" in
  "read autoLoginUser") cat "$state/auto-login" 2> /dev/null || exit 1 ;;
  "write autoLoginUser") [ -f "$state/defaults-fails" ] && exit 1; echo "$4" > "$state/auto-login" ;;
  "read "*) cat "$state/defaults-$3" 2> /dev/null || exit 1 ;;
  "delete "*) [ -f "$state/defaults-fails" ] && exit 1; rm -f "$state/defaults-$3" ;;
  esac
  exit 0 ;;
sysctl)
  # A VM unless <root>/s/not-vm is there.
  [ -f "$state/not-vm" ] && echo 0 || echo 1
  exit 0 ;;
pmset|mdutil|systemsetup|sntp) [ -f "$state/$tool-fails" ] && { echo "$tool cannot"; exit 4; }; exit 0 ;;
ioreg)
  # The desktop's sessions: <root>/s/ioreg, else the desktop user's, unlocked.
  cat "$state/ioreg" 2> /dev/null || echo '"IOConsoleUsers" = ({"kCGSSessionOnConsoleKey"=Yes,"kCGSSessionUserNameKey"="symphony-desktop","kCGSSessionUserIDKey"=502})'
  exit 0 ;;
dseditgroup)
  case "$2" in
  checkmember) [ -f "$state/developer-$4" ] || exit 67 ;;
  edit) touch "$state/developer-$4" ;;
  esac
  exit 0 ;;
stat) cat "$state/console" 2> /dev/null || echo symphony-desktop; exit 0 ;;
pkill) exit 1 ;;
# The port's holder: <root>/s/lsof and <root>/s/ps say it; none listens without them.
lsof) [ -f "$state/lsof-fails" ] && exit 2; cat "$state/lsof" 2> /dev/null || exit 1; exit 0 ;;
ps)
  [ -f "$state/ps" ] || exit 1
  # Only -E shows the environments, the fields after each command written NAME=value here.
  case "$1" in -E*) cat "$state/ps" ;; *) sed -E 's/ [A-Z_]+=[^ ]*//g' "$state/ps" ;; esac
  exit 0 ;;
xcodebuild) printf 'Xcode 26.1\nBuild version 17B55\n'; exit 0 ;;
launchctl)
  case "$*" in *"/swift -")
    # The desktop's screen script (screen.go), on standard input.
    cat > "$state/screen"; env | sort > "$state/screen-env"
    cat "$state/screen-says" 2> /dev/null
    [ -f "$state/screen-fails" ] && exit "$(cat "$state/screen-fails" | grep . || echo 1)"; exit 0 ;;
  esac
  case "$*" in *"/usr/sbin/screencapture "*)
    for argument; do last="$argument"; done
    [ -f "$state/capture-fails" ] && { cat "$state/capture-fails" >&2; exit 1; }
    [ -f "$state/capture-links" ] && { ln "$(readlink "$state/capture-links")" "$last"; exit 0; }
    printf picture > "$last"; exit 0 ;;
  esac
  case "$*" in *" registry --json "*)
    # mise's registry, asked by a runtime fill: pnpm's first backend is aqua, prettier's npm; any
    # other name is not in it.
    printf '%s\n' "$*" >> "$state/fills"
    env | sort > "$state/fill-env"
    for argument; do last="$argument"; done
    case "$last" in
    pnpm) echo '{"short":"pnpm","backends":["aqua:pnpm/pnpm","npm:pnpm"]}' ;;
    prettier) echo '{"short":"prettier","backends":["npm:prettier"]}' ;;
    *) echo "mise ERROR tool not found in registry: $last" >&2; exit 1 ;;
    esac
    exit 0 ;;
  esac
  case "$*" in *" install --shared "*)
    # A runtime fill: with <root>/s/fill-fails it fails saying what the file says; else it installs each name@version
    # as installs/<name>/<version>.0 (and the link <version>) in the fresh folder and leaves a
    # version list in its cache.
    printf '%s\n' "$*" >> "$state/fills"
    env | sort > "$state/fill-env"
    fresh=""; after=""
    for argument; do
      if [ -n "$after" ]; then
        name="${argument%@*}"; version="${argument##*@}"
        mkdir -p "$fresh/installs/$name/$version.0" "$fresh/cache/$name"
        ln -sfn "./$version.0" "$fresh/installs/$name/$version"
        echo "$version.0" >> "$fresh/cache/$name/remote_versions-fake.msgpack.z"
      fi
      [ "$previous" = "--shared" ] && { fresh="${argument%/installs}"; after=1; }
      previous="$argument"
      [ -f "$state/fill-fails" ] && [ -n "$fresh" ] && { mkdir -p "$fresh/installs/half"; cat "$state/fill-fails" >&2; exit 1; }
    done
    exit 0 ;;
  esac
  case "$*" in *" build-for-testing "*)
    # A desktop job's build: it makes a run file named for its scheme in its derived data.
    derived=""; scheme=""; previous=""
    for argument; do
      [ "$previous" = -derivedDataPath ] && derived="$argument"
      [ "$previous" = -scheme ] && scheme="$argument"
      previous="$argument"
    done
    [ -f "$state/build-fails" ] && { echo "build failed"; exit 65; }
    mkdir -p "$derived/Build/Products" && [ ! -e "$state/no-run" ] && touch "$derived/Build/Products/${scheme:-W}_macosx27.0-arm64.xctestrun"
    env | sort > "$state/build-env"
    echo "desktop build: $*"
    exit 0 ;;
  esac
  # The desktop user's settings (desktopready.go), written as that user.
  case "$1" in disable|bootout) exit 0 ;; esac
  # The desktop user's script (desktopready.go), on standard input.
  case "$*" in *"/bin/bash -s") cat > "$state/user-script"; env | sort > "$state/user-script-env"; [ ! -f "$state/user-script-fails" ]; exit ;; esac
  # The adapter's look at the desktop (putback.go): <root>/s/end-app says its answer, else all is put back.
  case "$*" in *"/bin/end-app "*)
    env | sort > "$state/end-app-env"
    [ -f "$state/end-app-fails" ] && { cat "$state/end-app-fails" >&2; exit 1; }
    cat "$state/end-app" 2> /dev/null || echo '{"closed":true}'; exit 0 ;;
  esac
  env | sort > "$state/env"
  case "$*" in *bin/adapter) [ -f "$state/adapter-exits" ] && exit 3; exec cat ;; esac
  case "$*" in *desktop*) echo "desktop job: $*" ;; esac
  exit 0 ;;
esac
exit 0
`

type fixture struct {
	driver *Driver
	state  string
	proxy  *egress.Proxy
}

func newFixture(t *testing.T) *fixture {
	t.Helper()
	// Short folders: a unix socket's path is at most 104 bytes on macOS.
	root, err := os.MkdirTemp("", "mu")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { os.RemoveAll(root) })
	// Seatbelt matches resolved paths, so the profiles hold them: /var is /private/var.
	if root, err = filepath.EvalSymlinks(root); err != nil {
		t.Fatal(err)
	}
	// The evidence is where the adapters' users pass through every folder above it, as on a host
	// (/var/db/symphony-ui-evidence): the test's temporary folder is its owner's alone.
	evidenceParent, err := os.MkdirTemp("/tmp", "mue")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { os.RemoveAll(evidenceParent) })
	if err := os.Chmod(evidenceParent, 0o711); err != nil {
		t.Fatal(err)
	}
	state := filepath.Join(root, "s")
	bin := filepath.Join(root, "bin")
	for _, dir := range []string{state, bin, filepath.Join(root, "Users")} {
		if err := os.MkdirAll(dir, 0o755); err != nil {
			t.Fatal(err)
		}
	}
	// The desktop user exists: its id is 502. So does the VM's admin, 503.
	_ = os.MkdirAll(filepath.Join(state, "users"), 0o755)
	_ = os.WriteFile(filepath.Join(state, "users", "symphony-desktop"), []byte("502\n"), 0o644)
	// It is one the agent made before it marked what it makes: its full name says so.
	_ = os.WriteFile(filepath.Join(state, "users", "symphony-desktop.RealName"), []byte("Symphony desktop"), 0o644)
	_ = os.WriteFile(filepath.Join(state, "users", "admin"), []byte("503\n"), 0o644)
	tools := Tools{}
	for name, field := range map[string]*string{
		"sysadminctl": &tools.Sysadminctl, "dscl": &tools.Dscl, "id": &tools.ID, "chown": &tools.Chown,
		"chmod": &tools.Chmod, "stat": &tools.Stat, "pkill": &tools.Pkill, "launchctl": &tools.Launchctl, "lsof": &tools.Lsof, "ps": &tools.Ps,
		"taskpolicy": &tools.Taskpolicy, "sandbox-exec": &tools.SandboxExec, "xcodebuild": &tools.Xcodebuild, "swift": &tools.Swift,
		"mise": &tools.Mise, "defaults": &tools.Defaults, "createhomedir": &tools.Createhomedir,
		"dseditgroup": &tools.Dseditgroup, "ioreg": &tools.Ioreg,
	} {
		path := filepath.Join(bin, name)
		if err := os.WriteFile(path, []byte(fakeTool), 0o755); err != nil {
			t.Fatal(err)
		}
		*field = path
	}
	for _, name := range []string{"sysctl", "pmset", "mdutil", "systemsetup", "sntp"} {
		if err := os.WriteFile(filepath.Join(bin, name), []byte(fakeTool), 0o755); err != nil {
			t.Fatal(err)
		}
	}
	proxy := egress.New(log.New(io.Discard, "", 0))
	t.Cleanup(proxy.Close)
	driver := &Driver{
		Proxy:       proxy,
		Desktop:     &desktop.Jobs{Lock: &desktop.Lock{Path: filepath.Join(root, "desktop.lock"), Holder: "agent"}},
		Tools:       tools,
		AsUser:      []string{"/opt/symphony/symphony-agent", "as-user"},
		HomeRoot:    filepath.Join(root, "Users"),
		ControlRoot: filepath.Join(root, "run"),
		StateRoot:   filepath.Join(root, "db"),
		TempRoot:    filepath.Join(root, "tmp"),
		ProxyPorts:  freePorts(t),
		RunnerRoot:  "/opt/symphony/runners",
		MiseShared:  filepath.Join(root, "mise"),
		// The runtime cache's folders are the test's.
		MiseSystemConfig: filepath.Join(root, "etc-mise"),
		RuntimeRoot:      filepath.Join(root, "runtimes"),
		// The registry is no one's: a test that fetches serves its own.
		AdapterRoot:     filepath.Join(root, "adapters"),
		AdapterRegistry: "http://127.0.0.1:1",
		EvidenceRoot:    filepath.Join(evidenceParent, "evidence"),
		GrantsFile:      filepath.Join(root, "grants.json"),
		// loginwindow's preferences and the auto-login's password file are the test's.
		LoginWindowPreferences: filepath.Join(root, "loginwindow"),
		KcpasswordFile:         filepath.Join(root, "kcpassword"),
		// The desktop scripts find the fake tools first.
		ScriptPath: bin + ":/usr/bin:/bin",
		Log:        log.New(io.Discard, "", 0),
		// The desktop user runs nothing unless the test says so.
		DesktopProcesses: func(context.Context) ([]desktop.Process, error) { return nil, nil },
	}
	driver.Fchown = recordedIn(filepath.Join(state, "argv"))
	driver.HandOver = handOverRecordedIn(filepath.Join(state, "argv"))
	// The test's own user answers for every sandbox's.
	driver.DialControl = func(ctx context.Context, path string, _ int) (net.Conn, error) {
		return sandbox.DialControl(ctx, path, os.Getuid())
	}
	t.Cleanup(driver.Close)
	return &fixture{driver: driver, state: state, proxy: proxy}
}

// recordedIn stands for os.File.Chown, which only root may call: each is a line of the fake tools' log.
func recordedIn(log string) func(*os.File, int, int) error {
	return func(file *os.File, uid, gid int) error {
		out, err := os.OpenFile(log, os.O_WRONLY|os.O_CREATE|os.O_APPEND, 0o644)
		if err != nil {
			return err
		}
		defer out.Close()
		_, err = fmt.Fprintf(out, "fchown %d:%d %s\n", uid, gid, file.Name())
		return err
	}
}

// handOverRecordedIn stands for beneath.Folder.HandOver, which only root may run on another user's files (its own tests
// run it for real): each is a line of the fake tools' log.
func handOverRecordedIn(log string) func(*beneath.Folder, int, int, int, beneath.Bound) (beneath.HandedOver, error) {
	return func(home *beneath.Folder, from, uid, gid int, bound beneath.Bound) (beneath.HandedOver, error) {
		out, err := os.OpenFile(log, os.O_WRONLY|os.O_CREATE|os.O_APPEND, 0o644)
		if err != nil {
			return beneath.HandedOver{}, err
		}
		defer out.Close()
		line := fmt.Sprintf("handover %d to %d:%d %s", from, uid, gid, home.File().Name())
		if bound.From != "" {
			line += " from " + bound.From
		}
		_, err = fmt.Fprintln(out, line)
		return beneath.HandedOver{}, err
	}
}

// freePorts are 8 loopback ports from one that was free: the test's proxy listeners take theirs
// there, never the agent's own range (an agent may run on the Mac).
func freePorts(t *testing.T) PortRange {
	t.Helper()
	listener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	first := listener.Addr().(*net.TCPAddr).Port
	listener.Close()
	if first > 65527 {
		first = 65527
	}
	return PortRange{First: first, Last: first + 7}
}

func (f *fixture) argv(t *testing.T) []string {
	t.Helper()
	data, _ := os.ReadFile(filepath.Join(f.state, "argv"))
	return strings.Split(strings.TrimSpace(string(data)), "\n")
}

func (f *fixture) resetArgv() { _ = os.Remove(filepath.Join(f.state, "argv")) }

const ticket = "formbricks-SY-1"
const user = "symphony-run-formbricks-SY-1"

func spec(t *testing.T) sandbox.Spec {
	t.Helper()
	parsed, err := sandbox.ParseSpec([]byte(`{"run_id":"run-1","ticket":{"repo_key":"formbricks","issue_id":"SY-1"},
		"image":"macos","limits":{"cpus":2,"memory_mb":4096},"api_url":"https://symphony.tail.ts.net:8443/api",
		"credentials":["CLAUDE_CODE_OAUTH_TOKEN"],"manifest":{"toolchain":{"runtimes":{"node":"22"}}}}`))
	if err != nil {
		t.Fatal(err)
	}
	return parsed
}

func contains(lines []string, line string) bool {
	for _, got := range lines {
		if got == line {
			return true
		}
	}
	return false
}

func count(lines []string, prefix string) int {
	n := 0
	for _, line := range lines {
		if strings.HasPrefix(line, prefix) {
			n++
		}
	}
	return n
}

func TestCreateMakesAHiddenUserWithoutAdminWhoseHomeIsTheWorkspace(t *testing.T) {
	f := newFixture(t)
	box, err := f.driver.Create(context.Background(), spec(t))
	if err != nil || box.Key != ticket {
		t.Fatalf("%+v %v", box, err)
	}
	home := filepath.Join(f.driver.HomeRoot, user)
	argv := f.argv(t)
	for _, want := range []string{
		"id -u " + user,
		"sysadminctl -addUser " + user + " -fullName Symphony run " + ticket + " -shell /usr/bin/false -home " + home,
		"dscl . -create /Users/" + user + " IsHidden 1",
		"dscl . -delete /Users/" + user + " AuthenticationAuthority",
		"dscl . -create /Users/" + user + " Password *",
		// A group of its own, numbered as the user, is its primary group: not staff, every account's.
		"dscl . -search /Groups PrimaryGroupID 501",
		"dscl . -create /Groups/" + user + " PrimaryGroupID 501",
		"dscl . -create /Users/" + user + " PrimaryGroupID 501",
		"fchown 501:501 " + home,
		"chmod +a user:symphony-desktop allow " + folderRights + ",directory_inherit,only_inherit " + home,
		"chmod +a user:symphony-desktop allow " + fileRights + ",file_inherit,directory_inherit,only_inherit " + home,
		"fchown 501:501 " + filepath.Join(f.driver.ControlRoot, ticket),
		// Given away in the folder above, root's, before it is moved into the user's.
		"chown -h 501:501 " + filepath.Join(f.driver.ControlRoot, ticket+"@desktop.sock"),
		// A short temporary folder of its own: its TMPDIR, where its Unix sockets fit sun_path.
		"fchown 501:501 " + f.driver.temporary(ticket),
	} {
		if !contains(argv, want) {
			t.Fatalf("no %q in\n%s", want, strings.Join(argv, "\n"))
		}
	}
	for _, line := range argv {
		if strings.Contains(line, "-admin") || strings.Contains(line, "-password") {
			t.Fatalf("an admin or a password: %q", line)
		}
		// The user's own files are under plain modes: no entry of its own makes a read-only folder writable to it.
		if strings.HasPrefix(line, "chmod +a user:"+user+" ") {
			t.Fatalf("an entry of the user's own on its home: %q", line)
		}
	}
	if info, err := os.Stat(home); err != nil || info.Mode().Perm() != 0o700 || !info.IsDir() {
		t.Fatalf("home %v %v", info, err)
	}
	// Only the user (and root) reaches the sockets: the control folder is the user's, 0700.
	if info, err := os.Stat(filepath.Join(f.driver.ControlRoot, ticket)); err != nil || info.Mode().Perm() != 0o700 {
		t.Fatalf("control folder %v %v", info, err)
	}
	if _, err := os.Stat(filepath.Join(f.driver.ControlRoot, ticket, "desktop.sock")); err != nil {
		t.Fatal(err)
	}
	if info, err := os.Stat(f.driver.temporary(ticket)); err != nil || info.Mode().Perm() != 0o700 || len(filepath.Base(f.driver.temporary(ticket))) != 8 {
		t.Fatalf("temporary folder %v %v", info, err)
	}
	if info, err := os.Stat(f.driver.TempRoot); err != nil || info.Mode().Perm() != 0o755 {
		t.Fatalf("temporary root %v %v", info, err)
	}

	// Its own egress listener on the loopback, with the spec's allowlist.
	port, err := os.ReadFile(filepath.Join(f.driver.StateRoot, ticket, "proxy-port"))
	if err != nil {
		t.Fatal(err)
	}
	address := "127.0.0.1:" + strings.TrimSpace(string(port))
	if !f.proxy.ListenerAllows(address, "symphony.tail.ts.net:8443") || !f.proxy.ListenerAllows(address, "registry.npmjs.org:443") ||
		f.proxy.ListenerAllows(address, "example.com:443") {
		t.Fatal("the listener's allowlist is not the spec's")
	}
	// sandbox-exec runs as the user: the profile, root's, is beside the control folders, where any
	// user can reach it; the state folder stays root's alone.
	for _, dir := range []string{f.driver.StateRoot, filepath.Join(f.driver.StateRoot, ticket)} {
		if info, err := os.Stat(dir); err != nil || info.Mode().Perm() != 0o700 {
			t.Fatalf("%s: %v %v", dir, info.Mode(), err)
		}
	}
	if info, err := os.Stat(filepath.Join(f.driver.ControlRoot, ticket+".sb")); err != nil || info.Mode().Perm() != 0o644 {
		t.Fatalf("profile mode %v %v", info, err)
	}
	if info, err := os.Stat(filepath.Join(f.driver.StateRoot, ticket, "proxy-port")); err != nil || info.Mode().Perm() != 0o600 {
		t.Fatalf("port mode %v %v", info.Mode(), err)
	}
	profile, err := os.ReadFile(filepath.Join(f.driver.ControlRoot, ticket+".sb"))
	// The proxy's port is of the driver's range; the profile refuses the range's other ports (the
	// other sandboxes' proxies), never its own.
	own, _ := strconv.Atoi(strings.TrimSpace(string(port)))
	other := f.driver.ProxyPorts.First
	if other == own {
		other++
	}
	if err != nil || !f.driver.ProxyPorts.holds(own) || strings.Contains(string(profile), `"localhost:`+strconv.Itoa(own)+`"`) ||
		!strings.Contains(string(profile), `(remote ip "localhost:`+strconv.Itoa(other)+`")`) {
		t.Fatalf("profile %s %v", profile, err)
	}
	// The toolchains: Xcode's license acceptance and the frameworks Apple installs apart
	// (MobileDevice) are read, and the user's own temporary folders (xcrun's cache) are written; the
	// other users' there are theirs alone (0700).
	folders := `(subpath "` + resolve("/var/folders") + `")`
	if !strings.Contains(string(profile), `(subpath "/Library/Preferences/com.apple.dt.Xcode.plist")`) ||
		!strings.Contains(string(profile), `(subpath "/Library/Apple")`) ||
		!strings.Contains(string(profile), `(allow file-write* (subpath "`+resolve(filepath.Join(f.driver.HomeRoot, user))+`") `+folders) {
		t.Fatalf("profile %s", profile)
	}

	// Again (the agent's restart): the user and home are kept, the proxy listens on the same port.
	f.resetArgv()
	f.driver.Close()
	if _, err := f.driver.Create(context.Background(), spec(t)); err != nil {
		t.Fatal(err)
	}
	if count(f.argv(t), "sysadminctl") != 0 || count(f.argv(t), "chmod") != 0 {
		t.Fatalf("made again: %v", f.argv(t))
	}
	again, _ := os.ReadFile(filepath.Join(f.driver.StateRoot, ticket, "proxy-port"))
	if string(again) != string(port) || !f.proxy.ListenerAllows(address, "api.anthropic.com:443") {
		t.Fatalf("port %s then %s", port, again)
	}
}

// Each sandbox's proxy takes a port of the range of its own: not one another sandbox's state names
// (even before the agent, restarted, listens on it again), and not one from before the range.
func TestEachSandboxsProxyTakesAPortOfTheRangeNoOtherSandboxHolds(t *testing.T) {
	f := newFixture(t)
	writePort := func(key string, port int) {
		_ = os.MkdirAll(f.driver.stateDir(key), 0o700)
		_ = os.WriteFile(filepath.Join(f.driver.stateDir(key), proxyPortFile), []byte(strconv.Itoa(port)+"\n"), 0o600)
	}
	// Another sandbox's state names the range's first port; nothing listens on it yet.
	writePort("other-SY-2", f.driver.ProxyPorts.First)
	// This one's port is from before the range, its listener still open.
	legacyPort := f.driver.ProxyPorts.Last + 1
	legacy, err := f.proxy.ListenAllowing("127.0.0.1:"+strconv.Itoa(legacyPort), []string{"github.com"})
	if err != nil {
		t.Skip("the port after the range is taken: ", err)
	}
	writePort("mine-SY-1", legacyPort)
	port, err := f.driver.listen("mine-SY-1", []string{"github.com"})
	if err != nil || port == f.driver.ProxyPorts.First || !f.driver.ProxyPorts.holds(port) || f.driver.proxyPort("mine-SY-1") != port {
		t.Fatalf("port %d %v", port, err)
	}
	if f.proxy.ListenerAllows(legacy, "github.com:443") {
		t.Fatal("the listener from before the range is still open")
	}
	// Again: the same port. A third sandbox: another.
	if again, err := f.driver.listen("mine-SY-1", []string{"github.com"}); err != nil || again != port {
		t.Fatalf("again %d %v", again, err)
	}
	_ = os.MkdirAll(f.driver.stateDir("third-SY-3"), 0o700)
	third, err := f.driver.listen("third-SY-3", []string{"github.com"})
	if err != nil || third == port || third == f.driver.ProxyPorts.First || !f.driver.ProxyPorts.holds(third) {
		t.Fatalf("third %d %v", third, err)
	}
	// The other sandboxes' proxies are among the ports the profile refuses, its own is not.
	refused := f.driver.hostPorts(port)
	if !slices.Contains(refused, third) || !slices.Contains(refused, f.driver.ProxyPorts.First) || slices.Contains(refused, port) ||
		!slices.Contains(refused, 47100) || !slices.Contains(refused, 22) {
		t.Fatalf("refused %v", refused)
	}
	// A driver with no range takes no port.
	if _, err := (&Driver{Proxy: f.proxy, StateRoot: f.driver.StateRoot}).listen("mine-SY-1", nil); err == nil {
		t.Fatal("a port with no range")
	}
}

func TestTheProfileRendersTheHomeAndDeniesEverythingElse(t *testing.T) {
	text, err := Render(Profile{
		Home: "/Users/symphony-run-x", ControlDir: "/private/var/run/symphony/x", DesktopSocket: "/private/var/run/symphony/x/desktop.sock",
		ProxyPort: 41001, HostPorts: []int{22, 41000, 41001, 41002}, Reads: []string{"/usr", "/opt/symphony/runner"}, Services: []string{"com.apple.logd"},
		Sockets: []string{"/private/tmp/sy/0a1b2c3d"},
	})
	if err != nil {
		t.Fatal(err)
	}
	for _, want := range []string{
		"(deny default)",
		`(allow process-exec (literal "/") (subpath "/Users/symphony-run-x") (subpath "/usr") (subpath "/opt/symphony/runner"))`,
		`(allow file-write* (subpath "/Users/symphony-run-x"))`,
		`(allow mach-lookup (global-name "com.apple.logd"))`,
		`(allow network-bind network-inbound (local ip "localhost:*"))`,
		`(allow network-outbound (remote ip "localhost:*") (literal "/private/var/run/syslog"))`,
		`(deny network-outbound (remote ip "localhost:22") (remote ip "localhost:41000") (remote ip "localhost:41002"))`,
		`(allow network-bind network-inbound (local unix-socket (subpath "/private/var/run/symphony/x")))`,
		`(allow network-outbound (remote unix-socket (path-literal "/private/var/run/symphony/x/desktop.sock")))`,
		`(allow network-bind network-inbound (local unix-socket (subpath "/Users/symphony-run-x")) (local unix-socket (subpath "/private/tmp/sy/0a1b2c3d")))`,
		`(allow network-outbound (remote unix-socket (subpath "/Users/symphony-run-x")) (remote unix-socket (subpath "/private/tmp/sy/0a1b2c3d")))`,
	} {
		if !strings.Contains(text, want) {
			t.Fatalf("no %s in\n%s", want, text)
		}
	}
	for _, refused := range []string{`(subpath "/Users")`, `"/Users/admin`, `"localhost:41001"`, `"*:`, "(allow default)", "(allow job-creation", "(allow lsopen", "(allow appleevent"} {
		if strings.Contains(text, refused) {
			t.Fatalf("%s in\n%s", refused, text)
		}
	}
	if _, err := Render(Profile{Home: `/Users/a"b`, ProxyPort: 1}); err == nil {
		t.Fatal("a quote in a path was rendered")
	}
}

// On a Mac the profile is checked by Seatbelt itself: a file in the home reads, one beside it does
// not; the sandbox's own servers listen on the loopback and are reached there, the host's own
// services there are not, and nothing off the machine is.
func TestSeatbeltLetsTheHomeBeReadAndNothingBesideIt(t *testing.T) {
	if runtime.GOOS != "darwin" {
		t.Skip("Seatbelt is macOS's")
	}
	if err := exec.Command("/usr/bin/sandbox-exec", "-p", "(version 1)(allow default)", "/usr/bin/true").Run(); err != nil {
		t.Skip("sandbox-exec cannot run here: ", err)
	}
	root, _ := filepath.EvalSymlinks(t.TempDir())
	home, beside := filepath.Join(root, "home"), filepath.Join(root, "beside")
	_ = os.MkdirAll(home, 0o700)
	_ = os.MkdirAll(beside, 0o700)
	_ = os.WriteFile(filepath.Join(home, "mine"), []byte("mine\n"), 0o600)
	_ = os.WriteFile(filepath.Join(beside, "sentinel"), []byte("not yours\n"), 0o600)
	// A service of the host's on the loopback (another sandbox's proxy, the agent's status page).
	hostService, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer hostService.Close()
	hostPort := hostService.Addr().(*net.TCPAddr).Port
	// The runner's profile, and a desktop job's, with its services.
	for kind, services := range map[string][]string{"runner": runnerServices, "desktop job": append(slices.Clone(runnerServices), desktopServices...)} {
		text, err := Render(Profile{Home: home, ProxyPort: 41001, HostPorts: []int{22, hostPort}, Reads: systemReads("/nowhere", "/nowhere"), Services: services})
		if err != nil {
			t.Fatal(err)
		}
		profile := filepath.Join(root, "profile.sb")
		_ = os.WriteFile(profile, []byte(text), 0o644)
		run := func(argv ...string) (string, error) {
			output, err := exec.Command("/usr/bin/sandbox-exec", append([]string{"-f", profile}, argv...)...).CombinedOutput()
			return string(output), err
		}
		if output, err := run("/bin/sh", "-c", "cat "+filepath.Join(home, "mine")+" && echo x > "+filepath.Join(home, "written")); err != nil || output != "mine\n" {
			t.Fatalf("%s: the home's file: %q %v", kind, output, err)
		}
		// Every shell's here-document works with the run's temporary folder (temporaryEnv): zsh's goes
		// to /tmp, which the profile does not write, without it.
		for _, shell := range []string{"/bin/zsh", "/bin/bash", "/bin/sh"} {
			command := exec.Command("/usr/bin/sandbox-exec", "-f", profile, shell, "-c", "cat <<'EOF'\nkept\nEOF")
			command.Env = append([]string{"HOME=" + home, "PATH=" + searchPath}, temporaryEnv(home)...)
			// As a run's commands do, in a folder of the home: macOS's bash, with /tmp denied, falls
			// back to the working folder.
			command.Dir = home
			if output, err := command.CombinedOutput(); err != nil || string(output) != "kept\n" {
				t.Fatalf("%s: a here-document in %s: %q %v", kind, shell, output, err)
			}
		}
		// The root certificates the runner's variables name are readable (caBundleEnv).
		if output, err := run("/bin/cat", caBundle); err != nil || !strings.Contains(output, "BEGIN CERTIFICATE") {
			t.Fatalf("%s: the CA bundle: %v", kind, err)
		}
		if output, err := run("/bin/cat", filepath.Join(beside, "sentinel")); err == nil || strings.Contains(output, "not yours") {
			t.Fatalf("%s: the file beside the home was read: %q", kind, output)
		}
		if output, err := run("/bin/sh", "-c", "echo x > "+filepath.Join(beside, "written")); err == nil {
			t.Fatalf("%s: a file beside the home was written: %q", kind, output)
		}
		if output, err := run("/usr/bin/nc", "-z", "-w", "2", "127.0.0.1", "22"); err == nil {
			t.Fatalf("%s: the loopback's port 22 was reached: %q", kind, output)
		}
		if output, err := run("/usr/bin/nc", "-z", "-w", "2", "127.0.0.1", strconv.Itoa(hostPort)); err == nil {
			t.Fatalf("%s: the host's service on the loopback was reached: %q", kind, output)
		}
		if output, err := run("/usr/bin/nc", "-z", "-w", "2", "1.1.1.1", "443"); err == nil {
			t.Fatalf("%s: a host off the machine was reached: %q", kind, output)
		}
		// A server of the sandbox's own listens on the loopback, IPv4 and IPv6, and is reached there
		// (Mix's build lock, a test or dev server).
		for _, address := range []string{"127.0.0.1", "::1"} {
			port := strconv.Itoa(freePorts(t).First)
			serve := "/usr/bin/nc -l " + address + " " + port + " & sleep 0.5; echo own | /usr/bin/nc -w 2 " + address + " " + port + "; wait"
			if output, err := run("/bin/sh", "-c", serve); err != nil || !strings.Contains(output, "own") {
				t.Fatalf("%s: a server of its own on %s: %q %v", kind, address, output, err)
			}
		}
		// Nothing starts outside the profile: no launchd job, no app, no Apple Event, no keychain.
		label := "com.symphony.sandbox-test." + strconv.Itoa(os.Getpid())
		t.Cleanup(func() { _ = exec.Command("/bin/launchctl", "remove", label).Run() })
		for _, escape := range [][]string{
			{"/bin/launchctl", "submit", "-l", label, "--", "/usr/bin/touch", filepath.Join(beside, "escaped")},
			{"/usr/bin/open", "-g", "-a", "/System/Applications/Calculator.app"},
			{"/usr/bin/osascript", "-e", `tell application "Finder" to count windows`},
			{"/usr/bin/security", "find-generic-password", "-s", "symphony-sandbox-test-none", "-w"},
		} {
			if output, err := run(escape...); err == nil {
				t.Fatalf("%s: %v ran: %q", kind, escape, output)
			}
		}
		if _, err := os.Stat(filepath.Join(beside, "escaped")); err == nil {
			t.Fatalf("%s: a launchd job ran outside the profile", kind)
		}
	}
}

func TestStartRunnerStartsItAsTheUserUnderTheProfileWithOnlyTheRunsVariables(t *testing.T) {
	f := newFixture(t)
	t.Setenv("AGENT_ONLY_SECRET", "host-value")
	box, err := f.driver.Create(context.Background(), spec(t))
	if err != nil {
		t.Fatal(err)
	}
	f.resetArgv()
	tree := strings.Repeat("a", 40)
	start := sandbox.RunStart{Spec: []byte(`{"run_id":"run-1"}`), Env: map[string]string{"SYMPHONY_RUN_TOKEN": "rt-value", "CLAUDE_CODE_OAUTH_TOKEN": "oauth-value"}, RunnerTree: tree, ClaudeCodeVersion: "2.1.337"}
	if err := f.driver.StartRunner(context.Background(), box, start); err != nil {
		t.Fatal(err)
	}
	env := waitFor(t, filepath.Join(f.state, "env"))
	home := filepath.Join(f.driver.HomeRoot, user)
	argv := f.argv(t)
	// The runner's launch; its end's pkill may come after it.
	launch := ""
	for _, line := range argv {
		if strings.HasPrefix(line, "launchctl asuser") {
			launch = line
		}
	}
	matches, _ := filepath.Glob(filepath.Join(home, ".symphony-spec-*.json"))
	if len(matches) != 1 {
		t.Fatalf("spec files %v", matches)
	}
	want := "launchctl asuser 501 /opt/symphony/symphony-agent as-user 501 501 -- " + f.driver.Tools.Taskpolicy + " -c utility " +
		f.driver.Tools.SandboxExec + " -f " + filepath.Join(f.driver.ControlRoot, ticket+".sb") +
		// The runtime cache's version lists are copied into the user's mise cache first.
		" /bin/sh -c " + runnerScript + " runner " + f.driver.MiseShared +
		" /opt/symphony/runners/" + tree + "/bin/symphony_runner start --spec " + matches[0] + " --control " + filepath.Join(f.driver.ControlRoot, ticket, "control.sock")
	if launch != want {
		t.Fatalf("launch\n%s\nwant\n%s", launch, want)
	}
	if !contains(argv, "fchown 501:501 "+matches[0]) {
		t.Fatalf("the spec is not the user's: %v", argv)
	}
	if info, _ := os.Stat(matches[0]); info.Mode().Perm() != 0o600 {
		t.Fatalf("spec mode %v", info.Mode())
	}
	for _, line := range argv {
		if strings.Contains(line, "rt-value") || strings.Contains(line, "oauth-value") {
			t.Fatalf("a value on a command line: %q", line)
		}
	}
	for _, want := range []string{"SYMPHONY_RUN_TOKEN=rt-value", "CLAUDE_CODE_OAUTH_TOKEN=oauth-value", "HOME=" + home, "USER=" + user, "TMPDIR=" + f.driver.temporary(ticket),
		// zsh's own temporary files (a here-document's) go there too.
		"TMPPREFIX=" + f.driver.temporary(ticket) + "/zsh",
		// The roots by file: the profile does not reach securityd.
		"HEX_CACERTS_PATH=/etc/ssl/cert.pem", "SSL_CERT_FILE=/etc/ssl/cert.pem",
		// The loopback is reached straight, not through the proxy.
		"NO_PROXY=localhost,127.0.0.1,::1", "no_proxy=localhost,127.0.0.1,::1"} {
		if !strings.Contains(env, want+"\n") {
			t.Fatalf("no %s in\n%s", want, env)
		}
	}
	if !strings.Contains(env, "\nPATH=/opt/symphony/runners/"+tree+"/bin:/opt/symphony/runners/claude-code-2.1.337/bin:") {
		t.Fatalf("the release's bin/ is not first on the PATH:\n%s", env)
	}
	if !strings.Contains(env, "HTTPS_PROXY=http://127.0.0.1:") || strings.Contains(env, "AGENT_ONLY_SECRET") {
		t.Fatalf("env\n%s", env)
	}
	if err := f.driver.StartRunner(context.Background(), box, sandbox.RunStart{Env: map[string]string{"A=B": "x"}, RunnerTree: tree, ClaudeCodeVersion: "2.1.337"}); err == nil {
		t.Fatal("a bad variable name was passed")
	}
	if err := f.driver.StartRunner(context.Background(), box, sandbox.RunStart{RunnerTree: "../runner"}); err == nil {
		t.Fatal("a runner tree that is not one was started")
	}
	if err := f.driver.StartRunner(context.Background(), box, sandbox.RunStart{RunnerTree: tree, ClaudeCodeVersion: "../2.1.337"}); err == nil {
		t.Fatal("a Claude Code version that is not one was started")
	}
}

func waitFor(t *testing.T, path string) string {
	t.Helper()
	for deadline := time.Now().Add(5 * time.Second); time.Now().Before(deadline); time.Sleep(10 * time.Millisecond) {
		if data, err := os.ReadFile(path); err == nil && len(data) > 0 {
			return string(data)
		}
	}
	t.Fatalf("no %s", path)
	return ""
}

// listen stands for the runner: it listens on the control socket and hands over each line.
func listen(t *testing.T, f *fixture) chan string {
	t.Helper()
	listener, err := net.Listen("unix", filepath.Join(f.driver.ControlRoot, ticket, "control.sock"))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { listener.Close() })
	lines := make(chan string, 4)
	go func() {
		for {
			connection, err := listener.Accept()
			if err != nil {
				return
			}
			line, _ := bufio.NewReader(connection).ReadString('\n')
			connection.Close()
			if line != "" {
				lines <- line
			}
		}
	}()
	return lines
}

func TestDeliverStopAndHealthGoThroughTheControlSocket(t *testing.T) {
	f := newFixture(t)
	box := sandbox.Sandbox{Key: ticket}
	if state, err := f.driver.Health(context.Background(), box); err != nil || state != sandbox.StateMissing {
		t.Fatalf("before: %s %v", state, err)
	}
	if _, err := f.driver.Create(context.Background(), spec(t)); err != nil {
		t.Fatal(err)
	}
	if state, _ := f.driver.Health(context.Background(), box); state != sandbox.StateIdle {
		t.Fatalf("no runner: %s", state)
	}
	if err := f.driver.Stop(context.Background(), box); err != nil {
		t.Fatalf("stop without a runner: %v", err)
	}
	listen(t, f)
	if state, _ := f.driver.Health(context.Background(), box); state != sandbox.StateRunning {
		t.Fatalf("runner: %s", state)
	}
}

func TestDeliverAndStopWriteTheRunnersLines(t *testing.T) {
	f := newFixture(t)
	box, err := f.driver.Create(context.Background(), spec(t))
	if err != nil {
		t.Fatal(err)
	}
	lines := listen(t, f)
	if err := f.driver.Deliver(context.Background(), box, sandbox.ControlMessage{Type: sandbox.ControlAnswer, QuestionID: "q-1", Answer: json.RawMessage(`{"text":"yes"}`)}); err != nil {
		t.Fatal(err)
	}
	if line := <-lines; line != `{"type":"answer","question_id":"q-1","answer":{"text":"yes"}}`+"\n" {
		t.Fatalf("answer %q", line)
	}
	f.resetArgv()
	if err := f.driver.Stop(context.Background(), box); err != nil {
		t.Fatal(err)
	}
	if line := <-lines; line != `{"type":"stop"}`+"\n" {
		t.Fatalf("stop %q", line)
	}
	// Stop keeps the sandbox: nothing ran but the question whose the socket is, and the home is there.
	for _, line := range f.argv(t) {
		if !strings.HasPrefix(line, "id ") {
			t.Fatalf("stop ran %s", line)
		}
	}
	if _, err := os.Stat(filepath.Join(f.driver.HomeRoot, user)); err != nil {
		t.Fatal(err)
	}
}

func TestRemoveCancelsTheRunnerAndDeletesTheUserAndItsHome(t *testing.T) {
	f := newFixture(t)
	box, err := f.driver.Create(context.Background(), spec(t))
	if err != nil {
		t.Fatal(err)
	}
	port, _ := os.ReadFile(filepath.Join(f.driver.StateRoot, ticket, "proxy-port"))
	address := "127.0.0.1:" + strings.TrimSpace(string(port))
	lines := listen(t, f)
	// A desktop job's profile goes with it; other tickets' profiles, whose names start alike, stay.
	desktopProfile := filepath.Join(f.driver.ControlRoot, ticket+"@desktop-build.sb")
	others := []string{filepath.Join(f.driver.ControlRoot, ticket+"0.sb"), filepath.Join(f.driver.ControlRoot, ticket+".x.sb"), filepath.Join(f.driver.ControlRoot, ticket+".x@desktop-build.sb")}
	for _, path := range append([]string{desktopProfile}, others...) {
		if err := os.WriteFile(path, []byte("(version 1)"), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	f.resetArgv()
	if err := f.driver.Remove(context.Background(), box); err != nil {
		t.Fatal(err)
	}
	for _, path := range others {
		if _, err := os.Stat(path); err != nil {
			t.Fatalf("another ticket's profile went: %v", err)
		}
	}
	if line := <-lines; line != `{"type":"cancel"}`+"\n" {
		t.Fatalf("cancel %q", line)
	}
	argv := f.argv(t)
	for _, want := range []string{"pkill -KILL -U 501", "sysadminctl -deleteUser " + user, "dscl . -delete /Groups/" + user} {
		if !contains(argv, want) {
			t.Fatalf("no %q in %v", want, argv)
		}
	}
	for _, gone := range []string{filepath.Join(f.driver.HomeRoot, user), filepath.Join(f.driver.ControlRoot, ticket), filepath.Join(f.driver.StateRoot, ticket), filepath.Join(f.driver.ControlRoot, ticket+".sb"), desktopProfile} {
		if _, err := os.Lstat(gone); !os.IsNotExist(err) {
			t.Fatalf("%s is still there", gone)
		}
	}
	if f.proxy.ListenerAllows(address, "api.anthropic.com:443") {
		t.Fatal("the egress listener is kept")
	}
	// Removed again: nothing to delete.
	f.resetArgv()
	if err := f.driver.Remove(context.Background(), box); err != nil {
		t.Fatal(err)
	}
	if count(f.argv(t), "sysadminctl") != 0 {
		t.Fatalf("deleted again: %v", f.argv(t))
	}
}

// The agent stopped in the middle of a removal: the user's record is gone, and nothing after it was done.
func TestARemovalCutShortLeavesNothingOnceRunAgain(t *testing.T) {
	f := newFixture(t)
	box, err := f.driver.Create(context.Background(), spec(t))
	if err != nil {
		t.Fatal(err)
	}
	cut := filepath.Join(f.state, "delete-cut")
	if err := os.WriteFile(cut, nil, 0o644); err != nil {
		t.Fatal(err)
	}
	if err := f.driver.Remove(context.Background(), box); err == nil {
		t.Fatal("the cut removal says it is done")
	}
	if err := os.Remove(cut); err != nil {
		t.Fatal(err)
	}
	group, home := filepath.Join(f.state, "groups", user), filepath.Join(f.driver.HomeRoot, user)
	for _, left := range []string{group, home} {
		if _, err := os.Stat(left); err != nil {
			t.Fatalf("the cut came too late: %v", err)
		}
	}
	// The next agent knows nothing of the sandbox but its name.
	d := f.driver
	next := &Driver{Proxy: d.Proxy, Desktop: d.Desktop, Tools: d.Tools, HomeRoot: d.HomeRoot, ControlRoot: d.ControlRoot, StateRoot: d.StateRoot,
		TempRoot: d.TempRoot, EvidenceRoot: d.EvidenceRoot, Log: d.Log, DialControl: d.DialControl}
	t.Cleanup(next.Close)
	if err := next.Remove(context.Background(), sandbox.Sandbox{Key: box.Key}); err != nil {
		t.Fatal(err)
	}
	for _, gone := range []string{group, home, filepath.Join(f.driver.ControlRoot, ticket), filepath.Join(f.driver.StateRoot, ticket), filepath.Join(f.driver.ControlRoot, ticket+".sb"), f.driver.temporary(ticket)} {
		if _, err := os.Lstat(gone); !os.IsNotExist(err) {
			t.Errorf("%s is still there", gone)
		}
	}
}

func TestOnlyASandboxUserIsEverDeleted(t *testing.T) {
	f := newFixture(t)
	for _, name := range []string{"admin", "root", "symphony-runner", "symphony-run-", "symphony-run-../admin"} {
		if err := f.driver.deleteUser(context.Background(), name); err == nil {
			t.Fatalf("%s was deleted", name)
		}
		if err := f.driver.deleteGroup(context.Background(), name); err == nil {
			t.Fatalf("%s's group was deleted", name)
		}
	}
	if argv := f.argv(t); len(argv) != 1 || argv[0] != "" {
		t.Fatalf("ran %v", argv)
	}
	if err := f.driver.Remove(context.Background(), sandbox.Sandbox{Key: "../admin"}); err == nil {
		t.Fatal("an unsafe ticket was removed")
	}
}

// A group number another group has is never shared: the sandbox is not made.
func TestAUserWhoseGroupNumberIsTakenIsNotMadeASandbox(t *testing.T) {
	f := newFixture(t)
	if err := os.WriteFile(filepath.Join(f.state, "groups-taken"), []byte("someone\t\tPrimaryGroupID = (\n    501\n)\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	if _, err := f.driver.Create(context.Background(), spec(t)); err == nil || !strings.Contains(err.Error(), "group 501") {
		t.Fatalf("made: %v", err)
	}
	if contains(f.argv(t), "dscl . -create /Users/"+user+" PrimaryGroupID 501") {
		t.Fatal("the user joined another's group")
	}
}

func TestTheRunnerAsksForADesktopJobOnTheSocketBesideItsControlSocket(t *testing.T) {
	f := newFixture(t)
	if _, err := f.driver.Create(context.Background(), spec(t)); err != nil {
		t.Fatal(err)
	}
	socket := filepath.Join(f.driver.ControlRoot, ticket, "desktop.sock")
	client := &http.Client{Transport: &http.Transport{DialContext: func(ctx context.Context, _, _ string) (net.Conn, error) {
		var dialer net.Dialer
		return dialer.DialContext(ctx, "unix", socket)
	}}}
	home := filepath.Join(f.driver.HomeRoot, user)
	repo := filepath.Join(home, "repo")
	project := filepath.Join(repo, "macos", "UITests", "W.xcodeproj")
	if err := os.MkdirAll(project, 0o700); err != nil {
		t.Fatal(err)
	}
	macos := filepath.Join(repo, "macos")
	post := func(body string) (int, desktop.Result) {
		response, err := client.Post("http://desktop/run/desktop", "application/json", strings.NewReader(body))
		if err != nil {
			t.Fatal(err)
		}
		defer response.Body.Close()
		var result desktop.Result
		_ = json.NewDecoder(response.Body).Decode(&result)
		return response.StatusCode, result
	}
	job := func(argv string) string { return `{"argv":` + argv + `,"cwd":"` + macos + `","timeout":60}` }
	status, result := post(job(`["xcodebuild","test","-project","UITests/W.xcodeproj","-scheme","W","-only-testing:W/QaKeyTests"]`))
	state := filepath.Join(resolve(home), ".symphony-desktop")
	folders := " -derivedDataPath " + state + "/DerivedData -clonedSourcePackagesDirPath " + state + "/SourcePackages" +
		" -packageCachePath " + state + "/PackageCache"
	buildProfile := filepath.Join(f.driver.ControlRoot, ticket+"@desktop-build.sb")
	// The build as the sandbox's user under its profile, then the tests on the run file it made as
	// symphony-desktop, under no profile.
	// Each enters the job's folder as its own user (--dir): root never does.
	inFolder := " --dir " + resolve(macos) + " -- "
	want := "desktop build: asuser 501 /opt/symphony/symphony-agent as-user 501 501" + inFolder + f.driver.Tools.SandboxExec + " -f " + buildProfile +
		" /usr/bin/xcodebuild build-for-testing" + folders + " -project UITests/W.xcodeproj -scheme W -destination platform=macOS\n" +
		"desktop job: asuser 502 /opt/symphony/symphony-agent as-user 502 20" + inFolder + "/usr/bin/xcodebuild test-without-building" + folders +
		" -only-testing:W/QaKeyTests -destination platform=macOS -xctestrun " + state + "/DerivedData/Build/Products/W_macosx27.0-arm64.xctestrun\n"
	if status != http.StatusOK || result.Output != want || result.Status != 0 {
		t.Fatalf("%d %+v\nwant %q", status, result, want)
	}
	// Nothing of the desktop user's home is read or written (derived data and packages are the
	// sandbox's own), no other loopback port than the sandbox's proxy, and the simulators' and test
	// manager's services besides the runner's.
	profile, err := os.ReadFile(buildProfile)
	if err != nil {
		t.Fatal(err)
	}
	for _, want := range []string{
		"(deny default)",
		`(allow file-write* (subpath "` + resolve(home) + `") (subpath "` + resolve("/var/folders") + `"))`,
		`(global-name "com.apple.CoreSimulator.CoreSimulatorService")`,
		`(global-name "com.apple.PowerManagement.control")`,
		"(allow pseudo-tty)",
		`(remote ip "localhost:47100")`,
	} {
		if !strings.Contains(string(profile), want) {
			t.Fatalf("no %s in\n%s", want, profile)
		}
	}
	desktopHome := filepath.Join(f.driver.HomeRoot, "symphony-desktop")
	for _, refused := range []string{desktopHome + "/", desktopHome + `"`, `"/Library"`, `"/Applications"`, `"*:`} {
		if strings.Contains(string(profile), refused) {
			t.Fatalf("%s in\n%s", refused, profile)
		}
	}
	// A HOME the profile allows, the one Foundation takes; a TMPDIR beside it, both made with the
	// home; the roots by file and the loopback straight, as the runner's. The build's user is the
	// sandbox's, the tests' symphony-desktop.
	for file, user := range map[string]string{"build-env": "symphony-run-formbricks-SY-1", "env": "symphony-desktop"} {
		env, _ := os.ReadFile(filepath.Join(f.state, file))
		for _, want := range []string{"\nHOME=" + filepath.Join(state, "home"), "USER=" + user, "CFFIXED_USER_HOME=" + filepath.Join(state, "home"),
			"TMPDIR=" + filepath.Join(state, "tmp"), "TMPPREFIX=" + filepath.Join(state, "tmp", "zsh"), "SSL_CERT_FILE=/etc/ssl/cert.pem", "HEX_CACERTS_PATH=/etc/ssl/cert.pem", "NO_PROXY=localhost,127.0.0.1,::1"} {
			if !strings.Contains(string(env), want+"\n") {
				t.Fatalf("no %s in %s %s", want, file, env)
			}
		}
	}
	for _, dir := range []string{"home", "tmp"} {
		if info, err := os.Stat(filepath.Join(state, dir)); err != nil || !info.IsDir() {
			t.Fatalf("no %s folder: %v", dir, err)
		}
	}
	// An older runner names the OS grants its suite's tests used to get: the field is ignored.
	older := strings.Replace(job(`["xcodebuild","test","-project","UITests/W.xcodeproj","-scheme","W"]`), `"timeout":60`, `"timeout":60,"grants":["accessibility","screen-capture"]`, 1)
	if status, result := post(older); status != http.StatusOK || result.Status != 0 {
		t.Fatalf("a job that names grants: %d %+v", status, result)
	}
	// xcodebuild test on a project in the sandbox's repo, by name or path, with the options a window
	// test passes, each to the part that takes it; the project by a path from the job's folder or
	// from the root; the run file of the scheme and test plan.
	products := filepath.Join(state, "DerivedData", "Build", "Products")
	_ = os.WriteFile(filepath.Join(products, "W_Plan_macosx27.0-arm64.xctestrun"), nil, 0o644)
	for argv, ran := range map[string][2]string{
		`["/usr/bin/xcodebuild","test","-project","` + project + `","-scheme","W","-destination","platform=macOS","-quiet"]`: {
			"build-for-testing" + folders + " -project " + project + " -scheme W -destination platform=macOS -quiet",
			"test-without-building" + folders + " -destination platform=macOS -xctestrun " + products + "/W_macosx27.0-arm64.xctestrun"},
		`["xcodebuild","test","-project","UITests/W.xcodeproj","-scheme","W","-testPlan","Plan"]`: {
			"build-for-testing" + folders + " -project UITests/W.xcodeproj -scheme W -testPlan Plan -destination platform=macOS",
			"test-without-building" + folders + " -destination platform=macOS -xctestrun " + products + "/W_Plan_macosx27.0-arm64.xctestrun"},
		`["xcodebuild","test","-project","UITests/W.xcodeproj","-only-testing","W/QaKeyTests","-skip-testing:W/HomeTests","-configuration","Debug"]`: {
			"build-for-testing" + folders + " -project UITests/W.xcodeproj -configuration Debug -destination platform=macOS",
			"test-without-building" + folders + " -only-testing W/QaKeyTests -skip-testing:W/HomeTests -destination platform=macOS -xctestrun " + products + "/W_"},
	} {
		status, result := post(job(argv))
		lines := strings.Split(strings.TrimSuffix(result.Output, "\n"), "\n")
		if status != http.StatusOK || len(lines) != 2 || !strings.HasSuffix(lines[0], ".sb /usr/bin/xcodebuild "+ran[0]) ||
			!strings.Contains(lines[1], " -- /usr/bin/xcodebuild "+ran[1]) {
			t.Fatalf("%s: %d %+v\nwant %s", argv, status, result, ran)
		}
	}
	// A build that fails is the job's result; one that made no run file of the scheme fails it too.
	_ = os.WriteFile(filepath.Join(f.state, "build-fails"), nil, 0o644)
	if status, result := post(job(`["xcodebuild","test","-project","UITests/W.xcodeproj","-scheme","W"]`)); status != http.StatusOK || result.Status != 65 || result.Output != "build failed\n" {
		t.Fatalf("%d %+v", status, result)
	}
	_ = os.Remove(filepath.Join(f.state, "build-fails"))
	_ = os.RemoveAll(products)
	_ = os.MkdirAll(products, 0o755)
	_ = os.Symlink(filepath.Join(f.driver.HomeRoot, "admin.xctestrun"), filepath.Join(products, "Out_x.xctestrun"))
	_ = os.WriteFile(filepath.Join(f.state, "no-run"), nil, 0o644)
	for _, scheme := range []string{"Out", "W"} {
		status, result := post(job(`["xcodebuild","test","-project","UITests/W.xcodeproj","-scheme","` + scheme + `"]`))
		if status != http.StatusOK || result.Status != 1 || !strings.Contains(result.Output, "the build made nothing to run") {
			t.Fatalf("%s: %d %+v", scheme, status, result)
		}
	}

	// No shell or interpreter, no other tool or xcodebuild action, no project outside the sandbox's
	// repo (by its path, by climbing out of the folder, or by a link in the home), no workspace or
	// prebuilt test run in its place, no option an end-to-end test does not pass, and no line that sets
	// the sandbox's own folders itself.
	outside := filepath.Join(f.driver.HomeRoot, "symphony-desktop", "W.xcodeproj")
	_ = os.MkdirAll(outside, 0o755)
	_ = os.Symlink(outside, filepath.Join(macos, "Out.xcodeproj"))
	for _, argv := range []string{
		`["sh","-c","id"]`, `["/bin/sh","Tests/qa-appearance-test.sh"]`, `["python3","-I","Tests/qa-key-test.py"]`, `["/usr/bin/python3","t.py"]`,
		`["swift","test"]`, `["xcrun","simctl","list"]`, `["xcrun","xcodebuild","test","-project","UITests/W.xcodeproj"]`, `["/tmp/xcodebuild","test","-project","UITests/W.xcodeproj"]`, `["ls"]`,
		`["xcodebuild"]`, `["xcodebuild","build","-project","UITests/W.xcodeproj"]`, `["xcodebuild","test"]`, `["xcodebuild","test","-scheme","W"]`,
		`["xcodebuild","-project","UITests/W.xcodeproj","test"]`, `["xcodebuild","test","-project","UITests/W.xcodeproj","build"]`,
		`["xcodebuild","test","-project","` + outside + `"]`, `["xcodebuild","test","-project","../../../../Users/symphony-desktop/W.xcodeproj"]`,
		`["xcodebuild","test","-project","Out.xcodeproj"]`, `["xcodebuild","test","-project","UITests/None.xcodeproj"]`, `["xcodebuild","test","-project"]`,
		`["xcodebuild","test","-project","UITests/W.xcodeproj","-project","UITests/W.xcodeproj"]`,
		`["xcodebuild","test","-project","UITests/W.xcodeproj","-workspace","/tmp/w.xcworkspace"]`,
		`["xcodebuild","test","-project","UITests/W.xcodeproj","-xctestrun","/tmp/w.xctestrun"]`,
		`["xcodebuild","test","-project","UITests/W.xcodeproj","-resultBundlePath","/tmp/r"]`,
		`["xcodebuild","test","-project","UITests/W.xcodeproj","OTHER_LDFLAGS=-Wl,-x"]`,
		`["xcodebuild","test","-project","UITests/W.xcodeproj","-derivedDataPath","/Users/symphony-desktop/Library/Developer/Xcode/DerivedData"]`,
		`["xcodebuild","test","-project","UITests/W.xcodeproj","-packageCachePath=/tmp/p"]`,
	} {
		if status, result := post(job(argv)); status != http.StatusUnprocessableEntity {
			t.Fatalf("%s: %d %+v", argv, status, result)
		}
	}

	// A folder outside the home, by its path or by a link in the home, is refused.
	_ = os.Symlink(filepath.Join(f.driver.HomeRoot, "admin"), filepath.Join(home, "out"))
	for _, cwd := range []string{"/Users/admin", home + "/../admin", f.driver.HomeRoot, home + "/out", home + "/none"} {
		body := `{"argv":["xcodebuild","test","-project","` + project + `"],"cwd":"` + cwd + `","timeout":60}`
		if status, _ := post(body); status != http.StatusUnprocessableEntity {
			t.Fatalf("cwd %s: %d", cwd, status)
		}
	}
}

// A desktop job runs only as symphony-desktop: with anyone else at the desktop, or no one, it is
// refused, and nothing runs.
func TestADesktopJobIsRefusedWhenTheDesktopIsNotSymphonyDesktops(t *testing.T) {
	f := newFixture(t)
	if _, err := f.driver.Create(context.Background(), spec(t)); err != nil {
		t.Fatal(err)
	}
	macos := filepath.Join(f.driver.HomeRoot, user, "repo", "macos")
	if err := os.MkdirAll(filepath.Join(macos, "UITests", "W.xcodeproj"), 0o700); err != nil {
		t.Fatal(err)
	}
	request := desktop.Request{Argv: []string{"xcodebuild", "test", "-project", "UITests/W.xcodeproj"}, Cwd: macos, Timeout: 60}
	for console, why := range map[string]string{
		"admin":       `the desktop belongs to "admin", not symphony-desktop: desktop jobs run only as symphony-desktop`,
		"loginwindow": "no one is logged in at the desktop",
	} {
		_ = os.WriteFile(filepath.Join(f.state, "console"), []byte(console+"\n"), 0o644)
		f.resetArgv()
		if _, err := f.driver.prepareDesktopJob(ticket)(request); err == nil || err.Error() != why {
			t.Fatalf("%s at the desktop: %v", console, err)
		}
		if count(f.argv(t), "launchctl") != 0 {
			t.Fatalf("%s at the desktop: a job ran", console)
		}
	}
}

// symphony-desktop gets nothing on the home itself when it is made, only what is made in it later
// inherits its entry: no desktop job's test code reaches a sandbox's home but its own job's.
func TestTheHomeIsNotOpenToSymphonyDesktopWhenItIsMade(t *testing.T) {
	f := newFixture(t)
	if _, err := f.driver.Create(context.Background(), spec(t)); err != nil {
		t.Fatal(err)
	}
	home := filepath.Join(f.driver.HomeRoot, user)
	for _, line := range f.argv(t) {
		if strings.HasPrefix(line, "chmod +a user:symphony-desktop") && line != "chmod +a "+f.driver.desktopInherited()[0]+" "+home &&
			line != "chmod +a "+f.driver.desktopInherited()[1]+" "+home {
			t.Fatalf("symphony-desktop is given the home: %q", line)
		}
	}
	// Folders' rights for folders; files' without execute (search), for files, carried down through the folders.
	if want := []string{
		"user:symphony-desktop allow list,add_file,search,add_subdirectory,delete_child,readattr,writeattr,readextattr,writeextattr,readsecurity,directory_inherit,only_inherit",
		"user:symphony-desktop allow list,add_file,add_subdirectory,readattr,writeattr,readextattr,writeextattr,readsecurity,file_inherit,directory_inherit,only_inherit",
	}; !slices.Equal(f.driver.desktopInherited(), want) {
		t.Fatalf("inherited entries %q", f.driver.desktopInherited())
	}
	if f.driver.desktopOpen() != "user:symphony-desktop allow list,add_file,search,add_subdirectory,delete_child,readattr,writeattr,readextattr,writeextattr,readsecurity" {
		t.Fatalf("job entry %q", f.driver.desktopOpen())
	}
}

// symphony-desktop is given the sandbox's home when its desktop job holds the lock, and it is taken
// back when the job ends, whatever the job answers.
func TestADesktopJobOpensItsHomeOnlyWhileItRuns(t *testing.T) {
	f := newFixture(t)
	if _, err := f.driver.Create(context.Background(), spec(t)); err != nil {
		t.Fatal(err)
	}
	home := resolve(filepath.Join(f.driver.HomeRoot, user))
	macos := filepath.Join(home, "repo", "macos")
	if err := os.MkdirAll(filepath.Join(macos, "UITests", "W.xcodeproj"), 0o700); err != nil {
		t.Fatal(err)
	}
	request := desktop.Request{Argv: []string{"xcodebuild", "test", "-project", "UITests/W.xcodeproj"}, Cwd: macos, Timeout: 60}
	// Each look at what the desktop user runs (the sweep before the job, the end of its leftovers after) is a line.
	f.driver.DesktopProcesses = func(context.Context) ([]desktop.Process, error) {
		argv, err := os.OpenFile(filepath.Join(f.state, "argv"), os.O_WRONLY|os.O_APPEND, 0)
		if err != nil {
			return nil, err
		}
		defer argv.Close()
		_, err = argv.WriteString("desktop processes listed\n")
		return nil, err
	}
	f.resetArgv()
	job, err := f.driver.prepareDesktopJob(ticket)(request)
	if err != nil {
		t.Fatal(err)
	}
	if count(f.argv(t), "chmod") != 0 {
		t.Fatalf("the home was opened before the job held the lock:\n%s", strings.Join(f.argv(t), "\n"))
	}
	if _, err := f.driver.Desktop.Run(context.Background(), job); err != nil {
		t.Fatal(err)
	}
	// The hand-back runs once the job answered, holding the home.
	settled(t, f.driver, home)
	var order []string
	for _, line := range f.argv(t) {
		switch {
		case line == "desktop processes listed":
			order = append(order, "processes")
		case line == "chmod +a "+f.driver.desktopOpen()+" "+home:
			order = append(order, "open")
		case line == "chmod -a "+f.driver.desktopOpen()+" "+home:
			order = append(order, "close")
		case line == "chmod +a "+f.driver.desktopInherited()[0]+" "+home:
			order = append(order, "inherited again")
		case line == "chmod +a "+f.driver.desktopInherited()[1]+" "+home:
			order = append(order, "files' inherited again")
		case line == "handover 502 to 501:501 "+home:
			order = append(order, "hand back")
		case strings.HasPrefix(line, "launchctl asuser") && strings.Contains(line, " build-for-testing "):
			order = append(order, "build")
		case strings.HasPrefix(line, "launchctl asuser") && strings.HasSuffix(line, "/swift -"):
			order = append(order, "screen")
		case strings.HasPrefix(line, "launchctl asuser"):
			order = append(order, "job")
		case strings.HasPrefix(line, "chmod"):
			t.Fatalf("another grant: %q", line)
		}
	}
	// The screen is set once the build is done and the job holds the lock. The build runs before the home is opened: the desktop user never holds it while it builds.
	// What the job left is ended before the home is taken back, and what the desktop user made is the sandbox user's
	// again once the home is taken back, the lock given back.
	if strings.Join(order, " ") != "build processes screen open job processes close inherited again files' inherited again hand back" {
		t.Fatalf("%v\n%s", order, strings.Join(f.argv(t), "\n"))
	}

	// What an earlier pass left is swept first: while it cannot be said to be gone, the job does not run.
	f.driver.DesktopProcesses = func(context.Context) ([]desktop.Process, error) { return nil, errors.New("ps failed") }
	f.resetArgv()
	if _, err := f.driver.Desktop.Run(context.Background(), job); err == nil || !strings.Contains(err.Error(), "the desktop is still held: the processes of symphony-desktop could not be listed: ps failed") || count(f.argv(t), "chmod") != 0 {
		t.Fatalf("%v\n%s", err, strings.Join(f.argv(t), "\n"))
	}

	// Someone else came to the desktop between the job's check and its turn: the home stays closed.
	_ = os.WriteFile(filepath.Join(f.state, "console"), []byte("admin\n"), 0o644)
	f.resetArgv()
	if _, err := job.Open(); err == nil || count(f.argv(t), "chmod") != 0 {
		t.Fatalf("%v\n%s", err, strings.Join(f.argv(t), "\n"))
	}
}

// A home's next desktop job takes it only once the hand-back of the one before is done, before the desktop lock, and
// gives up when its wait ends: no walk gives away what a desktop job is making, and no hand-back keeps the desktop.
func TestAHomesNextDesktopJobWaitsForTheHandBack(t *testing.T) {
	f := newFixture(t)
	if _, err := f.driver.Create(context.Background(), spec(t)); err != nil {
		t.Fatal(err)
	}
	home := resolve(filepath.Join(f.driver.HomeRoot, user))
	hold, open := f.driver.openHome(user, home)
	after, err := hold(context.Background())
	if err != nil {
		t.Fatal(err)
	}
	closeHome, err := open()
	if err != nil {
		t.Fatal(err)
	}
	closeHome()
	nextHold, _ := f.driver.openHome(user, home)
	waiting, cancel := context.WithTimeout(context.Background(), 100*time.Millisecond)
	defer cancel()
	if _, err := nextHold(waiting); !errors.Is(err, context.DeadlineExceeded) {
		t.Fatalf("the next job took the home before the hand-back: %v", err)
	}
	held := make(chan func())
	go func() {
		nextAfter, err := nextHold(context.Background())
		if err != nil {
			t.Error(err)
		}
		held <- nextAfter
	}()
	select {
	case <-held:
		t.Fatal("the next job took the home before the hand-back")
	case <-time.After(100 * time.Millisecond):
	}
	f.resetArgv()
	after()
	nextAfter := <-held
	if !slices.ContainsFunc(f.argv(t), func(line string) bool { return strings.HasPrefix(line, "handover ") }) {
		t.Fatalf("not handed back:\n%s", strings.Join(f.argv(t), "\n"))
	}
	// A job that took the home and never opened it (refused at its open) hands nothing back, and gives the home up.
	f.resetArgv()
	nextAfter()
	if slices.ContainsFunc(f.argv(t), func(line string) bool { return strings.HasPrefix(line, "handover ") }) {
		t.Fatalf("handed back what was not opened:\n%s", strings.Join(f.argv(t), "\n"))
	}
	if again, err := nextHold(context.Background()); err != nil {
		t.Fatal(err)
	} else {
		again()
	}
}

// A job whose close could not take the home back hands nothing back: the desktop user may still make more there.
func TestAHomeNotTakenBackIsNotHandedBack(t *testing.T) {
	f := newFixture(t)
	if _, err := f.driver.Create(context.Background(), spec(t)); err != nil {
		t.Fatal(err)
	}
	home := resolve(filepath.Join(f.driver.HomeRoot, user))
	hold, open := f.driver.openHome(user, home)
	after, err := hold(context.Background())
	if err != nil {
		t.Fatal(err)
	}
	closeHome, err := open()
	if err != nil {
		t.Fatal(err)
	}
	_ = os.WriteFile(filepath.Join(f.state, "take-back-fails"), nil, 0o644)
	f.resetArgv()
	closeHome()
	after()
	if slices.ContainsFunc(f.argv(t), func(line string) bool { return strings.HasPrefix(line, "handover ") }) {
		t.Fatalf("handed back a home not taken back:\n%s", strings.Join(f.argv(t), "\n"))
	}
}

// settled waits until home is held by no one and handed back whole: no sweep goes on.
func settled(t *testing.T, d *Driver, home string) {
	t.Helper()
	for range 500 {
		state, release, err := d.takeHome(context.Background(), home)
		if err != nil {
			t.Fatal(err)
		}
		done := state.sweep == nil && !state.sweeper
		release()
		if done {
			return
		}
		time.Sleep(10 * time.Millisecond)
	}
	t.Fatalf("%s is still handed back", home)
}

// partsOf is a hand-back of a real tree, its parts each two names at most, which says what each gave in given.
func partsOf(given *[]string, mu *sync.Mutex) func(*beneath.Folder, int, int, int, beneath.Bound) (beneath.HandedOver, error) {
	return func(folder *beneath.Folder, from, uid, gid int, bound beneath.Bound) (beneath.HandedOver, error) {
		bound.Entries = 2
		walk, err := folder.HandOver(from, uid, gid, bound)
		mu.Lock()
		*given = append(*given, walk.Given...)
		mu.Unlock()
		return walk, err
	}
}

// On a real tree: a home past a part is handed back in parts by a sweeper, the home taken for each, so its jobs go
// between them. A job that opens the home during a sweep makes the sweep go over the whole home once more, so what it
// made before where the sweep had got to is handed back too. The home is held, and its state kept, by its path however it
// is named (a link to it).
func TestAHomeIsHandedBackInPartsUntilItIsAll(t *testing.T) {
	if runtime.GOOS != "darwin" {
		t.Skip("macOS's hand-back")
	}
	d := &Driver{Log: log.New(io.Discard, "", 0)}
	root := t.TempDir()
	home, link := filepath.Join(root, "home"), filepath.Join(root, "link")
	for _, name := range []string{"b", "c", "d", "e"} {
		if err := os.MkdirAll(filepath.Join(home, name), 0o755); err != nil {
			t.Fatal(err)
		}
	}
	if err := os.Symlink(home, link); err != nil {
		t.Fatal(err)
	}
	var mu sync.Mutex
	var given []string
	d.HandOver = partsOf(&given, &mu)
	me := account{name: "me", uid: strconv.Itoa(os.Getuid()), gid: strconv.Itoa(os.Getgid())}
	gave := func() string {
		mu.Lock()
		defer mu.Unlock()
		got := strings.Join(given, " ")
		given = nil
		return got
	}
	state, release, err := d.takeHome(context.Background(), link)
	if err != nil {
		t.Fatal(err)
	}
	d.handBack(home, state, me, me)
	if got := gave(); got != "b c" || state.sweep == nil || !state.sweeper {
		t.Fatalf("first part %q, %+v", got, state)
	}
	// A job opens the home between the parts, and makes a folder before where the sweep has got to.
	state.opens++
	if err := os.Mkdir(filepath.Join(home, "a"), 0o755); err != nil {
		t.Fatal(err)
	}
	release()
	settled(t, d, home)
	if got := gave(); got != "d e a b c d e" {
		t.Fatalf("the sweeper gave %q", got)
	}
}

// Jobs that take the home and hand back while a sweeper goes on, its last part among them: the sweep ends handed back
// whole, and no sweep is left without a sweeper.
func TestJobsBetweenASweepersPartsLeaveNoSweepBehind(t *testing.T) {
	if runtime.GOOS != "darwin" {
		t.Skip("macOS's hand-back")
	}
	d := &Driver{Log: log.New(io.Discard, "", 0)}
	home := t.TempDir()
	for i := range 20 {
		if err := os.Mkdir(filepath.Join(home, fmt.Sprintf("f%02d", i)), 0o755); err != nil {
			t.Fatal(err)
		}
	}
	var mu sync.Mutex
	var given []string
	d.HandOver = partsOf(&given, &mu)
	me := account{name: "me", uid: strconv.Itoa(os.Getuid()), gid: strconv.Itoa(os.Getgid())}
	var jobs sync.WaitGroup
	for job := range 30 {
		jobs.Add(1)
		go func() {
			defer jobs.Done()
			time.Sleep(time.Duration(job) * time.Millisecond)
			state, release, err := d.takeHome(context.Background(), home)
			if err != nil {
				t.Error(err)
				return
			}
			if job%3 == 0 {
				state.opens++
			}
			d.handBack(home, state, me, me)
			release()
		}()
	}
	jobs.Wait()
	settled(t, d, home)
	state, release, _ := d.takeHome(context.Background(), home)
	defer release()
	if state.sweep != nil || state.sweeper {
		t.Fatalf("left %+v", state)
	}
	// The last sweep went through every folder.
	mu.Lock()
	defer mu.Unlock()
	for i := range 20 {
		if !slices.Contains(given, fmt.Sprintf("f%02d", i)) {
			t.Fatalf("f%02d not handed back: %v", i, given)
		}
	}
}

// Nothing is handed back while the desktop user may still reach the home: its take-back failed, or the agent's start
// could not take it back.
func TestAHomeTheDesktopUserMayReachIsNotHandedBack(t *testing.T) {
	d := &Driver{Log: log.New(io.Discard, "", 0)}
	home := t.TempDir()
	var handed bool
	d.HandOver = func(*beneath.Folder, int, int, int, beneath.Bound) (beneath.HandedOver, error) {
		handed = true
		return beneath.HandedOver{}, nil
	}
	me := account{name: "me", uid: strconv.Itoa(os.Getuid()), gid: strconv.Itoa(os.Getgid())}
	state, release, _ := d.takeHome(context.Background(), home)
	defer release()
	state.open = true
	d.handBack(home, state, me, me)
	if handed || state.sweeper {
		t.Fatal("handed back a home the desktop user may reach")
	}
	state.open = false
	d.handBack(home, state, me, me)
	if !handed || state.sweep != nil {
		t.Fatalf("not handed back once closed: %+v", state)
	}
}

// At start the agent takes back from symphony-desktop every sandbox's home a job had open when it
// stopped, and the whole home older sandboxes gave it, and touches no other folder.
func TestCloseHomesTakesBackEverySandboxsHome(t *testing.T) {
	f := newFixture(t)
	for _, name := range []string{"symphony-run-A-1", "symphony-run-B-2", "admin"} {
		_ = os.MkdirAll(filepath.Join(f.driver.HomeRoot, name), 0o755)
	}
	_ = os.WriteFile(filepath.Join(f.driver.HomeRoot, "symphony-run-file"), nil, 0o644)
	// A-1's user is there: what a job the agent's stop cut short left in its home is handed back. B-2's is gone.
	_ = os.WriteFile(filepath.Join(f.state, "users", "symphony-run-A-1"), []byte("601\n"), 0o644)
	closeHomes := func() []string {
		f.resetArgv()
		f.driver.CloseHomes(context.Background())
		for _, name := range []string{"symphony-run-A-1", "symphony-run-B-2"} {
			settled(t, f.driver, filepath.Join(f.driver.HomeRoot, name))
		}
		var got []string
		for _, line := range f.argv(t) {
			if strings.HasPrefix(line, "chmod") || strings.HasPrefix(line, "handover") {
				got = append(got, line)
			} else if strings.HasPrefix(line, "launchctl asuser ") && strings.HasSuffix(line, " /bin/sh -c "+strings.SplitN(migrateScript, "\n", 2)[0]) {
				// The migration, its script's lines between its command and its arguments.
				got = append(got, "migrate "+strings.TrimSuffix(strings.TrimPrefix(line, "launchctl asuser "), " -c "+strings.SplitN(migrateScript, "\n", 2)[0]))
			} else if strings.HasPrefix(line, "exit 0 migrate ") {
				// Its arguments, migrateFolders's lines after them.
				got = append(got, strings.TrimPrefix(strings.SplitN(line, " "+strings.SplitN(migrateFolders, "\n", 2)[0], 2)[0], "exit 0 "))
			}
		}
		return got
	}
	got := closeHomes()
	// Each home is taken back, then what A-1's job left is handed back, then A-1 is migrated once, as its user; B-2 has no
	// user. The homes go on their own, so only each one's order is known.
	for _, name := range []string{"symphony-run-A-1", "symphony-run-B-2"} {
		home := filepath.Join(f.driver.HomeRoot, name)
		want := []string{"chmod -a " + f.driver.desktopOpen() + " " + home, "chmod -a user:symphony-desktop allow " + homeRights + " " + home,
			"chmod -a user:" + name + " allow " + homeRights + " " + home,
			"chmod +a " + f.driver.desktopInherited()[0] + " " + home, "chmod +a " + f.driver.desktopInherited()[1] + " " + home}
		if name == "symphony-run-A-1" {
			want = append(want, "handover 502 to 601:20 "+home, "migrate 601 /opt/symphony/symphony-agent as-user 601 20 -- /bin/sh",
				"migrate symphony-run-A-1 symphony-desktop "+folderRights+" "+fileRights)
		}
		var mine []string
		for _, line := range got {
			if strings.HasSuffix(line, " "+home) || strings.HasPrefix(line, "migrate ") && name == "symphony-run-A-1" {
				mine = append(mine, line)
			}
		}
		if strings.Join(mine, "\n") != strings.Join(want, "\n") {
			t.Fatalf("%s:\n%s\nwant\n%s", name, strings.Join(mine, "\n"), strings.Join(want, "\n"))
		}
	}
	if len(got) != 5+5+3 {
		t.Fatalf("more than the two homes':\n%s", strings.Join(got, "\n"))
	}
	// The next start migrates nothing again.
	if got := closeHomes(); slices.ContainsFunc(got, func(line string) bool { return strings.HasPrefix(line, "migrate") }) {
		t.Fatalf("migrated twice:\n%s", strings.Join(got, "\n"))
	}

	// The start answers at once: the homes are closed on their own, a home after the other, and a desktop job of a home
	// not closed yet waits for it at its hold, before the desktop lock.
	walking, walked := make(chan struct{}), make(chan struct{})
	recorded := f.driver.HandOver
	f.driver.HandOver = func(folder *beneath.Folder, from, uid, gid int, bound beneath.Bound) (beneath.HandedOver, error) {
		close(walking)
		<-walked
		return recorded(folder, from, uid, gid, bound)
	}
	started := time.Now()
	f.resetArgv()
	f.driver.CloseHomes(context.Background())
	if waited := time.Since(started); waited > time.Second {
		t.Fatalf("the start waited %s for the homes", waited)
	}
	// Every home is taken back before the agent serves: no job of another ticket's reaches one a stopped job left open.
	for _, name := range []string{"symphony-run-A-1", "symphony-run-B-2"} {
		if !slices.Contains(f.argv(t), "chmod -a "+f.driver.desktopOpen()+" "+filepath.Join(f.driver.HomeRoot, name)) {
			t.Fatalf("%s not taken back at the start's answer:\n%s", name, strings.Join(f.argv(t), "\n"))
		}
	}
	<-walking
	hold, _ := f.driver.openHome("symphony-run-A-1", filepath.Join(f.driver.HomeRoot, "symphony-run-A-1"))
	waiting, cancel := context.WithTimeout(context.Background(), 100*time.Millisecond)
	defer cancel()
	if _, err := hold(waiting); !errors.Is(err, context.DeadlineExceeded) {
		t.Fatalf("a job took a home still being closed: %v", err)
	}
	close(walked)
	if after, err := hold(context.Background()); err != nil {
		t.Fatal(err)
	} else {
		after()
	}
	settled(t, f.driver, filepath.Join(f.driver.HomeRoot, "symphony-run-B-2"))
	f.driver.HandOver = recorded

	// A home the start could not take back is not handed back: the desktop user may still reach it.
	_ = os.WriteFile(filepath.Join(f.state, "take-back-fails"), nil, 0o644)
	f.resetArgv()
	f.driver.CloseHomes(context.Background())
	settled(t, f.driver, filepath.Join(f.driver.HomeRoot, "symphony-run-A-1"))
	if slices.ContainsFunc(f.argv(t), func(line string) bool { return strings.HasPrefix(line, "handover ") }) {
		t.Fatalf("handed back a home not taken back:\n%s", strings.Join(f.argv(t), "\n"))
	}
	_ = os.Remove(filepath.Join(f.state, "take-back-fails"))

	// No homes folder: nothing is done, and the agent still starts.
	f.driver.HomeRoot = filepath.Join(f.state, "none")
	f.resetArgv()
	f.driver.CloseHomes(context.Background())
	if got := strings.Join(f.argv(t), ""); got != "" {
		t.Fatalf("%v", f.argv(t))
	}
}

// On a Mac, with macOS's own chmod and find: the migration takes an earlier agent's entries from what was made in a home,
// its user's and the desktop user's execute on files, and leaves on what had the old desktop entry the entries a home
// gives what is made in it now; what had none (a keychain, .ssh) gets none, nothing through a link changes, and a run
// cut short, or run again, ends the same. The test's user stands for the home's, _www for the desktop user.
func TestMigratingAHomeLeavesTheEntriesOfNow(t *testing.T) {
	if runtime.GOOS != "darwin" {
		t.Skip("macOS's ACLs")
	}
	name := os.Getenv("USER")
	if name == "" {
		t.Skip("no user to name in an ACL entry")
	}
	const desktopUser = "_www"
	home := t.TempDir()
	entries := func(path string) string {
		output, err := exec.Command("/bin/ls", "-lde", path).CombinedOutput()
		if err != nil {
			t.Fatalf("%v: %s", err, output)
		}
		return string(output)
	}
	chmod := func(arguments ...string) {
		if output, err := exec.Command("/bin/chmod", arguments...).CombinedOutput(); err != nil {
			t.Fatalf("%v: %s", err, output)
		}
	}
	chmod("+a", "user:"+name+" allow "+homeRights, home)
	chmod("+a", "user:"+desktopUser+" allow "+homeRights+",only_inherit", home)
	folder, keys, halfDone := filepath.Join(home, "cache", "inner"), filepath.Join(home, "keys"), filepath.Join(home, "half")
	for _, path := range []string{folder, keys, halfDone} {
		if err := os.MkdirAll(path, 0o755); err != nil {
			t.Fatal(err)
		}
	}
	// A folder with no entries, as a keychain's or .ssh: what is made in it has none either.
	chmod("-N", keys)
	key := filepath.Join(keys, "key")
	file := filepath.Join(folder, "file")
	for _, path := range []string{file, key} {
		if err := os.WriteFile(path, nil, 0o644); err != nil {
			t.Fatal(err)
		}
	}
	// A folder a run cut short gave the entries of now, and did not take the old one from yet.
	for _, entry := range migratedFolder(desktopUser) {
		chmod("+a", entry, halfDone)
	}
	outside := filepath.Join(t.TempDir(), "outside")
	if err := os.WriteFile(outside, nil, 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(outside, filepath.Join(folder, "link")); err != nil {
		t.Fatal(err)
	}
	if got := entries(file); !strings.Contains(got, "user:"+desktopUser+" inherited allow read,write,execute") {
		t.Fatalf("the earlier agent's file:\n%s", got)
	}
	if got := entries(halfDone); strings.Count(got, "user:"+desktopUser+" ") != 3 {
		t.Fatalf("the folder a run cut short:\n%s", got)
	}
	fileOnly := "user:" + desktopUser + " inherited allow read,write,append,readattr,writeattr,readextattr,writeextattr,readsecurity\n"
	for run := 1; run <= 2; run++ {
		command := exec.Command("/bin/sh", "-c", migrateScript, "migrate", name, desktopUser, folderRights, fileRights, migrateFolders)
		command.Env = []string{"HOME=" + home, "PATH=/usr/bin:/bin"}
		if output, err := command.CombinedOutput(); err != nil || len(output) != 0 {
			t.Fatalf("run %d: %v: %s", run, err, output)
		}
		for _, path := range []string{filepath.Join(home, "cache"), folder, halfDone} {
			got := entries(path)
			if strings.Contains(got, "user:"+name+" ") || strings.Count(got, "user:"+desktopUser+" ") != 2 ||
				!strings.Contains(got, " "+migratedFolder(desktopUser)[0]+"\n") || !strings.Contains(got, " "+migratedFolder(desktopUser)[1]+"\n") {
				t.Fatalf("run %d, a folder:\n%s", run, got)
			}
		}
		if got := entries(file); strings.Contains(got, "user:"+name+" ") || strings.Count(got, "user:"+desktopUser+" ") != 1 || !strings.Contains(got, fileOnly) {
			t.Fatalf("run %d, a file:\n%s", run, got)
		}
		for _, path := range []string{keys, key, outside} {
			if got := entries(path); strings.Contains(got, desktopUser) || strings.Contains(got, "user:"+name+" ") {
				t.Fatalf("run %d, what had no entry or a link leads to:\n%s", run, got)
			}
		}
	}
	made := filepath.Join(folder, "made")
	if err := os.WriteFile(made, nil, 0o644); err != nil {
		t.Fatal(err)
	}
	if got := entries(made); strings.Contains(got, "user:"+name+" ") || !strings.Contains(got, fileOnly) {
		t.Fatalf("a file made after:\n%s", got)
	}
}

// migratedFolder are the entries a migrated folder has, as ls -le shows them.
func migratedFolder(desktopUser string) []string {
	return []string{"user:" + desktopUser + " allow " + folderRights + ",directory_inherit",
		"user:" + desktopUser + " allow " + fileRights + ",file_inherit,directory_inherit,only_inherit"}
}

// A run of a home's migration an earlier agent left running holds the home's lock while any of its processes lives: the
// next migration neither runs nor counts a try meanwhile, so two runs never change the home's entries at once. Once it
// has ended, a run that said it began (<name>.running) and did not end as done counts as a failed try before the next
// runs; one that did not get as far is no try.
func TestAMigrationAnEarlierAgentLeftRunningIsLeftToEnd(t *testing.T) {
	for _, began := range []bool{true, false} {
		root := t.TempDir()
		launchctl := filepath.Join(root, "launchctl")
		if err := os.WriteFile(launchctl, []byte("#!/bin/sh\necho run >> \""+root+"/runs\"\nexit 0\n"), 0o755); err != nil {
			t.Fatal(err)
		}
		var logged bytes.Buffer
		d := &Driver{Tools: Tools{Launchctl: launchctl}, AsUser: []string{"as-user"},
			StateRoot: filepath.Join(root, "db", "sandboxes"), Log: log.New(&logged, "", 0)}
		user := account{name: "symphony-run-A-1", uid: strconv.Itoa(os.Getuid()), gid: strconv.Itoa(os.Getgid())}
		runs := func() int {
			data, _ := os.ReadFile(filepath.Join(root, "runs"))
			return strings.Count(string(data), "run")
		}
		if err := rootDir(d.migrated(), 0o700); err != nil {
			t.Fatal(err)
		}
		marker := filepath.Join(d.migrated(), user.name)
		if began {
			_ = os.WriteFile(marker+".running", nil, 0o600)
		}
		// The earlier agent's run: a process that holds the lock, alone, its agent gone.
		lock, err := os.OpenFile(marker+".lock", os.O_RDONLY|os.O_CREATE, 0o600)
		if err != nil {
			t.Fatal(err)
		}
		if err := syscall.Flock(int(lock.Fd()), syscall.LOCK_EX|syscall.LOCK_NB); err != nil {
			t.Fatal(err)
		}
		orphan := exec.Command("/bin/sleep", "60")
		orphan.ExtraFiles = []*os.File{lock}
		if err := orphan.Start(); err != nil {
			t.Fatal(err)
		}
		lock.Close()
		d.migrateHome(context.Background(), root, user)
		if runs() != 0 || !strings.Contains(logged.String(), "a run an earlier agent started still runs") || strings.Contains(logged.String(), "try ") {
			t.Fatalf("began %v, %d runs while it ran:\n%s", began, runs(), logged.String())
		}
		_ = orphan.Process.Kill()
		_ = orphan.Wait()
		logged.Reset()
		d.migrateHome(context.Background(), root, user)
		counted := strings.Contains(logged.String(), "(try 1 of 3): a run an earlier agent started did not end")
		if runs() != 1 || counted != began {
			t.Fatalf("began %v, %d runs once it ended:\n%s", began, runs(), logged.String())
		}
		for _, left := range []string{".running", ".tries"} {
			if _, err := os.Stat(marker + left); err == nil {
				t.Fatalf("began %v: %s left once it was done", began, left)
			}
		}
		if _, err := os.Stat(marker); err != nil {
			t.Fatalf("began %v: not marked done: %v", began, err)
		}
	}
}

// A migration that fails is tried again at the next start, at most migrateTries times, then logged and left; one that runs
// past migrateWithin is killed with everything it started; one that is done is marked and not run again.
func TestAMigrationIsTriedUntilItIsDoneOrGivenUp(t *testing.T) {
	root := t.TempDir()
	launchctl := filepath.Join(root, "launchctl")
	// The fake runs the migration's place: it fails while <root>/fails is there, and with <root>/hangs starts a child that
	// would outlive it, its pid in <root>/child, and waits.
	if err := os.WriteFile(launchctl, []byte(`#!/bin/sh
echo run >> "`+root+`/runs"
[ -f "`+root+`/hangs" ] && { /bin/sleep 60 & echo $! > "`+root+`/child"; wait; }
[ -f "`+root+`/fails" ] && { echo "chmod: refused" >&2; exit 1; }
exit 0
`), 0o755); err != nil {
		t.Fatal(err)
	}
	var logged bytes.Buffer
	d := &Driver{Tools: Tools{Launchctl: launchctl}, AsUser: []string{"as-user"}, StateRoot: filepath.Join(root, "db", "sandboxes"),
		Log: log.New(&logged, "", 0)}
	user := account{name: "symphony-run-A-1", uid: "601", gid: "20"}
	runs := func() int {
		data, _ := os.ReadFile(filepath.Join(root, "runs"))
		return strings.Count(string(data), "run")
	}
	_ = os.WriteFile(filepath.Join(root, "fails"), nil, 0o644)
	for try := 1; try <= migrateTries+1; try++ {
		d.migrateHome(context.Background(), root, user)
	}
	if runs() != migrateTries || !strings.Contains(logged.String(), "not tried again after 3 tries") {
		t.Fatalf("%d runs:\n%s", runs(), logged.String())
	}

	// Past its time: killed, the child it started too, and tried again at the next start.
	_ = os.Remove(filepath.Join(root, "fails"))
	_ = os.Remove(filepath.Join(d.migrated(), user.name))
	_ = os.WriteFile(filepath.Join(root, "hangs"), nil, 0o644)
	within := migrateWithin
	migrateWithin = 300 * time.Millisecond
	t.Cleanup(func() { migrateWithin = within })
	d.migrateHome(context.Background(), root, user)
	child, _ := os.ReadFile(filepath.Join(root, "child"))
	pid, err := strconv.Atoi(strings.TrimSpace(string(child)))
	if err != nil {
		t.Fatal(err)
	}
	if syscall.Kill(pid, 0) == nil {
		_ = syscall.Kill(pid, syscall.SIGKILL)
		t.Fatal("the migration's child outlived it")
	}
	if _, err := os.Stat(filepath.Join(d.migrated(), user.name)); err == nil {
		t.Fatal("a migration killed past its time is marked done")
	}
	_ = os.Remove(filepath.Join(root, "hangs"))
	before := runs()
	d.migrateHome(context.Background(), root, user)
	d.migrateHome(context.Background(), root, user)
	if runs() != before+1 {
		t.Fatalf("a migration done ran %d times", runs()-before)
	}
	if _, err := os.Stat(filepath.Join(d.migrated(), user.name+".tries")); err == nil {
		t.Fatal("the tries are kept after it was done")
	}
}

// On a Mac, with macOS's own chmod: taking the desktop user's home back after a desktop job (and at the agent's start)
// leaves the home without the job's grant and with desktopInherited, so what is made in the home later still carries the
// desktop user's rights: a folder's on a folder at any depth, and on a file its rights but execute. chmod -a takes the
// rights it names from every entry of the user's that has them.
func TestTakingAHomeBackKeepsTheDesktopUsersInheritedRights(t *testing.T) {
	if runtime.GOOS != "darwin" {
		t.Skip("macOS's ACLs")
	}
	name := os.Getenv("USER")
	if name == "" {
		t.Skip("no user to name in an ACL entry")
	}
	d := &Driver{Tools: Tools{Chmod: "/bin/chmod"}, desktopUser: name, Log: log.New(io.Discard, "", 0)}
	home := t.TempDir()
	entries := func(path string) string {
		output, err := exec.Command("/bin/ls", "-lde", path).CombinedOutput()
		if err != nil {
			t.Fatalf("%v: %s", err, output)
		}
		return string(output)
	}
	ctx := context.Background()
	// A home an earlier agent shared, with one entry for both, as CloseHomes finds it; then a job's grant.
	for _, entry := range []string{"user:" + name + " allow " + homeRights + ",only_inherit", d.desktopOpen()} {
		if _, err := d.run(ctx, d.Tools.Chmod, "+a", entry, home); err != nil {
			t.Fatal(err)
		}
	}
	inherited := func(got string) bool {
		return strings.Contains(got, d.desktopInherited()[0]) && strings.Contains(got, d.desktopInherited()[1]) &&
			strings.Count(got, "user:"+name+" ") == 2
	}
	// At the agent's start: the job's grant and the older home's whole grant go, the two entries come.
	if err := d.takeBackHome(ctx, home, &homeState{}, d.desktopOpen(), "user:"+name+" allow "+homeRights); err != nil {
		t.Fatal(err)
	}
	if got := entries(home); !inherited(got) {
		t.Fatalf("after the agent's start:\n%s", got)
	}
	// After a job: its grant goes, and the entries it took with it come back.
	if _, err := d.run(ctx, d.Tools.Chmod, "+a", d.desktopOpen(), home); err != nil {
		t.Fatal(err)
	}
	if err := d.takeBackHome(ctx, home, &homeState{}, d.desktopOpen()); err != nil {
		t.Fatal(err)
	}
	if got := entries(home); !inherited(got) {
		t.Fatalf("after the job:\n%s", got)
	}
	inner := filepath.Join(home, "made", "inner")
	if err := os.MkdirAll(inner, 0o700); err != nil {
		t.Fatal(err)
	}
	if got := entries(inner); !strings.Contains(got, "user:"+name+" inherited allow "+folderRights+",directory_inherit") {
		t.Fatalf("a folder made in the home:\n%s", got)
	}
	file := filepath.Join(inner, "file")
	if err := os.WriteFile(file, nil, 0o755); err != nil {
		t.Fatal(err)
	}
	if got := entries(file); !strings.Contains(got, "user:"+name+" inherited allow read,write,append,readattr,writeattr,readextattr,writeextattr,readsecurity\n") {
		t.Fatalf("a file made in the home:\n%s", got)
	}
}

// A refusal says why: the command and what a job may run, or the folder the line set itself.
func TestADesktopJobsRefusalSaysWhy(t *testing.T) {
	root, _ := filepath.EvalSymlinks(t.TempDir())
	home := filepath.Join(root, "h")
	macos := filepath.Join(home, "repo", "macos")
	_ = os.MkdirAll(filepath.Join(macos, "W.xcodeproj"), 0o700)
	_ = os.MkdirAll(filepath.Join(root, "W.xcodeproj"), 0o700)
	for argv, why := range map[string]string{
		"python3 -I Tests/qa-key-test.py":                                          `"python3 -I Tests/qa-key-test.py" is not a command a desktop job runs (xcodebuild test -project <a project in the sandbox's repo>)`,
		"xcodebuild build -project W.xcodeproj":                                    `"xcodebuild build -project W.xcodeproj" is not a command a desktop job runs (xcodebuild test -project <a project in the sandbox's repo>)`,
		"xcodebuild test -scheme W":                                                "the desktop job names no -project: it runs xcodebuild test on a project in the sandbox's repo",
		"xcodebuild test -project " + filepath.Join(root, "W.xcodeproj"):           `the desktop job's project "` + filepath.Join(root, "W.xcodeproj") + `" is not in the sandbox's repo`,
		"xcodebuild test -project W.xcodeproj -xctestrun x":                        "the desktop job passes xcodebuild -xctestrun, which an end-to-end test does not (-project, -scheme, -destination, -configuration, -testPlan, -only-testing, -skip-testing, -quiet)",
		"xcodebuild test -project W.xcodeproj -clonedSourcePackagesDirPath=/tmp/s": "the desktop job sets -clonedSourcePackagesDirPath itself: the host sets it to a folder of the sandbox's own",
	} {
		if _, err := desktopCommand(strings.Fields(argv), home, macos); err == nil || err.Error() != why {
			t.Fatalf("%s: %v\nwant %s", argv, err, why)
		}
	}
}

func TestAsUserReadsItsArguments(t *testing.T) {
	uid, gid, dir, argv, err := parseAsUser([]string{"501", "20", "--", "/usr/bin/true", "x"})
	if err != nil || uid != 501 || gid != 20 || dir != "" || strings.Join(argv, " ") != "/usr/bin/true x" {
		t.Fatalf("%d %d %q %v %v", uid, gid, dir, argv, err)
	}
	uid, gid, dir, argv, err = parseAsUser(append([]string{"501", "20", "--dir", "/Users/x/repo", "--"}, "/usr/bin/true"))
	if err != nil || uid != 501 || gid != 20 || dir != "/Users/x/repo" || strings.Join(argv, " ") != "/usr/bin/true" {
		t.Fatalf("%d %d %q %v %v", uid, gid, dir, argv, err)
	}
	if got := asUserIn("501", "20", "/Users/x/repo"); strings.Join(got, " ") != "501 20 --dir /Users/x/repo --" {
		t.Fatalf("%v", got)
	}
	for _, bad := range [][]string{{"501", "20", "/usr/bin/true"}, {"0", "20", "--", "/usr/bin/true"}, {"x", "20", "--", "/bin/sh"},
		{"501", "20", "--"}, {"501", "20", "--", "true"}, {"501", "20", "--dir", "repo", "--", "/usr/bin/true"},
		{"501", "20", "--dir", "/repo", "/usr/bin/true"}, {"501", "20", "--dir", "/repo", "--"}} {
		if _, _, _, _, err := parseAsUser(bad); err == nil {
			t.Fatalf("%v read", bad)
		}
	}
}

// The selected Xcode, whatever its bundle's name, is read whole: its tools load frameworks from
// beside its Developer folder.
func TestTheSelectedXcodeIsTheBundleTheXcodeSelectLinkIsIn(t *testing.T) {
	root, _ := filepath.EvalSymlinks(t.TempDir())
	developer := filepath.Join(root, "Applications", "Xcode_27.app", "Contents", "Developer")
	if err := os.MkdirAll(developer, 0o755); err != nil {
		t.Fatal(err)
	}
	link := filepath.Join(root, "xcode_select_link")
	if err := os.Symlink(developer, link); err != nil {
		t.Fatal(err)
	}
	if got, want := selectedXcode(link), filepath.Join(root, "Applications", "Xcode_27.app"); got != want {
		t.Fatalf("%q, want %q", got, want)
	}
	// The command line tools alone, or no selection: no bundle.
	tools := filepath.Join(root, "CommandLineTools")
	_ = os.Mkdir(tools, 0o755)
	_ = os.Remove(link)
	_ = os.Symlink(tools, link)
	if got := selectedXcode(link); got != "" {
		t.Fatalf("command line tools: %q", got)
	}
	if got := selectedXcode(filepath.Join(root, "none")); got != "" {
		t.Fatalf("none: %q", got)
	}
}

func TestARunnerThatEndedSaysItsExitStatusAndTheEndOfWhatItPrinted(t *testing.T) {
	f := newFixture(t)
	box, err := f.driver.Create(context.Background(), spec(t))
	if err != nil {
		t.Fatal(err)
	}
	if _, ended := f.driver.RunnerEnd(box); ended {
		t.Fatal("a sandbox with no runner yet says one ended")
	}
	told := make(chan struct{}, 1)
	launch := func(script string) {
		t.Helper()
		if err := os.WriteFile(f.driver.Tools.Launchctl, []byte("#!/bin/sh\n"+script+"\n"), 0o755); err != nil {
			t.Fatal(err)
		}
		start := sandbox.RunStart{Spec: []byte(`{"run_id":"run-1"}`), Env: map[string]string{"SYMPHONY_RUN_TOKEN": "rt-value-secret"}, RunnerTree: strings.Repeat("a", 40), ClaudeCodeVersion: "2.1.337",
			Ended: func() { told <- struct{}{} }}
		if err := f.driver.StartRunner(context.Background(), box, start); err != nil {
			t.Fatal(err)
		}
	}
	// The driver tells the end once it holds it.
	ended := func() sandbox.RunnerEnd {
		t.Helper()
		select {
		case <-told:
		case <-time.After(5 * time.Second):
			t.Fatal("the runner's end was not told")
		}
		end, ended := f.driver.RunnerEnd(box)
		if !ended {
			t.Fatal("the runner's end is not known")
		}
		return end
	}

	launch(`echo "default CA trust store not available"; echo "token rt-value-secret" >&2; exit 1`)
	want := sandbox.RunnerEnd{Status: "exit status 1", Output: "default CA trust store not available\ntoken [SYMPHONY_RUN_TOKEN]"}
	if got := ended(); got != want {
		t.Fatalf("end %+v", got)
	}
	// The ticket's next runner: the end is its own, and only what it printed.
	launch(`echo "handed off"`)
	if got := ended(); got != (sandbox.RunnerEnd{Status: "exit status 0", Output: "handed off"}) {
		t.Fatalf("second end %+v", got)
	}
}

func TestTheTemporaryRootIsRefusedWhenItIsNotTheAgentsOwnFolder(t *testing.T) {
	root := t.TempDir()
	link := filepath.Join(root, "link")
	if err := os.Symlink(root, link); err != nil {
		t.Fatal(err)
	}
	if err := rootOwnedDir(link); err == nil {
		t.Fatal("a link was taken for the temporary root")
	}
	if err := rootOwnedDir(filepath.Join(root, "missing", "sy")); err == nil {
		t.Fatal("a folder was made under a missing one")
	}
	if err := rootOwnedDir(filepath.Join(root, "sy")); err != nil {
		t.Fatal(err)
	}
}

func TestTheRunnersRootsAreSymphonysBundleWhenItHasACA(t *testing.T) {
	d := &Driver{}
	if got := strings.Join(d.caBundleEnv(), " "); got != "HEX_CACERTS_PATH=/etc/ssl/cert.pem SSL_CERT_FILE=/etc/ssl/cert.pem" {
		t.Fatalf("no CA: %s", got)
	}
	d.CABundle = "/etc/symphony-agent/ca-bundle.pem"
	want := "HEX_CACERTS_PATH=/etc/symphony-agent/ca-bundle.pem SSL_CERT_FILE=/etc/symphony-agent/ca-bundle.pem NODE_EXTRA_CA_CERTS=/etc/symphony-agent/ca-bundle.pem" +
		" GIT_SSL_CAINFO=/etc/symphony-agent/ca-bundle.pem"
	if got := strings.Join(d.caBundleEnv(), " "); got != want {
		t.Fatalf("a CA: %s", got)
	}
	// Under /private/etc, which every sandbox's profile reads.
	if !slices.Contains(systemReads("/r", "/m"), resolve("/private/etc")) {
		t.Fatal("the bundle's folder is not read by sandboxes")
	}
}

func TestAUserSysadminctlDidNotMakeIsAnErrorSayingWhatItSaid(t *testing.T) {
	f := newFixture(t)
	ctx := context.Background()
	if _, err := f.driver.addAccount(ctx, "first", "Same name", "/var/empty"); err != nil {
		t.Fatal(err)
	}
	_, err := f.driver.addAccount(ctx, "second", "Same name", "/var/empty")
	if err == nil || !strings.Contains(err.Error(), "user second is not there after sysadminctl made it; sysadminctl said: User with full name 'Same name' already exists.") {
		t.Fatalf("err = %v", err)
	}
}

func TestUsersAreMadeOneAtATime(t *testing.T) {
	f := newFixture(t)
	if err := os.WriteFile(filepath.Join(f.state, "one-at-a-time"), nil, 0o644); err != nil {
		t.Fatal(err)
	}
	errs := make(chan error, 2)
	for _, name := range []string{"first", "second"} {
		go func() {
			_, err := f.driver.addAccount(context.Background(), name, "Run "+name, "/var/empty")
			errs <- err
		}()
	}
	for range 2 {
		if err := <-errs; err != nil {
			t.Fatal(err)
		}
	}
}

func TestARecordARefusedUserLeftIsRemovedSoTheNextTryMakesIt(t *testing.T) {
	f := newFixture(t)
	ctx := context.Background()
	if _, err := f.driver.addAccount(ctx, "first", "Same name", "/var/empty"); err != nil {
		t.Fatal(err)
	}
	if _, err := f.driver.addAccount(ctx, "second", "Same name", "/var/empty"); err == nil {
		t.Fatal("a user whose full name another has was made")
	}
	if _, err := os.Stat(filepath.Join(f.state, "users", "second.RecordName")); !os.IsNotExist(err) {
		t.Fatalf("the refused user's record is still there: %v", err)
	}
	if _, err := f.driver.addAccount(ctx, "second", "Another name", "/var/empty"); err != nil {
		t.Fatal(err)
	}
}

func TestABareRecordOfTheNameIsRemovedBeforeTheUserIsMade(t *testing.T) {
	f := newFixture(t)
	if err := os.MkdirAll(filepath.Join(f.state, "users"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(f.state, "users", "left.RecordName"), []byte("left"), 0o644); err != nil {
		t.Fatal(err)
	}
	if _, err := f.driver.addAccount(context.Background(), "left", "Left", "/var/empty"); err != nil {
		t.Fatal(err)
	}
	if argv := strings.Join(f.argv(t), "\n"); !strings.Contains(argv, "dscl . -delete /Users/left\n") {
		t.Fatalf("argv\n%s", argv)
	}
}

func TestAWholeUserIsNeverRemovedAsHalfMade(t *testing.T) {
	f := newFixture(t)
	ctx := context.Background()
	if _, err := f.driver.addAccount(ctx, "whole", "Whole", "/var/empty"); err != nil {
		t.Fatal(err)
	}
	if err := f.driver.removeHalfMadeUser(ctx, "whole"); err != nil {
		t.Fatal(err)
	}
	if err := f.driver.removeHalfMadeUser(ctx, "nobody-at-all"); err != nil {
		t.Fatal(err)
	}
	if argv := strings.Join(f.argv(t), "\n"); strings.Contains(argv, "-delete /Users/whole\n") || strings.Contains(argv, "-delete /Users/nobody-at-all") {
		t.Fatalf("argv\n%s", argv)
	}
	if _, err := os.Stat(filepath.Join(f.state, "users", "whole")); err != nil {
		t.Fatal(err)
	}
}

// A home its job's close could not take back (chmod -a failed: a timeout under load) stays open to the desktop user, so
// the desktop is kept from everyone, and said so, until a later try takes it back; then it is free again. A grant that
// failed may have been given all the same: it is taken back too. And the agent's start, which closes every home, keeps
// the desktop the same way from a home it could not close.
func TestAHomeNotTakenBackKeepsTheDesktopFromEveryoneUntilItIs(t *testing.T) {
	f := newFixture(t)
	if _, err := f.driver.Create(context.Background(), spec(t)); err != nil {
		t.Fatal(err)
	}
	every := takeBackAgainEvery
	takeBackAgainEvery = 20 * time.Millisecond
	t.Cleanup(func() { takeBackAgainEvery = every })
	home := resolve(filepath.Join(f.driver.HomeRoot, user))
	lock := f.driver.Desktop.Lock
	takes := func() error {
		ctx, cancel := context.WithTimeout(context.Background(), 200*time.Millisecond)
		defer cancel()
		release, err := lock.Take(ctx, manifest.DesktopTurn{})
		if err == nil {
			release()
		}
		return err
	}
	keptUntilTakenBack := func(what string) {
		t.Helper()
		if err := takes(); err == nil || !strings.Contains(err.Error(), "still open to symphony-desktop") {
			t.Fatalf("%s: the desktop was taken while a home is open: %v", what, err)
		}
		_ = os.Remove(filepath.Join(f.state, "take-back-fails"))
		for range 200 {
			if takes() == nil {
				return
			}
			time.Sleep(10 * time.Millisecond)
		}
		t.Fatalf("%s: the desktop stayed kept once the home was taken back", what)
	}

	// A job: its home held, opened, closed, then given up (its hand-back refused while the home is open).
	job := func() (func(), error) {
		hold, open := f.driver.openDesktop(user, home)
		after, err := hold(context.Background())
		if err != nil {
			t.Fatal(err)
		}
		defer after()
		return open()
	}
	_ = os.WriteFile(filepath.Join(f.state, "take-back-fails"), nil, 0o644)
	func() {
		hold, open := f.driver.openDesktop(user, home)
		after, err := hold(context.Background())
		if err != nil {
			t.Fatal(err)
		}
		defer after()
		_ = os.Remove(filepath.Join(f.state, "take-back-fails"))
		closeHome, err := open()
		if err != nil {
			t.Fatal(err)
		}
		_ = os.WriteFile(filepath.Join(f.state, "take-back-fails"), nil, 0o644)
		closeHome()
	}()
	keptUntilTakenBack("a job's close")

	_ = os.WriteFile(filepath.Join(f.state, "grant-fails"), nil, 0o644)
	f.resetArgv()
	if _, err := job(); err == nil {
		t.Fatal("opened on a grant that failed")
	}
	_ = os.Remove(filepath.Join(f.state, "grant-fails"))
	if !slices.Contains(f.argv(t), "chmod -a "+f.driver.desktopOpen()+" "+home) {
		t.Fatalf("a grant that failed is not taken back:\n%s", strings.Join(f.argv(t), "\n"))
	}

	_ = os.WriteFile(filepath.Join(f.state, "take-back-fails"), nil, 0o644)
	f.driver.CloseHomes(context.Background())
	keptUntilTakenBack("the agent's start")
}
