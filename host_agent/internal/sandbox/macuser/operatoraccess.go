//go:build !windows

package macuser

import (
	"bufio"
	"context"
	"encoding/base64"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"path/filepath"
	"strings"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/manifest"
)

// OperatorUser is the user a person's SSH session on a macOS host VM opens as (`symphony host ssh`):
// hidden, with no password, reached only with Symphony's operator key, and root through sudo.
const OperatorUser = "symphony-operator"

// operatorFullName is the operator user's full name: an account of OperatorUser's name with another
// one is not the agent's, and is refused rather than taken over.
const operatorFullName = "Symphony operator"

// ProvisionOperator gives a macOS host VM, once, at its provisioning (`symphony-agent
// provision-operator`, run as root by the enrolment script), the way in a person diagnoses it by:
//
//   - the hidden user OperatorUser, not an admin, with a shell and no way to authenticate by password;
//   - its authorized_keys (0600, in a home and a .ssh of 0700), exactly authorizedKey;
//   - SSH host keys of its own, in place of the image's, which every VM of that image shares: the
//     ed25519 one is reported to Symphony (OperatorAccess), which pins it;
//   - sshd taking only public keys, for every user: Remote Login is on, and the image's own admin
//     has a password anyone knows. Checked with `sshd -t` before the file is put in place and in
//     sshd's whole configuration (`sshd -T`) after;
//   - its sudoers file (0440), checked with visudo before it is put in place and by a sudo after;
//   - the user in the SSH service's access group, where there is one;
//   - Remote Login on, checked by the SSH server on the loopback presenting that host key.
//
// keepSSHSettings is for a machine Symphony did not make (the CI VM, kept between jobs): its host
// keys stay, and only the operator's logins are limited to public keys.
//
// authorizedKey is the public half: the private one never leaves Symphony. Every step reads the
// host's state first, so a second run changes nothing. The progress and the errors are
// ProvisionDesktop's.
func (d *Driver) ProvisionOperator(ctx context.Context, authorizedKey string, keepSSHSettings bool, progress io.Writer) error {
	authorizedKey, err := parseAuthorizedKey(authorizedKey)
	if err != nil {
		return fmt.Errorf("provisioning the operator: %w", err)
	}
	steps := []struct {
		name string
		run  func(context.Context, io.Writer) error
	}{
		{"user", d.ensureOperatorUser},
		{"authorized key", func(ctx context.Context, progress io.Writer) error {
			return d.ensureOperatorAuthorizedKey(ctx, authorizedKey, progress)
		}},
		{"SSH host key", func(ctx context.Context, progress io.Writer) error {
			if keepSSHSettings {
				return d.ensureSSHHostKey(ctx, progress)
			}
			return d.ensureOwnSSHHostKeys(ctx, progress)
		}},
		{"sshd", func(ctx context.Context, progress io.Writer) error {
			return d.ensureSSHDConfig(ctx, keepSSHSettings, progress)
		}},
		{"sudoers", d.ensureOperatorSudoers},
		{"SSH access group", d.ensureOperatorSSHAccess},
		{"Remote Login", d.ensureRemoteLogin},
	}
	for _, step := range steps {
		if err := step.run(ctx, progress); err != nil {
			return fmt.Errorf("provisioning the operator: %s: %w", step.name, err)
		}
	}
	return nil
}

// OperatorPaths are the places ProvisionOperator writes and reads besides the operator's home.
type OperatorPaths struct {
	// SSHFolder is sshd's configuration folder. SSHDConfigFile is the operator's part of it, named
	// to be read before any other: sshd keeps the first value a Match block gives.
	SSHFolder      string
	SSHDConfigFile string
	// MadeHostKeyFile records the ed25519 public host key the agent made, so a second run knows it.
	MadeHostKeyFile string
	// SudoersFile has no dot in its name: sudo skips one that does.
	SudoersFile string
	// SSHAddress is where this host's own SSH server answers, and SSHWait how long Remote Login has
	// to start it.
	SSHAddress string
	SSHWait    time.Duration
}

