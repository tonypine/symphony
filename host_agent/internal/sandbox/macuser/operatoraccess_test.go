//go:build !windows

package macuser

import (
	"bytes"
	"context"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"reflect"
	"strings"
	"testing"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/manifest"
)

const testOperatorKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIMU+Gr58Apto+3nx5U71UD4jaUFqcQNfogu4cjPB8oPJ symphony-operator"

// fakeOperatorTool stands in for every tool ProvisionOperator runs, as fakeProvisioningTool does: the
// user's attributes are files of <root>/s/user, and <root>/s/ssh-folder names sshd's folder.
const fakeOperatorTool = `#!/bin/sh
state="$(dirname "$(dirname "$0")")/s"
tool=$(basename "$0")
printf '%s %s\n' "$tool" "$*" >> "$state/argv"
if [ -f "$state/fail.$tool" ]; then
  match=$(cat "$state/fail.$tool")
  case "$*" in "$match"*) echo "half done"; echo "boom from $tool" >&2; exit 3 ;; esac
fi
case "$tool" in
id)
  [ -d "$state/user" ] || { echo "id: $2: no such user" >&2; exit 1; }
  case "$1" in -u) echo 503 ;; -g) echo 20 ;; esac ;;
sysadminctl)
  mkdir "$state/user"
  echo "$4" > "$state/user/RealName"
  echo ";ShadowHash;" > "$state/user/AuthenticationAuthority"
  echo "********" > "$state/user/Password" ;;
dscl)
  case "$2" in
  # As macOS prints it: IsHidden under its native name, and a value with a space on a line of its own.
  -read)
    [ -f "$state/user/$4" ] || { echo "No such key: $4"; exit 0; }
    value=$(cat "$state/user/$4"); name=$4
    [ "$name" = IsHidden ] && name=dsAttrTypeNative:IsHidden
    case "$value" in *" "*) printf '%s:\n %s\n' "$name" "$value" ;; *) printf '%s: %s\n' "$name" "$value" ;; esac ;;
  -create) printf '%s\n' "$5" > "$state/user/$4" ;;
  -delete) [ -f "$state/lock-stuck" ] || rm "$state/user/$4" ;;
  -list) [ "$3" = /Users ] && { printf '_www\nadmin\nroot\nsymphony-operator\n'; exit 0; }
    printf 'admin\ncom.apple.access_ssh-disabled\n'; [ -f "$state/ssh-restricted" ] && echo com.apple.access_ssh ;;
  esac ;;
ssh-keygen)
  folder=$(cat "$state/ssh-folder")
  [ "$2" = -f ] && folder="$3/etc/ssh"
  echo private > "$folder/ssh_host_ed25519_key"
  echo "ssh-ed25519 AAAAhost root@vm" > "$folder/ssh_host_ed25519_key.pub" ;;
ssh-keyscan)
  if [ -f "$state/presented" ]; then cat "$state/presented"
  else echo "$7 $(cut -d' ' -f1,2 "$(cat "$state/ssh-folder")/ssh_host_ed25519_key.pub")"; fi ;;
sshd)
  case "$3" in user=admin,*) [ -f "$state/admin-settings" ] && { cat "$state/admin-settings"; exit 0; } ;; esac
  if [ "$1" = -T ] && [ -f "$state/sshd-settings" ]; then cat "$state/sshd-settings"
  elif [ "$1" = -T ]; then
    printf '%s\n' "Port 22" "HostKey $(cat "$state/ssh-folder")/ssh_host_ed25519_key" "PubkeyAuthentication yes" \
      "PasswordAuthentication no" "KbdInteractiveAuthentication no" "AuthorizedKeysFile .ssh/authorized_keys" "AuthenticationMethods publickey"
  fi ;;
sudo) cat "$state/sudo-uid" 2> /dev/null || echo 0 ;;
dseditgroup)
  case "$2" in
  checkmember) [ -f "$state/ssh-member" ] || { echo "no $4 is NOT a member of $5"; exit 67; } ;;
  edit) touch "$state/ssh-member" ;;
  esac ;;
launchctl)
  case "$1" in
  print) [ -f "$state/sshd-loaded" ] || { printf 'Bad request.\nCould not find service "com.openssh.sshd" in domain for system\n' >&2; exit 113; } ;;
  bootstrap) touch "$state/sshd-loaded" ;;
  esac ;;
esac
exit 0
`

