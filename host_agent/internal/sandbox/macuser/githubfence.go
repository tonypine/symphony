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
	return g.fence(ctx)
}

// FenceAtStart loads the fence at the agent's start, once the VM has an account of GitHub jobs: pf forgot it when the VM
// started, and a LaunchAgent a step left that could not be removed starts at the desktop user's login, before any job loads it.
func (g *GitHubJobs) FenceAtStart(ctx context.Context) error {
	if err := g.fenceIn(ctx); err != nil {
		return fmt.Errorf("the fence of the accounts of GitHub jobs: %w", err)
	}
	return nil
}

// fenceScript is run as a job's account: it has to reach a port of its own on the loopback, $1, and not the agent's, $2,
// on 127.0.0.1 or ::1, nor a server on the VM's private address $3, port $4, nor any of the VM's own ports on the loopback
// that follow (the agent's status page, the ways in), tried together; the agent listens on those nothing serves
// (listenOnUnservedPorts), so a refused try is the fence's. Its status says which was wrong, and it says each try before it
// makes it, and each of the VM's own ports it reached. A port the fence closes drops the connection on macOS, so every try
// has a connect time of its own (-G: -w does not bound a connect, which would wait TCP's 75 s).
//
// Over UDP, a try sends one datagram to a server of the agent's that answers each (echoUDP), and waits a second for the
// answer: an answer is a port reached, none is one refused or dropped. It has to reach the agent's server on a port the
// fence leaves open, $5, so a try that gets no answer says something, and not the agent's port $2, on 127.0.0.1 or ::1, nor
// the private address $3, port $6.
const fenceScript = `/usr/bin/nc -l 127.0.0.1 "$1" > /dev/null 2>&1 < /dev/null & own=$!
trap 'kill $own 2> /dev/null' EXIT
echo "its own server $1"
for try in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
  /usr/bin/nc -z -G 2 -w 2 127.0.0.1 "$1" > /dev/null 2>&1 && reached=1 && break
  sleep 0.1
done
[ -n "$reached" ] || exit 3
echo "the agent's port $2"
/usr/bin/nc -z -G 2 -w 2 127.0.0.1 "$2" > /dev/null 2>&1 && exit 4
echo "the agent's port $2 on ::1"
/usr/bin/nc -z -G 2 -w 2 ::1 "$2" > /dev/null 2>&1 && exit 4
echo "the VM's private address $3 $4"
/usr/bin/nc -z -G 2 -w 2 "$3" "$4" > /dev/null 2>&1 && exit 5
answered() { [ "$(printf symphony | /usr/bin/nc -u -w 1 "$1" "$2" 2> /dev/null)" = symphony ]; }
echo "its own UDP server $5"
answered 127.0.0.1 "$5" || exit 3
echo "the agent's UDP port $2"
answered 127.0.0.1 "$2" && exit 4
echo "the agent's UDP port $2 on ::1"
answered ::1 "$2" && exit 4
echo "the VM's private address $3 over UDP $6"
answered "$3" "$6" && exit 5
shift 6
[ $# -gt 0 ] || exit 0
echo "the VM's own ports $*"
for port; do /usr/bin/nc -z -G 2 -w 2 127.0.0.1 "$port" > /dev/null 2>&1 && echo "reached $port" >&2 && echo "$port" & done | /usr/bin/grep -q . && exit 6
exit 0`

// fenceCheckWithin is how long the check may take: its TCP tries take 2 s each at most, its UDP tries 1 s, the VM's own ports
// 2 s together.
var fenceCheckWithin = 30 * time.Second