// DefaultOperatorPaths are macOS's places.
func DefaultOperatorPaths() OperatorPaths {
	return OperatorPaths{
		SSHFolder:       "/etc/ssh",
		SSHDConfigFile:  "/etc/ssh/sshd_config.d/010-symphony-operator.conf",
		MadeHostKeyFile: "/etc/ssh/symphony-made-host-key",
		SudoersFile:     "/etc/sudoers.d/symphony-operator",
		SSHAddress:      "127.0.0.1:22",
		SSHWait:         15 * time.Second,
	}
}

// parseAuthorizedKey is text as one authorized_keys line: an ed25519 public key with no options,
// so nothing else ever reaches the file.
func parseAuthorizedKey(text string) (string, error) {
	text = strings.TrimSpace(text)
	fields := strings.Fields(text)
	if strings.ContainsAny(text, "\r\n") || len(fields) < 2 || fields[0] != "ssh-ed25519" {
		return "", errors.New("the authorized key is not one ssh-ed25519 public key")
	}
	if _, err := base64.StdEncoding.DecodeString(fields[1]); err != nil {
		return "", fmt.Errorf("the authorized key is not an ssh-ed25519 public key: %w", err)
	}
	return text, nil
}

func (d *Driver) operatorHome() string { return filepath.Join(d.HomeRoot, OperatorUser) }

func (d *Driver) operatorAuthorizedKeysFile() string {
	return filepath.Join(d.operatorHome(), ".ssh", "authorized_keys")
}

func (d *Driver) sshHostKeyFile() string {
	return filepath.Join(d.OperatorPaths.SSHFolder, "ssh_host_ed25519_key")
}

// readOperatorAttribute is the operator's dscl attribute, "" when the user has none: dscl says so
// with status 0, so what it says is read, not its status. An attribute Open Directory has no standard
// name for, as IsHidden, is answered as dsAttrTypeNative:IsHidden.
func (d *Driver) readOperatorAttribute(ctx context.Context, attribute string) (string, error) {
	command := stepCommand{tool: d.Tools.Dscl, args: []string{".", "-read", "/Users/" + OperatorUser, attribute}}
	output, err := runStepCommandForCombinedOutput(ctx, command)
	if err != nil {
		return "", err
	}
	if strings.Contains(output, "No such key") {
		return "", nil
	}
	value, found := strings.CutPrefix(strings.TrimPrefix(strings.TrimSpace(output), "dsAttrTypeNative:"), attribute+":")
	if !found {
		return "", fmt.Errorf("%s answered no %s: %s", command.getCommandLine(), attribute, getTail(output, commandOutputTailSize))
	}
	return strings.TrimSpace(value), nil
}

// ensureOperatorUser makes the user and leaves it with no way to authenticate but its key.
// sysadminctl makes an account with an empty password when it is given none, so a lock that did not
// take ends the provisioning, before sudo knows the user.
func (d *Driver) ensureOperatorUser(ctx context.Context, progress io.Writer) error {
	_, found, err := d.lookup(ctx, OperatorUser)
	if err != nil {
		return err
	}
	if !found {
		add := stepCommand{tool: d.Tools.Sysadminctl, args: []string{"-addUser", OperatorUser, "-fullName", operatorFullName, "-shell", "/bin/zsh", "-home", d.operatorHome()}}
		if _, err := runStepCommand(ctx, add); err != nil {
			return err
		}
		if _, found, err = d.lookup(ctx, OperatorUser); err != nil {
			return err
		}
		if !found {
			return fmt.Errorf("the user is not there after %s", add.getCommandLine())
		}
	}
	fullName, err := d.readOperatorAttribute(ctx, "RealName")
	if err != nil {
		return err
	}
	if fullName != operatorFullName {
		return fmt.Errorf("a user %s the agent did not make is there (its full name is %q): nothing of it was changed", OperatorUser, fullName)
	}
	changed := !found
	authority, err := d.readOperatorAttribute(ctx, "AuthenticationAuthority")
	if err != nil {
		return err
	}
	if authority != "" {
		if _, err := runStepCommand(ctx, stepCommand{tool: d.Tools.Dscl, args: []string{".", "-delete", "/Users/" + OperatorUser, "AuthenticationAuthority"}}); err != nil {
			return err
		}
		changed = true
	}
	for _, wanted := range []struct{ attribute, value string }{{"Password", "*"}, {"IsHidden", "1"}} {
		value, err := d.readOperatorAttribute(ctx, wanted.attribute)
		if err != nil {
			return err
		}
		if value == wanted.value {
			continue
		}
		if _, err := runStepCommand(ctx, stepCommand{tool: d.Tools.Dscl, args: []string{".", "-create", "/Users/" + OperatorUser, wanted.attribute, wanted.value}}); err != nil {
			return err
		}
		changed = true
	}
	if authority, err = d.readOperatorAttribute(ctx, "AuthenticationAuthority"); err != nil {
		return err
	}
	password, err := d.readOperatorAttribute(ctx, "Password")
	if err != nil {
		return err
	}
	if authority != "" || password != "*" {
		return fmt.Errorf("the user %s can still authenticate with a password after it was locked", OperatorUser)
	}
	if changed {
		printInstalled(progress, "user "+OperatorUser+", hidden, with no password")
	} else {
		printSkipped(progress, "user "+OperatorUser, "present")
	}
	return nil
}