func newOperatorFixture(t *testing.T) *provisioningFixture {
	t.Helper()
	root := t.TempDir()
	f := &provisioningFixture{root: root, state: filepath.Join(root, "s")}
	bin, sshFolder := filepath.Join(root, "bin"), filepath.Join(root, "ssh")
	for _, dir := range []string{f.state, bin, filepath.Join(root, "Users"), filepath.Join(sshFolder, "sshd_config.d"), filepath.Join(root, "sudoers.d")} {
		if err := os.MkdirAll(dir, 0o755); err != nil {
			t.Fatal(err)
		}
	}
	tools := Tools{}
	for name, field := range map[string]*string{
		"id": &tools.ID, "sysadminctl": &tools.Sysadminctl, "dscl": &tools.Dscl, "chown": &tools.Chown, "ssh-keygen": &tools.SSHKeygen, "ssh-keyscan": &tools.SSHKeyscan,
		"sshd": &tools.Sshd, "visudo": &tools.Visudo, "sudo": &tools.Sudo, "dseditgroup": &tools.Dseditgroup, "launchctl": &tools.Launchctl,
	} {
		path := filepath.Join(bin, name)
		if err := os.WriteFile(path, []byte(fakeOperatorTool), 0o755); err != nil {
			t.Fatal(err)
		}
		*field = path
	}
	f.set("ssh-folder", sshFolder)
	// The image's own host keys, one of a kind the agent does not make.
	for _, name := range []string{"ssh_host_ed25519_key", "ssh_host_dsa_key"} {
		_ = os.WriteFile(filepath.Join(sshFolder, name), []byte("the image's\n"), 0o600)
		_ = os.WriteFile(filepath.Join(sshFolder, name+".pub"), []byte("ssh-ed25519 AAAAimage root@image\n"), 0o644)
	}
	f.driver = &Driver{Tools: tools, HomeRoot: filepath.Join(root, "Users"), OperatorPaths: OperatorPaths{
		SSHFolder:       sshFolder,
		SSHDConfigFile:  filepath.Join(sshFolder, "sshd_config.d", "010-symphony-operator.conf"),
		MadeHostKeyFile: filepath.Join(sshFolder, "symphony-made-host-key"),
		SudoersFile:     filepath.Join(root, "sudoers.d", "symphony-operator"),
		SSHAddress:      greetingServer(t, "SSH-2.0-OpenSSH_10\r\n"),
		SSHWait:         5 * time.Second,
	}}
	return f
}

// greetingServer greets every connection on a loopback port with greeting, and answers its address.
func greetingServer(t *testing.T, greeting string) string {
	t.Helper()
	listener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { listener.Close() })
	go func() {
		for {
			connection, err := listener.Accept()
			if err != nil {
				return
			}
			_, _ = connection.Write([]byte(greeting))
			connection.Close()
		}
	}()
	return listener.Addr().String()
}

func (f *provisioningFixture) provisionOperator() (string, error) {
	var progress bytes.Buffer
	err := f.driver.ProvisionOperator(context.Background(), testOperatorKey+"\n", false, &progress)
	return progress.String(), err
}

func requireFile(t *testing.T, path, content string, mode os.FileMode) {
	t.Helper()
	data, err := os.ReadFile(path)
	if err != nil || string(data) != content {
		t.Fatalf("%s: %v %q", path, err, data)
	}
	if info, _ := os.Stat(path); info.Mode().Perm() != mode {
		t.Fatalf("%s mode %v", path, info.Mode())
	}
}

