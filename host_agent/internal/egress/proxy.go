// Package egress is the only way out of a sandbox: an HTTP CONNECT proxy, in the host agent's
// process, that tunnels a sandbox's connection only to a host on that sandbox's allowlist. One
// proxy serves every sandbox. On Linux it listens on each sandbox network's gateway address (Listen)
// and tells sandboxes apart by the address a connection comes from (Allow). On macOS every sandbox
// connects from 127.0.0.1, so each has a listener of its own on the loopback (ListenAllowing), which
// only that sandbox may reach (its Seatbelt profile), and the listener says what it allows.
//
// The proxy resolves names itself, so a sandbox needs no DNS, and it only tunnels: a request that
// is not CONNECT is refused, so nothing in clear text leaves a sandbox.
package egress

import (
	"bufio"
	"context"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"net/url"
	"strings"
	"sync"
	"time"
)

// Base is what every sandbox reaches: the model's API and its telemetry, and GitHub's downloads,
// where mise installs runtimes from.
var Base = []string{"api.anthropic.com", "statsig.anthropic.com", "github.com", "objects.githubusercontent.com"}

// registries are the hosts a runtime's packages are installed from, by the runtime's name in the
// repository manifest's toolchain.
var registries = map[string][]string{
	"node":   {"registry.npmjs.org"},
	"bun":    {"registry.npmjs.org"},
	"pnpm":   {"registry.npmjs.org"},
	"elixir": {"hex.pm", "repo.hex.pm"},
	"erlang": {"hex.pm", "repo.hex.pm"},
	"go":     {"proxy.golang.org"},
}

// Allowlist is a run's allowlist: Base, the Symphony host the run reports to (apiURL's host and
// port), the registries of runtimes, in order, and extra hosts, each once.
func Allowlist(apiURL string, runtimes []string, extra []string) []string {
	hosts := append([]string(nil), Base...)
	if symphony := hostAndPort(apiURL); symphony != "" {
		hosts = append(hosts, symphony)
	}
	for _, runtime := range runtimes {
		hosts = append(hosts, registries[runtime]...)
	}
	hosts = append(hosts, extra...)
	seen := map[string]bool{}
	unique := hosts[:0]
	for _, host := range hosts {
		host = strings.ToLower(strings.TrimSpace(host))
		if host == "" || seen[host] {
			continue
		}
		seen[host] = true
		unique = append(unique, host)
	}
	return unique
}

// hostAndPort is address's "host:port", the port its scheme's when it names none.
func hostAndPort(address string) string {
	parsed, err := url.Parse(address)
	if err != nil || parsed.Hostname() == "" {
		return ""
	}
	port := parsed.Port()
	if port == "" {
		port = "443"
		if parsed.Scheme == "http" {
			port = "80"
		}
	}
	return net.JoinHostPort(parsed.Hostname(), port)
}

// Proxy tunnels each source's CONNECTs to its allowlist.
type Proxy struct {
	// Dial opens the tunnel's far end.
	Dial func(ctx context.Context, network, address string) (net.Conn, error)
	Log  *log.Logger

	mu         sync.Mutex
	allowlists map[string][]string
	listeners  map[string]net.Listener
	// listenerAllowlists are the allowlists of the listeners of their own, by the address each
	// listens on.
	listenerAllowlists map[string][]string
}

const dialTimeout = 30 * time.Second

// New is a proxy that allows nothing yet.
func New(logger *log.Logger) *Proxy {
	dialer := &net.Dialer{Timeout: dialTimeout}
	return &Proxy{
		Dial:               dialer.DialContext,
		Log:                logger,
		allowlists:         map[string][]string{},
		listeners:          map[string]net.Listener{},
		listenerAllowlists: map[string][]string{},
	}
}

// Allow sets what source (an IP address) may reach: hosts, each "host" (port 443), "host:port",
// or "*.domain" (any host under domain, port 443).
func (p *Proxy) Allow(source string, hosts []string) {
	p.mu.Lock()
	defer p.mu.Unlock()
	p.allowlists[source] = append([]string(nil), hosts...)
}

// Forget takes source's allowlist away: it reaches nothing.
func (p *Proxy) Forget(source string) {
	p.mu.Lock()
	defer p.mu.Unlock()
	delete(p.allowlists, source)
}

// Allows says whether source may CONNECT to target ("host:port").
func (p *Proxy) Allows(source, target string) bool {
	host, port, err := net.SplitHostPort(target)
	if err != nil || host == "" || port == "" {
		return false
	}
	p.mu.Lock()
	defer p.mu.Unlock()
	return allows(p.allowlists[source], host, port)
}

// ListenerAllows says whether a connection to the listener of its own on address may CONNECT to
// target ("host:port").
func (p *Proxy) ListenerAllows(address, target string) bool {
	host, port, err := net.SplitHostPort(target)
	if err != nil || host == "" || port == "" {
		return false
	}
	p.mu.Lock()
	defer p.mu.Unlock()
	return allows(p.listenerAllowlists[address], host, port)
}

func allows(allowlist []string, host, port string) bool {
	host = strings.ToLower(host)
	for _, entry := range allowlist {
		if matches(entry, host, port) {
			return true
		}
	}
	return false
}