func (d *Driver) ensureOperatorAuthorizedKey(ctx context.Context, authorizedKey string, progress io.Writer) error {
	user, found, err := d.lookup(ctx, OperatorUser)
	if err != nil {
		return err
	}
	if !found {
		return fmt.Errorf("no user %s", OperatorUser)
	}
	file := d.operatorAuthorizedKeysFile()
	// sshd refuses a key in a folder others may write, and no other user may read these. Asserted at
	// every run, files already there included.
	home := filepath.Base(d.operatorHome())
	for _, steps := range [][]string{{home}, {home, filepath.Base(filepath.Dir(file))}} {
		if _, err := d.ownedDir(user, d.HomeRoot, steps...); err != nil {
			return err
		}
		if err := os.Chmod(filepath.Join(append([]string{d.HomeRoot}, steps...)...), 0o700); err != nil {
			return err
		}
	}
	content := authorizedKey + "\n"
	inPlace := isFileInPlace(file, content, 0o600)
	if !inPlace {
		if err := replaceFile(file, []byte(content), 0o600); err != nil {
			return err
		}
	}
	if _, err := runStepCommand(ctx, stepCommand{tool: d.Tools.Chown, args: []string{"-h", user.owner(), file}}); err != nil {
		return err
	}
	if inPlace {
		printSkipped(progress, file, "in place")
	} else {
		printInstalled(progress, file)
	}
	return nil
}

// isFileInPlace says whether path is a regular file of mode holding exactly content.
func isFileInPlace(path, content string, mode os.FileMode) bool {
	info, err := os.Lstat(path)
	if err != nil || !info.Mode().IsRegular() || info.Mode().Perm() != mode {
		return false
	}
	data, err := os.ReadFile(path)
	return err == nil && string(data) == content
}

