// Package egress is the only way out of a sandbox: an HTTP CONNECT proxy, in the host agent's
// process, that tunnels a sandbox's connection only to a host on that sandbox's allowlist. One
// proxy serves every sandbox. On Linux it listens on each sandbox network's gateway address (Listen)
// and tells sandboxes apart by the address a connection comes from (Allow). On macOS every sandbox
// connects from 127.0.0.1, so each has a listener of its own on the loopback (ListenAllowing), which
// only that sandbox may reach (its Seatbelt profile), and the listener says what it allows.
//
// The proxy resolves names itself, so a sandbox needs no DNS, and it only tunnels: a request that
// is not CONNECT is refused, so nothing in clear text leaves a sandbox. The one other request it
// takes is addressed to the proxy itself, for a file of the host's package cache (Packages).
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

// Base is what every sandbox reaches: the model's API and its telemetry, and GitHub: its git and
// API (gh, mise's github: and aqua: version lists), and its downloads (release assets, which moved
// from objects. to release-assets.githubusercontent.com, raw files and source archives), where mise
// and a project's tools (esbuild, tailwind) download from.
var Base = []string{
	"api.anthropic.com", "statsig.anthropic.com",
	"github.com", "api.github.com", "objects.githubusercontent.com", "release-assets.githubusercontent.com",
	"raw.githubusercontent.com", "codeload.github.com",
}

// AnyHost is the allowlist entry of a sandbox whose repository's internet access is open: beside
// the hosts its allowlist names, it reaches any public host on any port, still only through the
// proxy's CONNECT tunnels. A host it reaches only through AnyHost is resolved by the proxy and
// refused when it resolves to an address that is not public (loopback, private, link-local, the
// tailnet's): the host itself, its other sandboxes and its network stay out of reach.
const AnyHost = "*"

// publicPrefix marks an allowlist entry let through only to a public address (OnlyPublic).
const publicPrefix = "public:"

// OnlyPublic is the allowlist entry of a host a repository names: reached on the port it names, and
// refused when it resolves to an address that is not public, as AnyHost's are. A name a repository
// chooses must not lead a run to the host's own containers and networks.
func OnlyPublic(entry string) string { return publicPrefix + entry }

// registries are the hosts a runtime's packages are installed from, by the runtime's name in the
// repository manifest's toolchain. Elixir's are Hex's three: builds.hex.pm is where mix local.hex
// and mix local.rebar download Hex and rebar3, and where Hex reads its own version list at
// mix deps.get. Go's second is the checksum database go asks about a module its go.sum lacks.
var registries = map[string][]string{
	"node":   {"registry.npmjs.org"},
	"bun":    {"registry.npmjs.org"},
	"pnpm":   {"registry.npmjs.org"},
	"elixir": {"hex.pm", "repo.hex.pm", "builds.hex.pm"},
	"erlang": {"hex.pm", "repo.hex.pm", "builds.hex.pm"},
	"go":     {"proxy.golang.org", "sum.golang.org"},
}

// VMDownloads are what a ticket's VM reaches beside its run's allowlist, as its own program installs there what a host's
// agent installs outside a sandbox: mise's version lists, the sites the core runtimes come from beside Base's and the
// registry of the UI adapters. Each serves files anyone may read.
var VMDownloads = []string{
	"mise-versions.jdx.dev", "nodejs.org", "builds.hex.pm", "go.dev", "dl.google.com",
	"ghcr.io", "pkg-containers.githubusercontent.com",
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

// Packages answers the requests for the packages the host keeps (packagecache.Cache).
type Packages interface {
	http.Handler
	// RegistryHost is the host of the registry a request's path names, false when it names none: a sandbox gets the
	// packages of the registries it may reach.
	RegistryHost(path string) (string, bool)
}

// Proxy tunnels each source's CONNECTs to its allowlist.
type Proxy struct {
	// Dial opens the tunnel's far end.
	Dial func(ctx context.Context, network, address string) (net.Conn, error)
	// LookupIP resolves a host the proxy reaches only as a public one.
	LookupIP func(ctx context.Context, network, host string) ([]net.IP, error)
	Log      *log.Logger
	// Packages is the host's package cache, set before the proxy listens; nil refuses its requests too.
	Packages Packages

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
		LookupIP:           net.DefaultResolver.LookupIP,
		Log:                logger,
		allowlists:         map[string][]string{},
		listeners:          map[string]net.Listener{},
		listenerAllowlists: map[string][]string{},
	}
}

