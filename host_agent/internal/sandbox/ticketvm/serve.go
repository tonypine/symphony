package ticketvm

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"fmt"
	"io"
	"net"
	"os"
	"strings"

	"github.com/tonypine/symphony/host_agent/internal/jobvm"
	"github.com/tonypine/symphony/host_agent/internal/sandbox/guest"
)

// What the Mac puts in a ticket's VM: this agent's program, run there as root by launchd (its serve-ticket-vm), and the
// roots its runner trusts. The program is this agent's own at every boot, whatever the copy the VM was cloned from holds.
const (
	guestProgram = jobvm.TicketAgent
	guestRoots   = "/etc/symphony-roots.pem"
	// systemRoots are the VM's own, macOS's: what its runner trusts when Symphony's certificate is a public one.
	systemRoots = "/etc/ssl/cert.pem"
	guestJob    = "/opt/symphony/ticket-agent.plist"
	guestLog    = "/var/log/symphony-ticket-agent.log"
	guestLabel  = "com.symphony.ticket-agent"
	// GuestSocket is where the VM's server listens, root's alone.
	GuestSocket = "/var/run/symphony-ticket-agent.sock"
	// ServeCommand and BridgeCommand are the agent's subcommands in the VM.
	ServeCommand  = "serve-ticket-vm"
	BridgeCommand = "bridge-ticket-vm"
)

// stateScript says whether the VM's server runs, else the digest of the program there, if any.
const stateScript = `if launchctl print "system/$1" >/dev/null 2>&1 && test -S "$2"; then echo serving; exit; fi
test ! -f "$3" || shasum -a 256 "$3" | cut -d' ' -f1`

// putScript writes its standard input as the file $1, mode $2, whole or not at all.
const putScript = `set -eu
mkdir -p "$(dirname "$1")"
cat > "$1.new"
chmod "$2" "$1.new"
mv -f "$1.new" "$1"`

// startScript loads the server's job $2 (label $1) and waits for its socket $3; one that does not come says its log, $4.
const startScript = `launchctl bootout "system/$1" >/dev/null 2>&1
rm -f "$3"
launchctl bootstrap system "$2" || exit 1
for wait in $(seq 100); do test -S "$3" && exit; sleep 0.1; done
echo "it did not listen; it said:"; tail -c 1500 "$4"; exit 1`

// serve has this agent's program serve in the VM, its way out through proxy. A server that runs is left: its run goes on.
func (d *Driver) serve(ctx context.Context, name, proxy string) error {
	said, err := d.inGuest(ctx, name, nil, stateScript, guestLabel, GuestSocket, guestProgram)
	if err != nil {
		return err
	}
	if said = strings.TrimSpace(said); said == "serving" {
		return nil
	}
	program, err := os.ReadFile(d.AgentProgram)
	if err != nil {
		return fmt.Errorf("this agent's own program: %w", err)
	}
	if digest := sha256.Sum256(program); hex.EncodeToString(digest[:]) != said {
		if err := d.put(ctx, name, program, guestProgram, "755"); err != nil {
			return err
		}
	}
	trusted := systemRoots
	if d.CABundle != "" {
		roots, err := os.ReadFile(d.CABundle)
		if err != nil {
			return fmt.Errorf("the roots a runner trusts: %w", err)
		}
		if err := d.put(ctx, name, roots, guestRoots, "644"); err != nil {
			return err
		}
		trusted = guestRoots
	}
	job := jobvm.LaunchdJob{Label: guestLabel, Log: guestLog, KeepAlive: true,
		Command: []string{guestProgram, ServeCommand, "-socket", GuestSocket, "-proxy", proxy, "-roots", trusted}}
	if err := d.put(ctx, name, []byte(job.Plist()), guestJob, "644"); err != nil {
		return err
	}
	_, err = d.inGuest(ctx, name, nil, startScript, guestLabel, guestJob, GuestSocket, guestLog)
	return err
}

func (d *Driver) put(ctx context.Context, name string, data []byte, path, mode string) error {
	if _, err := d.inGuest(ctx, name, bytes.NewReader(data), putScript, path, mode); err != nil {
		return fmt.Errorf("%s could not be put in place: %w", path, err)
	}
	return nil
}

// inGuest runs script with args as root in VM name.
func (d *Driver) inGuest(ctx context.Context, name string, stdin io.Reader, script string, args ...string) (string, error) {
	command := []string{"exec", name}
	if stdin != nil {
		command = []string{"exec", "-i", name}
	}
	command = append(command, "/usr/bin/sudo", "-n", "/bin/sh", "-c", script, "sh")
	return d.Run.Run(ctx, stdin, d.Tart, append(command, args...)...)
}

func (d *Driver) connect(name string) Guest {
	if d.Connect != nil {
		return d.Connect(name)
	}
	return guest.NewClient(func(ctx context.Context) (net.Conn, error) {
		return guest.Dial(ctx, d.Tart, "exec", "-i", name, "/usr/bin/sudo", "-n", guestProgram, BridgeCommand, GuestSocket)
	})
}