// ensureOwnSSHHostKeys replaces, once, the host keys the image came with. The record is written last,
// and holds the key it speaks of: a run cut short, or keys someone else put there, are replaced. sshd
// needs no restart: launchd starts one per connection, and ensureRemoteLogin checks what it presents.
func (d *Driver) ensureOwnSSHHostKeys(ctx context.Context, progress io.Writer) error {
	record := d.OperatorPaths.MadeHostKeyFile
	if made, err := os.ReadFile(record); err == nil {
		if current, err := d.readSSHHostKey(); err == nil && strings.TrimSpace(string(made)) == current {
			printSkipped(progress, "SSH host keys", "made by the agent")
			return nil
		}
	} else if !os.IsNotExist(err) {
		return err
	}
	// Made aside (ssh-keygen -f is a prefix of /etc/ssh), so a failure leaves the host its keys.
	folder := d.OperatorPaths.SSHFolder
	scratch, err := os.MkdirTemp(folder, "symphony-host-keys.")
	if err != nil {
		return err
	}
	defer os.RemoveAll(scratch)
	made := filepath.Join(scratch, "etc", "ssh")
	if err := os.MkdirAll(made, 0o700); err != nil {
		return err
	}
	if _, err := runStepCommand(ctx, stepCommand{tool: d.Tools.SSHKeygen, args: []string{"-A", "-f", scratch}}); err != nil {
		return err
	}
	if _, err := readPublicHostKey(filepath.Join(made, filepath.Base(d.sshHostKeyFile())+".pub")); err != nil {
		return err
	}
	old, err := filepath.Glob(filepath.Join(folder, "ssh_host_*"))
	if err != nil {
		return err
	}
	for _, path := range old {
		if err := os.Remove(path); err != nil {
			return err
		}
	}
	entries, err := os.ReadDir(made)
	if err != nil {
		return err
	}
	for _, entry := range entries {
		if err := os.Rename(filepath.Join(made, entry.Name()), filepath.Join(folder, entry.Name())); err != nil {
			return err
		}
	}
	hostKey, err := d.readSSHHostKey()
	if err != nil {
		return err
	}
	if err := replaceFile(record, []byte(hostKey+"\n"), 0o644); err != nil {
		return err
	}
	printInstalled(progress, "SSH host keys of this host's own")
	return nil
}

// ensureSSHHostKey makes the host keys macOS has not made yet, and keeps those there.
func (d *Driver) ensureSSHHostKey(ctx context.Context, progress io.Writer) error {
	file := d.sshHostKeyFile()
	if _, err := os.Stat(file); err == nil {
		if _, err := d.readSSHHostKey(); err != nil {
			return err
		}
		printSkipped(progress, "SSH host key "+file, "present")
		return nil
	} else if !os.IsNotExist(err) {
		return err
	}
	if _, err := runStepCommand(ctx, stepCommand{tool: d.Tools.SSHKeygen, args: []string{"-A"}}); err != nil {
		return err
	}
	if _, err := d.readSSHHostKey(); err != nil {
		return err
	}
	printInstalled(progress, "SSH host key "+file)
	return nil
}

// readSSHHostKey is the host's ed25519 public host key as a known_hosts line holds it: its type and
// the key, without its comment.
func (d *Driver) readSSHHostKey() (string, error) {
	return readPublicHostKey(d.sshHostKeyFile() + ".pub")
}

func readPublicHostKey(file string) (string, error) {
	data, err := os.ReadFile(file)
	if err != nil {
		return "", fmt.Errorf("the SSH host key: %w", err)
	}
	fields := strings.Fields(string(data))
	if len(fields) < 2 || fields[0] != "ssh-ed25519" {
		return "", fmt.Errorf("the SSH host key: %s holds no ssh-ed25519 key", file)
	}
	return fields[0] + " " + fields[1], nil
}

// operatorSSHDConfig is the operator's part of sshd's configuration. AuthorizedKeysFile is named so
// no other file gives the user a key.
const operatorSSHDConfig = "# Symphony's operator (symphony host ssh): its key, never a password.\n" +
	"Match User " + OperatorUser + "\n" +
	"\tAuthenticationMethods publickey\n" +
	"\tPubkeyAuthentication yes\n" +
	"\tPasswordAuthentication no\n" +
	"\tKbdInteractiveAuthentication no\n" +
	"\tAuthorizedKeysFile .ssh/authorized_keys\n"

// publicKeysOnly are sshd's settings that let no one in by a password.
const publicKeysOnly = "AuthenticationMethods publickey\nPasswordAuthentication no\nKbdInteractiveAuthentication no\n"

// hostSSHDConfig is the part of a host Symphony made: public keys only, for every user. Said twice: a
// Match block wins over the global settings, so "Match all" comes before any other file's block.
const hostSSHDConfig = "# Symphony: no one logs in by a password.\n" + publicKeysOnly + "Match all\n" + publicKeysOnly + operatorSSHDConfig

