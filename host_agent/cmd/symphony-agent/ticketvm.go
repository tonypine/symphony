//go:build !windows

package main

import (
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"os"
	"os/user"
	"path/filepath"
	"strconv"
	"strings"

	"github.com/tonypine/symphony/host_agent/internal/desktop"
	"github.com/tonypine/symphony/host_agent/internal/jobvm"
	"github.com/tonypine/symphony/host_agent/internal/sandbox/guest"
	"github.com/tonypine/symphony/host_agent/internal/sandbox/macuser"
	"github.com/tonypine/symphony/host_agent/internal/sandbox/runtimecache"
	"github.com/tonypine/symphony/host_agent/internal/sandbox/vmuser"
	"github.com/tonypine/symphony/host_agent/internal/vmsession"
)

// serveTicketVM is `symphony-agent serve-ticket-vm -socket <path> -proxy <http://address:port> -roots <file>`, run as root
// in a ticket's VM by the Mac's agent (package ticketvm): it serves the VM's one sandbox on the socket, root's alone.
func serveTicketVM(args []string) error {
	flags := flag.NewFlagSet("serve-ticket-vm", flag.ContinueOnError)
	socket := flags.String("socket", "", "the socket it serves on")
	proxy := flags.String("proxy", "", "the VM's way out, on the Mac")
	roots := flags.String("roots", "", "the roots the runner trusts")
	if err := flags.Parse(args); err != nil {
		return err
	}
	if err := vmuser.CheckProxy(*proxy); err != nil {
		return err
	}
	agent, err := os.Executable()
	if err != nil {
		return err
	}
	account, err := user.Lookup(jobvm.DesktopUser)
	if err != nil {
		return err
	}
	uid, uidErr := strconv.Atoi(account.Uid)
	gid, gidErr := strconv.Atoi(account.Gid)
	if err := errors.Join(uidErr, gidErr); err != nil {
		return err
	}
	logger := log.New(os.Stderr, "", log.LstdFlags)
	const state, releases = "/var/lib/symphony-ticket", "/opt/symphony/runners"
	driver := &vmuser.Driver{
		User: account.Username, Home: account.HomeDir, UID: uid, GID: gid,
		Releases: releases, State: state, Control: "/var/run/symphony",
		Proxy: *proxy, CABundle: *roots, Mise: "/opt/homebrew/bin/mise",
		Runtimes: &runtimecache.Cache{Shared: "/usr/local/share/mise", Config: "/etc/mise", Filled: filepath.Join(state, "filled"),
			Filling: filepath.Join(state, "filling"), Log: logger},
		AsUser: vmuser.AsUserInSession(agent, uid, gid, account.HomeDir), Log: logger,
	}
	// What the program itself fetches (an adapter) leaves the VM as the user's programs do.
	for _, variable := range driver.WayOut() {
		name, value, _ := strings.Cut(variable, "=")
		if err := os.Setenv(name, value); err != nil {
			return err
		}
	}
	screen := macuser.New(nil, &desktop.Jobs{Lock: &desktop.Lock{Path: desktop.DefaultLockPath, Holder: "symphony-agent"}}, agent, logger)
	if err := screen.Desktop.Lock.Ensure(); err != nil {
		return fmt.Errorf("the desktop lock file: %w", err)
	}
	screen.StateRoot = filepath.Join(state, "screen", "sandboxes")
	if err := os.MkdirAll(screen.StateRoot, 0o700); err != nil {
		return err
	}
	screen.UseOneAccount(macuser.OneAccount{Environment: driver.WayOut(), RunnerMark: vmuser.RunnerMark, FillRuntimes: driver.FillRuntimes})
	driver.Desktop = screen.VMDesktopHandler
	if err := os.Remove(*socket); err != nil && !errors.Is(err, os.ErrNotExist) {
		return err
	}
	listener, err := net.Listen("unix", *socket)
	if err != nil {
		return fmt.Errorf("the VM's socket: %w", err)
	}
	if err := os.Chmod(*socket, 0o600); err != nil {
		return err
	}
	sessions := &vmsession.Sessions{Shell: vmsession.LoginShell(account.Username), Desktop: screen.WatchedDesktop(), Log: logger}
	return http.Serve(listener, &guest.Server{Driver: driver, Releases: releases, Sessions: sessions})
}

// printVMCapabilities is `symphony-agent vm-capabilities`, run as root in the VM the tickets' VMs are cloned from: what each
// of them offers a run and the macOS it runs, as JSON.
func printVMCapabilities(out io.Writer) error {
	screen := macuser.New(nil, &desktop.Jobs{Lock: &desktop.Lock{Path: desktop.DefaultLockPath, Holder: "symphony-agent"}}, "", log.New(os.Stderr, "", 0))
	offered, err := screen.VMCapabilities()
	if err != nil {
		return err
	}
	if offered[jobvm.MacosVersionKey], err = screen.MacosVersion(); err != nil {
		return err
	}
	return json.NewEncoder(out).Encode(offered)
}

// bridgeTicketVM is `symphony-agent bridge-ticket-vm <socket>`: one connection to the VM's server, on its standard input
// and output.
func bridgeTicketVM(args []string) error {
	if len(args) != 1 {
		return errors.New("usage: bridge-ticket-vm <socket>")
	}
	return guest.Bridge(args[0], os.Stdin, os.Stdout)
}