func TestABareHostVMGetsTheOperatorAndASecondRunChangesNothing(t *testing.T) {
	f := newOperatorFixture(t)
	f.set("ssh-restricted", "")
	if got := f.driver.OperatorAccess(); got != (manifest.OperatorAccess{}) {
		t.Fatalf("before: %+v", got)
	}
	progress, err := f.provisionOperator()
	if err != nil {
		t.Fatalf("%v\n%s", err, progress)
	}
	home := filepath.Join(f.driver.HomeRoot, "symphony-operator")
	requireFile(t, filepath.Join(home, ".ssh", "authorized_keys"), testOperatorKey+"\n", 0o600)
	requireFile(t, f.driver.OperatorPaths.SudoersFile, "symphony-operator ALL=(ALL) NOPASSWD: ALL\n", 0o440)
	requireFile(t, f.driver.OperatorPaths.SSHDConfigFile, hostSSHDConfig, 0o644)
	for _, folder := range []string{home, filepath.Join(home, ".ssh")} {
		if info, _ := os.Stat(folder); info.Mode().Perm() != 0o700 {
			t.Fatalf("%s mode %v", folder, info.Mode())
		}
	}
	requireFile(t, filepath.Join(f.state, "user", "Password"), "*\n", 0o644)
	requireFile(t, filepath.Join(f.state, "user", "IsHidden"), "1\n", 0o644)
	if _, err := os.Stat(filepath.Join(f.state, "user", "AuthenticationAuthority")); !os.IsNotExist(err) {
		t.Fatal("the user keeps a way to authenticate with a password")
	}
	argv := f.argv()
	for _, want := range []string{
		"sysadminctl -addUser symphony-operator -fullName Symphony operator -shell /bin/zsh -home " + home,
		"chown -h 503:20 " + filepath.Join(home, ".ssh", "authorized_keys"),
		"ssh-keygen -A -f " + f.driver.OperatorPaths.SSHFolder + "/symphony-host-keys.",
		"sshd -T -C user=admin,",
		"sshd -T -C user=root,",
		"sshd -t -f " + filepath.Join(f.driver.OperatorPaths.SSHFolder, "symphony-operator.conf.candidate"),
		"visudo -c -f " + f.driver.OperatorPaths.SudoersFile + ".candidate",
		"dseditgroup -o edit -a symphony-operator -t user com.apple.access_ssh",
		"launchctl enable system/com.openssh.sshd",
		"launchctl bootstrap system /System/Library/LaunchDaemons/ssh.plist",
	} {
		if count(argv, want) != 1 {
			t.Fatalf("no %q in\n%s", want, strings.Join(argv, "\n"))
		}
	}
	// The home, its .ssh and the key file are the user's.
	if count(argv, "chown -h 503:20 "+home) != 3 {
		t.Fatalf("not all the user's:\n%s", strings.Join(argv, "\n"))
	}
	// The image's keys are gone, and the agent's recorded as its own.
	requireFile(t, f.driver.OperatorPaths.MadeHostKeyFile, "ssh-ed25519 AAAAhost\n", 0o644)
	if left, _ := filepath.Glob(filepath.Join(f.driver.OperatorPaths.SSHFolder, "*")); len(left) != 4 {
		t.Fatalf("the SSH folder holds %v", left)
	}
	if count(argv, "sshd -T -C user=_www") != 0 {
		t.Fatal("a system account was checked")
	}
	// Nothing half made is left where sshd or sudo would read it.
	for _, folder := range []string{filepath.Dir(f.driver.OperatorPaths.SudoersFile), filepath.Dir(f.driver.OperatorPaths.SSHDConfigFile)} {
		if entries, _ := os.ReadDir(folder); len(entries) != 1 {
			t.Fatalf("%s holds %v", folder, entries)
		}
	}
	want := manifest.OperatorAccess{Provisioned: true, AuthorizedKey: testOperatorKey, HostKey: "ssh-ed25519 AAAAhost"}
	if got := f.driver.OperatorAccess(); got != want {
		t.Fatalf("reported %+v", got)
	}

	_ = os.Remove(filepath.Join(f.state, "argv"))
	progress, err = f.provisionOperator()
	if err != nil || strings.Contains(progress, "installed: ") {
		t.Fatalf("again: %v\n%s", err, progress)
	}
	for _, again := range []string{"sysadminctl", "dscl . -create", "dscl . -delete", "ssh-keygen", "sshd -t", "visudo", "dseditgroup -o edit", "launchctl bootstrap"} {
		if count(f.argv(), again) != 0 {
			t.Fatalf("%q again:\n%s", again, strings.Join(f.argv(), "\n"))
		}
	}
}

// A machine Symphony did not make keeps its host keys and its users' logins; one it made whose keys
// are no longer the recorded ones (a run cut short, the image's put back) gets new ones.
// Captured on macOS 27.2 from "dscl . -read /Users/<user> <attribute>", of _mbsetupuser and root.
func TestAnAttributeIsReadAsDsclPrintsIt(t *testing.T) {
	for _, c := range []struct{ attribute, printed, want string }{
		{"IsHidden", "dsAttrTypeNative:IsHidden: YES\n", "YES"},
		{"RealName", "RealName:\n Setup User\n", "Setup User"},
		{"Password", "Password: *\n", "*"},
		{"AuthenticationAuthority", "No such key: AuthenticationAuthority\n", ""},
	} {
		dscl := filepath.Join(t.TempDir(), "dscl")
		if err := os.WriteFile(dscl, []byte("#!/bin/sh\ncat <<'PRINTED'\n"+c.printed+"PRINTED\n"), 0o755); err != nil {
			t.Fatal(err)
		}
		driver := &Driver{Tools: Tools{Dscl: dscl}}
		if got, err := driver.readOperatorAttribute(context.Background(), c.attribute); err != nil || got != c.want {
			t.Errorf("%s: %q, %v", c.attribute, got, err)
		}
	}
}