func (d *Driver) ensureSSHDConfig(ctx context.Context, keepSSHSettings bool, progress io.Writer) error {
	file, config := d.OperatorPaths.SSHDConfigFile, hostSSHDConfig
	if keepSSHSettings {
		config = operatorSSHDConfig
	}
	check := func() error {
		if err := d.checkOperatorSSHD(ctx); err != nil || keepSSHSettings {
			return err
		}
		return d.checkPublicKeysOnly(ctx)
	}
	if isFileInPlace(file, config, 0o644) {
		if err := check(); err != nil {
			return err
		}
		printSkipped(progress, file, "in place")
		return nil
	}
	// Beside the folder sshd includes, never in it: sshd reads every file there.
	candidate := filepath.Join(d.OperatorPaths.SSHFolder, "symphony-operator.conf.candidate")
	if err := replaceFile(candidate, []byte(config), 0o644); err != nil {
		return err
	}
	defer os.Remove(candidate)
	if _, err := runStepCommand(ctx, stepCommand{tool: d.Tools.Sshd, args: []string{"-t", "-f", candidate}}); err != nil {
		return err
	}
	if err := os.MkdirAll(filepath.Dir(file), 0o755); err != nil {
		return err
	}
	if err := os.Rename(candidate, file); err != nil {
		return err
	}
	if err := check(); err != nil {
		// Never leave sshd a configuration it refuses: that would close every other way in.
		return errors.Join(err, removeFile(file))
	}
	printInstalled(progress, file)
	return nil
}

func removeFile(path string) error {
	if err := os.Remove(path); err != nil && !os.IsNotExist(err) {
		return err
	}
	return nil
}

// checkPublicKeysOnly checks that sshd's whole configuration takes no password from any user a person
// could log in as: every account but the system's own (_name).
func (d *Driver) checkPublicKeysOnly(ctx context.Context) error {
	users, err := runStepCommand(ctx, stepCommand{tool: d.Tools.Dscl, args: []string{".", "-list", "/Users"}})
	if err != nil {
		return err
	}
	for _, user := range strings.Fields(string(users)) {
		if strings.HasPrefix(user, "_") {
			continue
		}
		if err := d.checkSSHD(ctx, user, "authenticationmethods publickey", "passwordauthentication no", "kbdinteractiveauthentication no"); err != nil {
			return err
		}
	}
	return nil
}

// checkOperatorSSHD checks sshd's whole configuration (`sshd -T` runs the test of -t too) and that
// it gives the operator public keys only, and the host key Symphony pins: a main file that includes
// no folder, or an earlier Match block, would not.
func (d *Driver) checkOperatorSSHD(ctx context.Context) error {
	return d.checkSSHD(ctx, OperatorUser, "authenticationmethods publickey", "pubkeyauthentication yes", "passwordauthentication no",
		"kbdinteractiveauthentication no", "authorizedkeysfile .ssh/authorized_keys", "hostkey "+d.sshHostKeyFile())
}

// checkSSHD checks that sshd, with its whole configuration, gives user every wanted setting: a line of
// `sshd -T`, its keyword in lower case.
func (d *Driver) checkSSHD(ctx context.Context, user string, wantedSettings ...string) error {
	read := stepCommand{tool: d.Tools.Sshd, args: []string{"-T", "-C", "user=" + user + ",host=localhost,addr=127.0.0.1"}}
	output, err := runStepCommand(ctx, read)
	if err != nil {
		return err
	}
	settings := map[string]bool{}
	for _, line := range strings.Split(string(output), "\n") {
		keyword, value, _ := strings.Cut(strings.TrimSpace(line), " ")
		settings[strings.ToLower(keyword)+" "+value] = true
	}
	for _, wanted := range wantedSettings {
		if !settings[wanted] {
			return fmt.Errorf("sshd does not give %s %q once %s is in place (%s)", user, wanted, d.OperatorPaths.SSHDConfigFile, read.getCommandLine())
		}
	}
	return nil
}

