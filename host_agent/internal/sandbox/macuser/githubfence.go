//go:build !windows

package macuser

import (
	"context"
	"errors"
	"fmt"
	"net"
	"os/exec"
	"strconv"
	"strings"
	"time"
)

// fenceIn loads the fence as it has to be now.
func (g *GitHubJobs) fenceIn(ctx context.Context) error {
	g.fencing.Lock()
	defer g.fencing.Unlock()
	return g.fence(ctx, g.stepping, g.desktop)
}

// fenceStep has the desktop user, for a step of user's, reach on the loopback what the job reaches, its own and the job's, and
// nothing else, until the function it answers is called.
func (g *GitHubJobs) fenceStep(ctx context.Context, user, desktop account) (end func(), err error) {
	g.fencing.Lock()
	defer g.fencing.Unlock()
	if err := g.fence(ctx, user.uid, desktop.uid); err != nil {
		return nil, fmt.Errorf("fencing the step in: %w", err)
	}
	g.stepping, g.desktop = user.uid, desktop.uid
	return func() {
		ctx, cancel := context.WithTimeout(context.Background(), controlTimeout)
		defer cancel()
		g.fencing.Lock()
		defer g.fencing.Unlock()
		g.stepping, g.desktop = "", ""
		if err := g.fence(ctx, "", ""); err != nil {
			g.Log.Printf("the fence of the GitHub jobs after a step at the desktop: %v", err)
		}
	}, nil
}

// fenceScript is run as a job's account: it has to reach a port of its own, $1, and not the agent's, $2. Its status says which
// was wrong.
const fenceScript = `/usr/bin/nc -l 127.0.0.1 "$1" > /dev/null 2>&1 < /dev/null & own=$!
trap 'kill $own 2> /dev/null' EXIT
for try in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
  /usr/bin/nc -z -w 2 127.0.0.1 "$1" > /dev/null 2>&1 && reached=1 && break
  sleep 0.1
done
[ -n "$reached" ] || exit 3
/usr/bin/nc -z -w 2 127.0.0.1 "$2" > /dev/null 2>&1 && exit 4
exit 0`

// checkFence shows with real connections that user reaches its own ports on the loopback and not another account's: the agent's,
// which any process could reach without the fence.
func checkFence(ctx context.Context, g *GitHubJobs, user account) error {
	ctx, cancel := context.WithTimeout(ctx, 30*time.Second)
	defer cancel()
	others, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		return err
	}
	defer others.Close()
	own, err := freePort()
	if err != nil {
		return err
	}
	argv := g.asUser(user, fenceScript, strconv.Itoa(own), strconv.Itoa(others.Addr().(*net.TCPAddr).Port))
	command := exec.CommandContext(ctx, argv[0], argv[1:]...)
	command.Dir, command.Env, command.WaitDelay = "/", []string{"PATH=/usr/bin:/bin"}, time.Second
	said, err := command.CombinedOutput()
	var exit *exec.ExitError
	switch {
	case err == nil:
		return nil
	case errors.As(err, &exit) && exit.ExitCode() == 3:
		return errors.New("a job does not reach a server of its own")
	case errors.As(err, &exit) && exit.ExitCode() == 4:
		return errors.New("a job reaches what other accounts serve on the VM")
	}
	return fmt.Errorf("it could not be checked: %w: %s", err, strings.TrimSpace(string(said)))
}