func TestOnlyAHostSymphonyMadeLosesItsHostKeysAndPasswordLogins(t *testing.T) {
	f := newOperatorFixture(t)
	f.set("admin-settings", "PasswordAuthentication yes\n")
	if err := f.driver.ProvisionOperator(context.Background(), testOperatorKey, true, &bytes.Buffer{}); err != nil {
		t.Fatal(err)
	}
	requireFile(t, f.driver.sshHostKeyFile(), "the image's\n", 0o600)
	requireFile(t, f.driver.OperatorPaths.SSHDConfigFile, operatorSSHDConfig, 0o644)
	if _, err := os.Stat(f.driver.OperatorPaths.MadeHostKeyFile); !os.IsNotExist(err) || count(f.argv(), "ssh-keygen") != 0 {
		t.Fatal("the kept keys were touched")
	}

	_ = os.Remove(filepath.Join(f.state, "admin-settings"))
	_ = os.WriteFile(f.driver.OperatorPaths.MadeHostKeyFile, []byte("ssh-ed25519 AAAAanother\n"), 0o644)
	if _, err := f.provisionOperator(); err != nil {
		t.Fatal(err)
	}
	requireFile(t, f.driver.sshHostKeyFile(), "private\n", 0o644)
	requireFile(t, f.driver.OperatorPaths.MadeHostKeyFile, "ssh-ed25519 AAAAhost\n", 0o644)
}

func TestAFailedKeyGenerationLeavesTheHostItsKeys(t *testing.T) {
	f := newOperatorFixture(t)
	f.set("fail.ssh-keygen", "-A")
	if _, err := f.provisionOperator(); err == nil {
		t.Fatal("provisioned")
	}
	requireFile(t, f.driver.sshHostKeyFile(), "the image's\n", 0o600)
	if left, _ := filepath.Glob(filepath.Join(f.driver.OperatorPaths.SSHFolder, "symphony-*")); len(left) != 0 {
		t.Fatalf("left %v", left)
	}
}

func TestAHostWhereEveryUserMayUseSSHNeedsNoGroup(t *testing.T) {
	f := newOperatorFixture(t)
	progress, err := f.provisionOperator()
	if err != nil || count(f.argv(), "dseditgroup") != 0 || !strings.Contains(progress, "skipped: com.apple.access_ssh (no such group") {
		t.Fatalf("%v\n%s", err, progress)
	}
}

// A key or a mode someone changed is put back: the key file is exactly Symphony's key.
func TestAnotherKeyOrModeIsReplaced(t *testing.T) {
	f := newOperatorFixture(t)
	if _, err := f.provisionOperator(); err != nil {
		t.Fatal(err)
	}
	file := f.driver.operatorAuthorizedKeysFile()
	_ = os.WriteFile(file, []byte(testOperatorKey+"\nssh-ed25519 AAAAother\n"), 0o600)
	_ = os.Chmod(f.driver.operatorHome(), 0o755)
	if _, err := f.provisionOperator(); err != nil {
		t.Fatal(err)
	}
	requireFile(t, file, testOperatorKey+"\n", 0o600)
	if info, _ := os.Stat(f.driver.operatorHome()); info.Mode().Perm() != 0o700 {
		t.Fatalf("home mode %v", info.Mode())
	}
}