// checkFence shows with real connections that user reaches a server of its own on the loopback, and not one of the agent's
// ports nor the VM's private address, which any process could reach without the fence. The agent listens on both for it.
func checkFence(ctx context.Context, g *GitHubJobs, user account) error {
	ctx, cancel := context.WithTimeout(ctx, fenceCheckWithin)
	defer cancel()
	agent, err := listenIn(g.Driver.ProxyPorts)
	if err != nil {
		return err
	}
	defer agent.Close()
	agentIPv6, err := net.Listen("tcp6", net.JoinHostPort("::1", listeningPort(agent)))
	if err != nil {
		return fmt.Errorf("the agent's port on ::1 to check the fence on: %w", err)
	}
	defer agentIPv6.Close()
	address, err := privateAddress()
	if err != nil {
		return err
	}
	private, err := net.Listen("tcp4", net.JoinHostPort(address, "0"))
	if err != nil {
		return err
	}
	defer private.Close()
	own, err := freePort()
	if err != nil {
		return err
	}
	udp := map[string]string{"own": "127.0.0.1:0", "agent": net.JoinHostPort("127.0.0.1", listeningPort(agent)),
		"agent on ::1": net.JoinHostPort("::1", listeningPort(agent)), "private": net.JoinHostPort(address, "0")}
	answering := map[string]net.PacketConn{}
	defer func() {
		for _, conn := range answering {
			conn.Close()
		}
	}()
	for _, name := range []string{"own", "agent", "agent on ::1", "private"} {
		network := map[bool]string{true: "udp6", false: "udp4"}[name == "agent on ::1"]
		if answering[name], err = echoUDP(network, udp[name]); err != nil {
			return fmt.Errorf("the agent's UDP server (%s) to check the fence on: %w", name, err)
		}
	}
	vmPorts := append([]int{statusPort()}, macWaysIn...)
	held, err := listenOnUnservedPorts(vmPorts)
	if err != nil {
		return err
	}
	defer closeAll(held)
	args := []string{strconv.Itoa(own), listeningPort(agent), address, listeningPort(private), udpPort(answering["own"]), udpPort(answering["private"])}
	for _, port := range vmPorts {
		args = append(args, strconv.Itoa(port))
	}
	argv := g.asUser(user, fenceScript, args...)
	command := exec.CommandContext(ctx, argv[0], argv[1:]...)
	command.Dir, command.Env, command.WaitDelay = "/", []string{"PATH=/usr/bin:/bin"}, time.Second
	started := time.Now()
	said, err := command.CombinedOutput()
	var exit *exec.ExitError
	switch {
	case err == nil:
		return nil
	case errors.As(err, &exit) && exit.ExitCode() == 3:
		return errors.New("a job does not reach a server of its own")
	case errors.As(err, &exit) && exit.ExitCode() == 4:
		return errors.New("a job reaches the agent's ports")
	case errors.As(err, &exit) && exit.ExitCode() == 5:
		return errors.New("a job reaches the VM's private network")
	case errors.As(err, &exit) && exit.ExitCode() == 6:
		return fmt.Errorf("a job reaches the agent's status page or a way into the VM on the loopback: %s", strings.TrimSpace(string(said)))
	case ctx.Err() != nil:
		return fmt.Errorf("it could not be checked: ended after %.1f s, %s (%w)", time.Since(started).Seconds(), lastTry(string(said)), err)
	}
	return fmt.Errorf("it could not be checked: %w: %s", err, strings.TrimSpace(string(said)))
}

// lastTry is where a check that was ended was, from the last line it printed.
func lastTry(said string) string {
	lines := strings.Split(strings.TrimSpace(said), "\n")
	if last := strings.TrimSpace(lines[len(lines)-1]); last != "" {
		return "while trying " + last
	}
	return "before it printed anything"
}

// listenIn listens on the loopback on the first port of ports that is free.
func listenIn(ports PortRange) (net.Listener, error) {
	for candidate := ports.First; candidate <= ports.Last; candidate++ {
		if listener, err := net.Listen("tcp4", "127.0.0.1:"+strconv.Itoa(candidate)); err == nil {
			return listener, nil
		}
	}
	return nil, fmt.Errorf("no free port of the agent's, %d to %d, to check the fence on", ports.First, ports.Last)
}

// interfaceAddresses are the VM's addresses; a test puts others.
var interfaceAddresses = net.InterfaceAddrs

// privateAddress is the VM's first IPv4 address on a private network: the network a job must not reach.
func privateAddress() (string, error) {
	addresses, err := interfaceAddresses()
	if err != nil {
		return "", err
	}
	for _, address := range addresses {
		if network, ok := address.(*net.IPNet); ok && network.IP.To4() != nil && network.IP.IsPrivate() {
			return network.IP.String(), nil
		}
	}
	return "", errors.New("the VM has no private address to check the fence on")
}

func listeningPort(listener net.Listener) string {
	return strconv.Itoa(listener.Addr().(*net.TCPAddr).Port)
}

// listenOnUnservedPorts listens on the loopback on each of ports nothing serves there yet, so a job's try of it proves the
// fence and not only that nothing listens. A port served already is its server's: a try reaches it unless the fence holds.
// The listeners are the caller's to close.
func listenOnUnservedPorts(ports []int) ([]net.Listener, error) {
	var held []net.Listener
	for _, port := range ports {
		address := net.JoinHostPort("127.0.0.1", strconv.Itoa(port))
		if served, err := net.DialTimeout("tcp4", address, time.Second); err == nil {
			served.Close()
			continue
		}
		listener, err := net.Listen("tcp4", address)
		if err != nil {
			closeAll(held)
			return nil, fmt.Errorf("port %d of the VM's, which nothing serves, to check the fence on: %w", port, err)
		}
		held = append(held, listener)
	}
	return held, nil
}

func closeAll(listeners []net.Listener) {
	for _, listener := range listeners {
		listener.Close()
	}
}

// echoUDP answers each datagram on address with the same bytes until it is closed: a UDP try that gets its answer reached it.
func echoUDP(network, address string) (net.PacketConn, error) {
	conn, err := net.ListenPacket(network, address)
	if err != nil {
		return nil, err
	}
	go func() {
		buffer := make([]byte, 512)
		for {
			read, from, err := conn.ReadFrom(buffer)
			if err != nil {
				return
			}
			_, _ = conn.WriteTo(buffer[:read], from)
		}
	}()
	return conn, nil
}

func udpPort(conn net.PacketConn) string { return strconv.Itoa(conn.LocalAddr().(*net.UDPAddr).Port) }