// operatorSudoers lets the operator run anything as anyone, asking for no password: it has none.
const operatorSudoers = OperatorUser + " ALL=(ALL) NOPASSWD: ALL\n"

func (d *Driver) ensureOperatorSudoers(ctx context.Context, progress io.Writer) error {
	file := d.OperatorPaths.SudoersFile
	inPlace := isFileInPlace(file, operatorSudoers, 0o440)
	if !inPlace {
		// sudo skips a name with a dot, so the file is read by no one until it is checked.
		candidate := file + ".candidate"
		if err := replaceFile(candidate, []byte(operatorSudoers), 0o440); err != nil {
			return err
		}
		defer os.Remove(candidate)
		for _, command := range []stepCommand{
			{tool: d.Tools.Chown, args: []string{"root:wheel", candidate}},
			{tool: d.Tools.Visudo, args: []string{"-c", "-f", candidate}},
		} {
			if _, err := runStepCommand(ctx, command); err != nil {
				return err
			}
		}
		if err := os.Rename(candidate, file); err != nil {
			return err
		}
	}
	// As the operator, with no one to type a password: what a session does.
	become := stepCommand{tool: d.Tools.Sudo, args: []string{"-n", "-u", OperatorUser, d.Tools.Sudo, "-n", d.Tools.ID, "-u"}}
	uid, err := runStepCommand(ctx, become)
	if err != nil {
		return err
	}
	if strings.TrimSpace(string(uid)) != "0" {
		return fmt.Errorf("%s answered %q, not root's 0", become.getCommandLine(), strings.TrimSpace(string(uid)))
	}
	if inPlace {
		printSkipped(progress, file, "in place")
	} else {
		printInstalled(progress, file)
	}
	return nil
}

// sshAccessGroup is the SSH service's access group: where it exists, only its members log in by SSH.
const sshAccessGroup = "com.apple.access_ssh"

func (d *Driver) ensureOperatorSSHAccess(ctx context.Context, progress io.Writer) error {
	groups, err := runStepCommand(ctx, stepCommand{tool: d.Tools.Dscl, args: []string{".", "-list", "/Groups"}})
	if err != nil {
		return err
	}
	restricted := false
	for _, group := range strings.Split(string(groups), "\n") {
		restricted = restricted || strings.TrimSpace(group) == sshAccessGroup
	}
	if !restricted {
		printSkipped(progress, sshAccessGroup, "no such group: SSH lets every user in")
		return nil
	}
	check := stepCommand{tool: d.Tools.Dseditgroup, args: []string{"-o", "checkmember", "-m", OperatorUser, sshAccessGroup}}
	if _, err := runStepCommand(ctx, check); err == nil {
		printSkipped(progress, OperatorUser+" in "+sshAccessGroup, "a member")
		return nil
	}
	// A check that failed for another reason than "not a member" fails the edit too, or the check after it.
	for _, command := range []stepCommand{
		{tool: d.Tools.Dseditgroup, args: []string{"-o", "edit", "-a", OperatorUser, "-t", "user", sshAccessGroup}},
		check,
	} {
		if _, err := runStepCommand(ctx, command); err != nil {
			return err
		}
	}
	printInstalled(progress, OperatorUser+" in "+sshAccessGroup)
	return nil
}

// sshService is Remote Login's launchd service, and sshServiceFile its job.
const (
	sshService     = "system/com.openssh.sshd"
	sshServiceFile = "/System/Library/LaunchDaemons/ssh.plist"
)

// ensureRemoteLogin turns Remote Login on through launchd: systemsetup -setremotelogin needs Full
// Disk Access, which the guest's agent running this may not have. It is enabled at every run, so it
// is on after the next boot too, not only loaded now.
func (d *Driver) ensureRemoteLogin(ctx context.Context, progress io.Writer) error {
	if _, err := runStepCommand(ctx, stepCommand{tool: d.Tools.Launchctl, args: []string{"enable", sshService}}); err != nil {
		return err
	}
	_, err := runStepCommand(ctx, stepCommand{tool: d.Tools.Launchctl, args: []string{"print", sshService}})
	loaded := err == nil
	if !loaded {
		if _, err := runStepCommand(ctx, stepCommand{tool: d.Tools.Launchctl, args: []string{"bootstrap", "system", sshServiceFile}}); err != nil {
			return err
		}
	}
	if err := awaitSSHServer(ctx, d.OperatorPaths.SSHAddress, d.OperatorPaths.SSHWait); err != nil {
		return err
	}
	if err := d.checkPresentedHostKey(ctx); err != nil {
		return err
	}
	if loaded {
		printSkipped(progress, "Remote Login", "on")
	} else {
		printInstalled(progress, "Remote Login")
	}
	return nil
}

