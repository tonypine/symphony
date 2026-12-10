//go:build !windows

package macuser

import (
	"bytes"
	"context"
	"crypto/rand"
	"errors"
	"fmt"
	"math/big"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
)

// The desktop user (DesktopUser) is the host's to keep, as the runtime fills' account is: the agent
// makes it at every start (EnsureDesktopUser) and before it makes a sandbox, whose home names it in
// an access entry, so a host VM needs nothing of a person's provisioning to run desktop jobs. It is a
// standard user (not an admin), hidden from the login window, in the _developer group (xcodebuild
// test runs as it), holding no secrets, and the one macOS logs in at the desktop by itself at boot:
// loginwindow's autoLoginUser, with its password in /etc/kcpassword.
//
// The password is made here, random, and never written anywhere else, logged or put on a command
// line: dscl reads it on its standard input. /etc/kcpassword (root's, 0600) is what the auto-login
// reads, and it holds nothing but the password of an account that holds nothing. A password is set
// again only while the auto-login is not the desktop user's or the file is missing (a person changed
// it); the user's login keychain, which the old password locked, is removed then, so the next login
// asks no one for it. The auto-login takes effect at the next boot: until the desktop user is at the
// desktop, desktop jobs are refused and the host does not offer the desktop (Capabilities).

// desktopUserName is the desktop user's name: DesktopUser, or desktopUser where a test sets it.
func (d *Driver) desktopUserName() string {
	if d.desktopUser != "" {
		return d.desktopUser
	}
	return DesktopUser
}

// DesktopState is what EnsureDesktopUser found and did.
type DesktopState struct {
	// Made: the user was not there and was made now.
	Made bool
	// AutoLoginSet: the auto-login was set to the desktop user now; it logs in at the next boot.
	AutoLoginSet bool
	// AtDesktop: the desktop user is the one logged in at the desktop now.
	AtDesktop bool
}

// desktopPasswordLength is the random password's length, in letters and digits.
const desktopPasswordLength = 24

// kcpasswordKey is loginwindow's key for /etc/kcpassword: the password XORed with it, cycling,
// padded with zeros to a multiple of 12 bytes.
var kcpasswordKey = []byte{0x7D, 0x89, 0x52, 0x23, 0xD2, 0xBC, 0xDD, 0xEA, 0xA3, 0xB9, 0x1F}

// EnsureDesktopUser makes the desktop user and its auto-login when they are not there, as the
// comment above says, and answers what it found and did.
func (d *Driver) EnsureDesktopUser(ctx context.Context) (DesktopState, error) {
	name := d.desktopUserName()
	d.desktopMu.Lock()
	defer d.desktopMu.Unlock()
	var state DesktopState
	user, found, err := d.lookup(ctx, name)
	if err != nil {
		return state, err
	}
	home := filepath.Join(d.HomeRoot, name)
	if !found {
		// Not -admin, and no -password: the password is set below, through dscl's standard input.
		// sysadminctl makes no user whose full name another has, so a scratch account's names it.
		fullName := "Symphony desktop"
		if name != DesktopUser {
			fullName += " " + name
		}
		if _, err := d.run(ctx, d.Tools.Sysadminctl, "-addUser", name, "-fullName", fullName, "-home", home); err != nil {
			return state, err
		}
		if user, found, err = d.lookup(ctx, name); err == nil && !found {
			err = fmt.Errorf("user %s is not there after sysadminctl made it", name)
		}
		if err != nil {
			return state, err
		}
		state.Made = true
		if _, err := d.run(ctx, d.Tools.Createhomedir, "-c", "-u", name); err != nil {
			return state, err
		}
	}
	if _, err := d.run(ctx, d.Tools.Dscl, ".", "-create", "/Users/"+name, "IsHidden", "1"); err != nil {
		return state, err
	}
	if _, err := d.run(ctx, d.Tools.Dseditgroup, "-o", "checkmember", "-m", name, "_developer"); err != nil {
		if _, err := d.run(ctx, d.Tools.Dseditgroup, "-o", "edit", "-a", name, "-t", "user", "_developer"); err != nil {
			return state, err
		}
	}
	if state.Made || !d.autoLoginIsDesktopUser(ctx, name) {
		if err := d.setAutoLogin(ctx, name, home, !state.Made); err != nil {
			return state, err
		}
		state.AutoLoginSet = true
	}
	console, atDesktop, err := d.consoleUser(ctx)
	state.AtDesktop = err == nil && atDesktop && console.uid == user.uid
	return state, nil
}