func matches(entry, host, port string) bool {
	allowedHost, allowedPort := entry, "443"
	if h, p, err := net.SplitHostPort(entry); err == nil {
		allowedHost, allowedPort = h, p
	}
	if port != allowedPort {
		return false
	}
	if domain, ok := strings.CutPrefix(allowedHost, "*."); ok {
		return strings.HasSuffix(host, "."+domain)
	}
	return host == allowedHost
}

// Listen serves the proxy on address, once (a second Listen on the same address is done), and
// answers the address it listens on.
func (p *Proxy) Listen(address string) (string, error) {
	p.mu.Lock()
	defer p.mu.Unlock()
	if listener, ok := p.listeners[address]; ok {
		return listener.Addr().String(), nil
	}
	listener, err := net.Listen("tcp", address)
	if err != nil {
		return "", err
	}
	p.listeners[address] = listener
	go func() { _ = p.Serve(listener) }()
	return listener.Addr().String(), nil
}

// ListenAllowing serves the proxy on address with an allowlist of its own: a connection to that
// listener, whatever its source, may reach hosts and nothing else. It answers the address it listens
// on (address with port 0 takes a free port); listening again on that address keeps the listener
// and sets its allowlist anew.
func (p *Proxy) ListenAllowing(address string, hosts []string) (string, error) {
	p.mu.Lock()
	defer p.mu.Unlock()
	if _, ok := p.listenerAllowlists[address]; ok {
		p.listenerAllowlists[address] = append([]string(nil), hosts...)
		return address, nil
	}
	listener, err := net.Listen("tcp", address)
	if err != nil {
		return "", err
	}
	actual := listener.Addr().String()
	p.listeners[actual] = listener
	p.listenerAllowlists[actual] = append([]string(nil), hosts...)
	go func() { _ = p.serve(listener, actual) }()
	return actual, nil
}

// CloseListener stops the listener of its own on address and takes its allowlist away.
func (p *Proxy) CloseListener(address string) {
	p.mu.Lock()
	defer p.mu.Unlock()
	if _, ok := p.listenerAllowlists[address]; !ok {
		return
	}
	delete(p.listenerAllowlists, address)
	if listener, ok := p.listeners[address]; ok {
		listener.Close()
		delete(p.listeners, address)
	}
}

// Close stops every listener Listen and ListenAllowing opened.
func (p *Proxy) Close() {
	p.mu.Lock()
	defer p.mu.Unlock()
	for address, listener := range p.listeners {
		listener.Close()
		delete(p.listeners, address)
		delete(p.listenerAllowlists, address)
	}
}

// Serve handles the connections listener accepts until it closes, each judged by its source.
func (p *Proxy) Serve(listener net.Listener) error { return p.serve(listener, "") }

// serve handles listener's connections, judged by the allowlist of the listener of its own on
// ownAddress, or by their source when it is empty.
func (p *Proxy) serve(listener net.Listener, ownAddress string) error {
	for {
		connection, err := listener.Accept()
		if err != nil {
			return err
		}
		go p.handle(connection, ownAddress)
	}
}

const requestTimeout = 10 * time.Second

func (p *Proxy) handle(connection net.Conn, ownAddress string) {
	defer connection.Close()
	source, _, _ := net.SplitHostPort(connection.RemoteAddr().String())
	_ = connection.SetReadDeadline(time.Now().Add(requestTimeout))
	reader := bufio.NewReader(connection)
	request, err := http.ReadRequest(reader)
	if err != nil {
		return
	}
	if request.Method != http.MethodConnect {
		respond(connection, http.StatusMethodNotAllowed)
		return
	}
	target := request.Host
	allowed, who := p.Allows(source, target), source
	if ownAddress != "" {
		allowed, who = p.ListenerAllows(ownAddress, target), "listener "+ownAddress
	}
	if !allowed {
		p.Log.Printf("egress: refused %s → %s", who, target)
		respond(connection, http.StatusForbidden)
		return
	}
	ctx, cancel := context.WithTimeout(context.Background(), dialTimeout)
	upstream, err := p.Dial(ctx, "tcp", strings.ToLower(target))
	cancel()
	if err != nil {
		p.Log.Printf("egress: %s → %s: %v", source, target, err)
		respond(connection, http.StatusBadGateway)
		return
	}
	defer upstream.Close()
	_ = connection.SetReadDeadline(time.Time{})
	respond(connection, http.StatusOK)
	// What the client sent past the request is already in reader's buffer.
	done := make(chan struct{}, 2)
	go func() {
		_, _ = io.Copy(upstream, reader)
		closeWrite(upstream)
		done <- struct{}{}
	}()
	go func() {
		_, _ = io.Copy(connection, upstream)
		closeWrite(connection)
		done <- struct{}{}
	}()
	<-done
	<-done
}

func respond(connection net.Conn, status int) {
	_, _ = fmt.Fprintf(connection, "HTTP/1.1 %d %s\r\nContent-Length: 0\r\n\r\n", status, http.StatusText(status))
}

func closeWrite(connection net.Conn) {
	if half, ok := connection.(interface{ CloseWrite() error }); ok {
		_ = half.CloseWrite()
	}
}