// checkPresentedHostKey checks that the SSH server presents the host key this host reports.
func (d *Driver) checkPresentedHostKey(ctx context.Context) error {
	hostKey, err := d.readSSHHostKey()
	if err != nil {
		return err
	}
	host, port, err := net.SplitHostPort(d.OperatorPaths.SSHAddress)
	if err != nil {
		return err
	}
	scan := stepCommand{tool: d.Tools.SSHKeyscan, args: []string{"-T", "10", "-t", "ed25519", "-p", port, host}}
	presented, err := runStepCommand(ctx, scan)
	if err != nil {
		return err
	}
	for _, line := range strings.Split(string(presented), "\n") {
		if _, key, found := strings.Cut(strings.TrimSpace(line), " "); found && key == hostKey {
			return nil
		}
	}
	return fmt.Errorf("the SSH server at %s does not present the host key in %s.pub: %s answered %q", d.OperatorPaths.SSHAddress, d.sshHostKeyFile(), scan.getCommandLine(), getTail(string(presented), commandOutputTailSize))
}

// awaitSSHServer waits at most wait for an SSH server to greet at address.
func awaitSSHServer(ctx context.Context, address string, wait time.Duration) error {
	ctx, cancel := context.WithTimeout(ctx, wait)
	defer cancel()
	for {
		err := readSSHGreeting(ctx, address)
		if err == nil {
			return nil
		}
		select {
		case <-ctx.Done():
			return fmt.Errorf("Remote Login is on, but no SSH server answered at %s within %s: %w", address, wait, err)
		case <-time.After(250 * time.Millisecond):
		}
	}
}

func readSSHGreeting(ctx context.Context, address string) error {
	connection, err := (&net.Dialer{}).DialContext(ctx, "tcp", address)
	if err != nil {
		return err
	}
	defer connection.Close()
	if deadline, ok := ctx.Deadline(); ok {
		_ = connection.SetReadDeadline(deadline)
	}
	greeting, err := bufio.NewReader(connection).ReadString('\n')
	if err != nil {
		return fmt.Errorf("reading its greeting: %w", err)
	}
	if !strings.HasPrefix(greeting, "SSH-") {
		return fmt.Errorf("it greeted with %q", strings.TrimSpace(greeting))
	}
	return nil
}

// OperatorAccess is how a person's SSH session reaches this host, for its report: the key the
// operator user lets in and the host key to pin, read from the files sshd reads, so a recreated VM
// reports its own. A host with no operator user (made before it, or not provisioned by Symphony)
// says it was not provisioned; one whose files do not read says why.
func (d *Driver) OperatorAccess() manifest.OperatorAccess {
	// The sudoers file comes after the key and sshd's part: without it there is no operator.
	if _, err := os.Stat(d.OperatorPaths.SudoersFile); os.IsNotExist(err) {
		return manifest.OperatorAccess{}
	} else if err != nil {
		return manifest.OperatorAccess{Error: err.Error()}
	}
	access := manifest.OperatorAccess{Provisioned: true}
	authorizedKey, err := os.ReadFile(d.operatorAuthorizedKeysFile())
	if err != nil {
		access.Error = fmt.Sprintf("the operator's authorized key: %v", err)
		return access
	}
	access.AuthorizedKey = strings.TrimSpace(string(authorizedKey))
	if access.HostKey, err = d.readSSHHostKey(); err != nil {
		access.Error = err.Error()
	}
	return access
}