// autoLoginIsDesktopUser says whether loginwindow logs the desktop user (name) in at boot, with a
// password file to do it with.
func (d *Driver) autoLoginIsDesktopUser(ctx context.Context, name string) bool {
	output, err := d.run(ctx, d.Tools.Defaults, "read", d.LoginWindowPreferences, "autoLoginUser")
	if err != nil || strings.TrimSpace(string(output)) != name {
		return false
	}
	info, err := os.Lstat(d.KcpasswordFile)
	return err == nil && info.Mode().IsRegular() && info.Size() > 0
}

// setAutoLogin gives the desktop user a new random password, writes it to the password file the
// auto-login reads, and makes the desktop user loginwindow's auto-login. An account that was there
// before loses its login keychain, which its old password locked.
func (d *Driver) setAutoLogin(ctx context.Context, name, home string, existed bool) error {
	password, err := randomPassword()
	if err != nil {
		return err
	}
	if err := d.setPassword(ctx, name, password); err != nil {
		return err
	}
	if existed {
		if err := removeLoginKeychain(home); err != nil {
			return fmt.Errorf("the login keychain its old password locked: %w", err)
		}
	}
	if err := writeKcpassword(d.KcpasswordFile, password); err != nil {
		return err
	}
	_, err = d.run(ctx, d.Tools.Defaults, "write", d.LoginWindowPreferences, "autoLoginUser", name)
	return err
}

// setPassword sets the desktop user's password with dscl, which reads it on its standard input. In
// that mode dscl says a failure only in its output ("DS Error").
func (d *Driver) setPassword(ctx context.Context, name, password string) error {
	command := exec.CommandContext(ctx, d.Tools.Dscl, ".")
	command.Stdin = strings.NewReader("passwd /Users/" + name + " " + password + "\nquit\n")
	var output bytes.Buffer
	command.Stdout, command.Stderr = &output, &output
	err := command.Run()
	if err == nil && strings.Contains(strings.ToLower(output.String()), "error") {
		err = errors.New("dscl refused the password")
	}
	if err != nil {
		// The output may echo the line it read: it is never part of the error.
		return fmt.Errorf("setting the password of %s: %w", name, err)
	}
	return nil
}

func randomPassword() (string, error) {
	const letters = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789"
	password := make([]byte, desktopPasswordLength)
	for i := range password {
		n, err := rand.Int(rand.Reader, big.NewInt(int64(len(letters))))
		if err != nil {
			return "", err
		}
		password[i] = letters[n.Int64()]
	}
	return string(password), nil
}

// kcpassword is password as /etc/kcpassword holds it.
func kcpassword(password string) []byte {
	length := (len(password)/12 + 1) * 12
	encoded := make([]byte, length)
	for i := range encoded {
		var b byte
		if i < len(password) {
			b = password[i]
		}
		encoded[i] = b ^ kcpasswordKey[i%len(kcpasswordKey)]
	}
	return encoded
}

// writeKcpassword writes the password file, root's and 0600, in place of whatever the path held.
func writeKcpassword(path, password string) error {
	if err := os.Remove(path); err != nil && !os.IsNotExist(err) {
		return err
	}
	file, err := os.OpenFile(path, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0o600)
	if err != nil {
		return err
	}
	if _, err := file.Write(kcpassword(password)); err != nil {
		file.Close()
		return err
	}
	return file.Close()
}

// removeLoginKeychain removes the user's login keychain, never through a link: the folders on the
// way are the user's to swap.
func removeLoginKeychain(home string) error {
	keychains := home
	for _, folder := range []string{"Library", "Keychains"} {
		keychains = filepath.Join(keychains, folder)
		info, err := os.Lstat(keychains)
		if os.IsNotExist(err) {
			return nil
		}
		if err != nil {
			return err
		}
		if !info.IsDir() {
			return fmt.Errorf("%s is not a folder", keychains)
		}
	}
	for _, name := range []string{"login.keychain-db", "login.keychain"} {
		if err := os.Remove(filepath.Join(keychains, name)); err != nil && !os.IsNotExist(err) {
			return err
		}
	}
	return nil
}