// Allow sets what source (an IP address) may reach: hosts, each "host" (port 443), "host:port",
// "*.domain" (any host under domain, port 443), one of these only as a public host (OnlyPublic), or
// AnyHost (any public host, any port).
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

// Allows says whether source may CONNECT to target ("host:port"); a target it may reach only as a
// public host is still refused at the CONNECT when it does not resolve to a public address.
func (p *Proxy) Allows(source, target string) bool {
	return p.sourceReach(source, target) != refused
}

// ListenerAllows says whether a connection to the listener of its own on address may CONNECT to
// target ("host:port"), as Allows says it.
func (p *Proxy) ListenerAllows(address, target string) bool {
	return p.listenerReach(address, target) != refused
}

// reach is how an allowlist lets a target through: not at all, by an entry that names it, or only
// as a public host (AnyHost, OnlyPublic).
type reach int

const (
	refused reach = iota
	named
	publicOnly
)

func (p *Proxy) sourceReach(source, target string) reach {
	p.mu.Lock()
	defer p.mu.Unlock()
	return reachOf(p.allowlists[source], target)
}

func (p *Proxy) listenerReach(address, target string) reach {
	p.mu.Lock()
	defer p.mu.Unlock()
	return reachOf(p.listenerAllowlists[address], target)
}

func reachOf(allowlist []string, target string) reach {
	host, port, err := net.SplitHostPort(target)
	if err != nil || host == "" || port == "" {
		return refused
	}
	host = strings.ToLower(host)
	found := refused
	for _, entry := range allowlist {
		if public, ok := strings.CutPrefix(entry, publicPrefix); entry == AnyHost || ok && matches(public, host, port) {
			found = publicOnly
		} else if !ok && matches(entry, host, port) {
			return named
		}
	}
	return found
}

// nonPublicNetworks are the IPv4 ranges outside the internet that net.IP's predicates do not
// name: "this network" and the shared address space Tailscale gives a tailnet's machines.
var nonPublicNetworks = []*net.IPNet{mustNetwork("0.0.0.0/8"), mustNetwork("100.64.0.0/10")}

func mustNetwork(cidr string) *net.IPNet {
	_, network, err := net.ParseCIDR(cidr)
	if err != nil {
		panic(err)
	}
	return network
}

// isPublic says whether ip is an internet address: not loopback, private, link-local, multicast,
// unspecified, nor in nonPublicNetworks.
func isPublic(ip net.IP) bool {
	if ip.IsLoopback() || ip.IsPrivate() || ip.IsLinkLocalUnicast() || ip.IsLinkLocalMulticast() ||
		ip.IsInterfaceLocalMulticast() || ip.IsMulticast() || ip.IsUnspecified() {
		return false
	}
	for _, network := range nonPublicNetworks {
		if network.Contains(ip) {
			return false
		}
	}
	return true
}