func TestAFailedOperatorStepNamesTheStepTheCommandItsStatusAndItsOutput(t *testing.T) {
	for _, failure := range []struct{ tool, arguments, step string }{
		{"sysadminctl", "-addUser", "user"},
		{"dscl", ". -delete", "user"},
		{"dscl", ". -create", "user"},
		{"chown", "-h 503:20 ", "authorized key"},
		{"ssh-keygen", "-A", "SSH host key"},
		{"sshd", "-t -f ", "sshd"},
		{"sshd", "-T -C ", "sshd"},
		{"visudo", "-c -f ", "sudoers"},
		{"sudo", "-n -u symphony-operator", "sudoers"},
		{"dscl", ". -list /Groups", "SSH access group"},
		{"dseditgroup", "-o edit", "SSH access group"},
		{"launchctl", "enable", "Remote Login"},
		{"launchctl", "bootstrap", "Remote Login"},
		{"ssh-keyscan", "-T 10 -t ed25519", "Remote Login"},
	} {
		t.Run(failure.tool+" "+failure.arguments, func(t *testing.T) {
			f := newOperatorFixture(t)
			f.set("ssh-restricted", "")
			f.set("fail."+failure.tool, failure.arguments)
			_, err := f.provisionOperator()
			if failure.tool == "chown" {
				// ownedDir's error names the tool and its stderr.
				if err == nil || !strings.HasPrefix(err.Error(), "provisioning the operator: authorized key: ") || !strings.Contains(err.Error(), "boom from chown") {
					t.Fatal(err)
				}
				return
			}
			if err == nil || !strings.HasPrefix(err.Error(), "provisioning the operator: "+failure.step+": "+f.root) ||
				!strings.Contains(err.Error(), "/"+failure.tool+" "+failure.arguments) ||
				!strings.Contains(err.Error(), " exited with status 3; stderr: boom from "+failure.tool+"; stdout: half done") {
				t.Fatal(err)
			}
			if failure.step == "sshd" {
				if _, err := os.Stat(f.driver.OperatorPaths.SSHDConfigFile); !os.IsNotExist(err) {
					t.Fatal("sshd keeps a file it refused")
				}
			}
			if failure.tool == "visudo" {
				if _, err := os.Stat(f.driver.OperatorPaths.SudoersFile); !os.IsNotExist(err) {
					t.Fatal("sudo got a file visudo refused")
				}
			}
		})
	}
}

// What a command did not say failed is checked by its effect, and named.
func TestAnAccessThatDidNotTakeFailsTheProvisioning(t *testing.T) {
	for _, c := range []struct {
		name, want string
		setup      func(*testing.T, *provisioningFixture)
	}{
		{"a password left", "user: the user symphony-operator can still authenticate with a password", func(_ *testing.T, f *provisioningFixture) { f.set("lock-stuck", "") }},
		{"a person's user of that name", `user: a user symphony-operator the agent did not make is there (its full name is "Ann")`, func(_ *testing.T, f *provisioningFixture) {
			_ = os.Mkdir(filepath.Join(f.state, "user"), 0o755)
			f.set("user/RealName", "Ann\n")
		}},
		{"a configuration that does not reach sshd", `sshd: sshd does not give symphony-operator "authenticationmethods publickey"`, func(_ *testing.T, f *provisioningFixture) {
			f.set("sshd-settings", "AuthenticationMethods any\n")
		}},
		{"a password login another file keeps", `sshd: sshd does not give admin "passwordauthentication no"`, func(_ *testing.T, f *provisioningFixture) {
			f.set("admin-settings", "AuthenticationMethods publickey\nPasswordAuthentication yes\n")
		}},
		{"a server that presents another key", "does not present the host key in ", func(_ *testing.T, f *provisioningFixture) {
			f.set("presented", "127.0.0.1 ssh-ed25519 AAAAimage\n")
		}},
		{"a sudo that is not root's", "answered \"503\", not root's 0", func(_ *testing.T, f *provisioningFixture) { f.set("sudo-uid", "503\n") }},
		{"no SSH server", "Remote Login: Remote Login is on, but no SSH server answered at ", func(t *testing.T, f *provisioningFixture) {
			f.driver.OperatorPaths.SSHAddress = greetingServer(t, "HTTP/1.1 400\r\n")
			f.driver.OperatorPaths.SSHWait = 300 * time.Millisecond
		}},
	} {
		t.Run(c.name, func(t *testing.T) {
			f := newOperatorFixture(t)
			c.setup(t, f)
			if _, err := f.provisionOperator(); err == nil || !strings.Contains(err.Error(), c.want) {
				t.Fatal(err)
			}
		})
	}
}