// publicAddress is target's address to dial for a CONNECT allowed only to a public host: its host
// resolved, refused unless every address it resolves to is public, so a name cannot lead the
// tunnel to the host or its networks.
func (p *Proxy) publicAddress(ctx context.Context, target string) (string, error) {
	host, port, err := net.SplitHostPort(target)
	if err != nil {
		return "", err
	}
	ips := []net.IP{net.ParseIP(host)}
	if ips[0] == nil {
		if ips, err = p.LookupIP(ctx, "ip", host); err != nil {
			return "", err
		}
	}
	if len(ips) == 0 {
		return "", fmt.Errorf("%s resolves to no address", host)
	}
	for _, ip := range ips {
		if !isPublic(ip) {
			return "", fmt.Errorf("%s is %s, not a public address", host, ip)
		}
	}
	return net.JoinHostPort(ips[0].String(), port), nil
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

const (
	requestTimeout = 10 * time.Second
	// idleTimeout is how long a connection to the package cache may wait for its next request.
	idleTimeout = time.Minute
)

// reachFrom is what a connection from source, on the listener of its own on ownAddress when that is not empty, may reach of
// target, and what the log calls it.
func (p *Proxy) reachFrom(source, ownAddress, target string) (reach, string) {
	if ownAddress != "" {
		return p.listenerReach(ownAddress, target), "listener " + ownAddress
	}
	return p.sourceReach(source, target), source
}

func (p *Proxy) handle(connection net.Conn, ownAddress string) {
	defer connection.Close()
	source, _, _ := net.SplitHostPort(connection.RemoteAddr().String())
	_ = connection.SetReadDeadline(time.Now().Add(requestTimeout))
	reader := bufio.NewReader(connection)
	if method, err := reader.Peek(len("CONNECT ")); err != nil {
		return
	} else if string(method) != "CONNECT " {
		p.servePackages(connection, reader, source, ownAddress)
		return
	}
	request, err := http.ReadRequest(reader)
	if err != nil {
		return
	}
	target := request.Host
	access, who := p.reachFrom(source, ownAddress, target)
	if access == refused {
		p.Log.Printf("egress: refused %s → %s", who, target)
		respond(connection, http.StatusForbidden)
		return
	}
	ctx, cancel := context.WithTimeout(context.Background(), dialTimeout)
	address := strings.ToLower(target)
	if access == publicOnly {
		if address, err = p.publicAddress(ctx, address); err != nil {
			cancel()
			p.Log.Printf("egress: refused %s → %s: %v", who, target, err)
			respond(connection, http.StatusForbidden)
			return
		}
	}
	upstream, err := p.Dial(ctx, "tcp", address)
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

// servePackages answers the requests of a connection that asks for no tunnel: those addressed to the proxy itself for a
// package of a registry the sandbox may reach, from Packages; it refuses any other.
func (p *Proxy) servePackages(connection net.Conn, reader io.Reader, source, ownAddress string) {
	_ = connection.SetReadDeadline(time.Time{})
	server := &http.Server{ReadHeaderTimeout: requestTimeout, IdleTimeout: idleTimeout, ErrorLog: p.Log}
	server.Handler = http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		registryHost, isPackage := "", false
		if p.Packages != nil && r.Host == connection.LocalAddr().String() {
			registryHost, isPackage = p.Packages.RegistryHost(r.URL.Path)
		}
		if !isPackage {
			refuse(w, http.StatusMethodNotAllowed)
			return
		}
		if access, who := p.reachFrom(source, ownAddress, net.JoinHostPort(registryHost, "443")); access == refused {
			p.Log.Printf("egress: refused %s → the packages of %s", who, registryHost)
			refuse(w, http.StatusForbidden)
			return
		}
		p.Packages.ServeHTTP(w, r)
	})
	// Done once the server closed the connection.
	_ = server.Serve(&oneConnection{Conn: connection, reader: reader, closed: make(chan struct{})})
}

func refuse(w http.ResponseWriter, status int) {
	w.Header().Set("Connection", "close")
	w.WriteHeader(status)
}

// oneConnection is a connection whose first bytes are read already (reader holds them), and the listener that gives it to
// an http.Server, once.
type oneConnection struct {
	net.Conn
	reader io.Reader
	taken  bool
	once   sync.Once
	closed chan struct{}
}

func (c *oneConnection) Accept() (net.Conn, error) {
	if c.taken {
		<-c.closed
		return nil, net.ErrClosed
	}
	c.taken = true
	return c, nil
}

func (c *oneConnection) Addr() net.Addr { return c.LocalAddr() }

func (c *oneConnection) Read(buffer []byte) (int, error) { return c.reader.Read(buffer) }

func (c *oneConnection) Close() error {
	defer c.once.Do(func() { close(c.closed) })
	return c.Conn.Close()
}

func respond(connection net.Conn, status int) {
	_, _ = fmt.Fprintf(connection, "HTTP/1.1 %d %s\r\nContent-Length: 0\r\n\r\n", status, http.StatusText(status))
}

func closeWrite(connection net.Conn) {
	if half, ok := connection.(interface{ CloseWrite() error }); ok {
		_ = half.CloseWrite()
	}
}