func TestOnlyOneEd25519PublicKeyIsTaken(t *testing.T) {
	for _, key := range []string{"", "ssh-rsa AAAA", "ssh-ed25519", "ssh-ed25519 not-base64!", testOperatorKey + "\n" + testOperatorKey, `command="x" ` + testOperatorKey} {
		f := newOperatorFixture(t)
		err := f.driver.ProvisionOperator(context.Background(), key, false, &bytes.Buffer{})
		if err == nil || !strings.Contains(err.Error(), "the authorized key is not") {
			t.Fatalf("%q: %v", key, err)
		}
		if _, err := os.Stat(filepath.Join(f.state, "argv")); !os.IsNotExist(err) {
			t.Fatalf("%q: something ran", key)
		}
	}
}

func TestAnAccessThatDoesNotReadSaysWhy(t *testing.T) {
	f := newOperatorFixture(t)
	if _, err := f.provisionOperator(); err != nil {
		t.Fatal(err)
	}
	_ = os.Remove(f.driver.sshHostKeyFile() + ".pub")
	if got := f.driver.OperatorAccess(); !got.Provisioned || got.HostKey != "" || !strings.HasPrefix(got.Error, "the SSH host key: ") {
		t.Fatalf("%+v", got)
	}
	_ = os.Remove(f.driver.operatorAuthorizedKeysFile())
	if got := f.driver.OperatorAccess(); !strings.HasPrefix(got.Error, "the operator's authorized key: ") {
		t.Fatalf("%+v", got)
	}
}

// The real sshd and visudo read what the fakes are given, on scratch files.
func TestTheRealSSHDAndVisudoTakeTheOperatorsFiles(t *testing.T) {
	const sshd, visudo, sshKeygen = "/usr/sbin/sshd", "/usr/sbin/visudo", "/usr/bin/ssh-keygen"
	for _, tool := range []string{sshd, visudo, sshKeygen} {
		if _, err := os.Stat(tool); err != nil {
			t.Skip(err)
		}
	}
	root := t.TempDir()
	run := func(tool string, args ...string) string {
		output, err := exec.Command(tool, args...).CombinedOutput()
		if err != nil {
			t.Fatalf("%s %v: %v\n%s", tool, args, err, output)
		}
		return string(output)
	}
	write := func(name, content string) string {
		path := filepath.Join(root, name)
		if err := os.WriteFile(path, []byte(content), 0o600); err != nil {
			t.Fatal(err)
		}
		return path
	}
	run(visudo, "-c", "-f", write("sudoers", operatorSudoers))
	hostKey := filepath.Join(root, "host_key")
	run(sshKeygen, "-q", "-t", "ed25519", "-N", "", "-f", hostKey)
	included := write("operator.conf", operatorSSHDConfig)
	// The main file goes on after the include, as macOS's does: the Match block ends with its file.
	main := write("sshd_config", "HostKey "+hostKey+"\nInclude "+included+"\nAuthorizedKeysFile .ssh/other\nPasswordAuthentication yes\n")
	settings := func(user string) map[string]bool {
		found := map[string]bool{}
		for _, line := range strings.Split(strings.ToLower(run(sshd, "-T", "-f", main, "-C", "user="+user+",host=localhost,addr=127.0.0.1")), "\n") {
			found[strings.TrimSpace(line)] = true
		}
		return found
	}
	operator, other := settings(OperatorUser), settings("admin")
	got := []bool{operator["authenticationmethods publickey"], operator["passwordauthentication no"], operator["kbdinteractiveauthentication no"],
		operator["authorizedkeysfile .ssh/authorized_keys"], other["authenticationmethods publickey"], other["passwordauthentication yes"]}
	if !reflect.DeepEqual(got, []bool{true, true, true, true, false, true}) {
		t.Fatalf("%v", got)
	}

	// On a host Symphony made, no later file opens a password login, for one user or for all.
	write("operator.conf", hostSSHDConfig)
	write("sshd_config", "HostKey "+hostKey+"\nInclude "+included+"\nAuthorizedKeysFile .ssh/other\nPasswordAuthentication yes\n"+
		"Match User admin\nPasswordAuthentication yes\nKbdInteractiveAuthentication yes\nAuthenticationMethods any\n")
	for _, user := range []string{OperatorUser, "admin", "root"} {
		given := settings(user)
		for _, wanted := range []string{"authenticationmethods publickey", "passwordauthentication no", "kbdinteractiveauthentication no"} {
			if !given[wanted] {
				t.Fatalf("%s has no %q", user, wanted)
			}
		}
	}
	if !settings(OperatorUser)["authorizedkeysfile .ssh/authorized_keys"] || !settings("admin")["authorizedkeysfile .ssh/other"] {
		t.Fatal("the operator's keys file is not its own")
	}
}
