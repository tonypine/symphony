package egress

import (
	"bufio"
	"context"
	"io"
	"log"
	"net"
	"net/http"
	"reflect"
	"sort"
	"strings"
	"sync"
	"testing"
)

// upstream is a fake internet: every dial reaches one echo server, and the dialed addresses are kept.
type upstream struct {
	mu     sync.Mutex
	dialed []string
	echo   net.Listener
}

func newUpstream(t *testing.T) *upstream {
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
			go func() {
				defer connection.Close()
				_, _ = io.Copy(connection, connection)
			}()
		}
	}()
	return &upstream{echo: listener}
}

func (u *upstream) dial(ctx context.Context, network, address string) (net.Conn, error) {
	u.mu.Lock()
	u.dialed = append(u.dialed, address)
	u.mu.Unlock()
	var dialer net.Dialer
	return dialer.DialContext(ctx, network, u.echo.Addr().String())
}

func (u *upstream) addresses() []string {
	u.mu.Lock()
	defer u.mu.Unlock()
	return append([]string(nil), u.dialed...)
}

func serve(t *testing.T, proxy *Proxy) string {
	t.Helper()
	listener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	go func() { _ = proxy.Serve(listener) }()
	t.Cleanup(func() { listener.Close() })
	return listener.Addr().String()
}

// connect sends CONNECT target through the proxy and answers the status and, when it is open,
// the connection.
func connect(t *testing.T, address, target string) (int, net.Conn) {
	t.Helper()
	connection, err := net.Dial("tcp", address)
	if err != nil {
		t.Fatal(err)
	}
	_, _ = io.WriteString(connection, "CONNECT "+target+" HTTP/1.1\r\nHost: "+target+"\r\n\r\n")
	reader := bufio.NewReader(connection)
	response, err := http.ReadResponse(reader, &http.Request{Method: http.MethodConnect})
	if err != nil {
		t.Fatal(err)
	}
	if response.StatusCode != http.StatusOK {
		connection.Close()
		return response.StatusCode, nil
	}
	return response.StatusCode, connection
}

func newProxy(t *testing.T, u *upstream) (*Proxy, *strings.Builder) {
	t.Helper()
	var logs strings.Builder
	proxy := New(log.New(&logs, "", 0))
	proxy.Dial = u.dial
	return proxy, &logs
}

func TestTheProxyAllowsOnlyTheSourcesAllowlist(t *testing.T) {
	u := newUpstream(t)
	proxy, logs := newProxy(t, u)
	proxy.Allow("127.0.0.1", []string{"api.anthropic.com", "symphony.tail.ts.net:8443"})
	address := serve(t, proxy)

	if status, _ := connect(t, address, "example.com:443"); status != http.StatusForbidden {
		t.Fatalf("example.com: %d", status)
	}
	// A host on the list, on another port than the one it is allowed on.
	if status, _ := connect(t, address, "api.anthropic.com:22"); status != http.StatusForbidden {
		t.Fatalf("api.anthropic.com:22: %d", status)
	}
	if status, _ := connect(t, address, "symphony.tail.ts.net:443"); status != http.StatusForbidden {
		t.Fatalf("symphony on 443: %d", status)
	}

	status, tunnel := connect(t, address, "API.Anthropic.com:443")
	if status != http.StatusOK {
		t.Fatalf("api.anthropic.com: %d", status)
	}
	_, _ = io.WriteString(tunnel, "hello\n")
	line, err := bufio.NewReader(tunnel).ReadString('\n')
	tunnel.Close()
	if err != nil || line != "hello\n" {
		t.Fatalf("tunnel: %q %v", line, err)
	}
	if status, tunnel := connect(t, address, "symphony.tail.ts.net:8443"); status != http.StatusOK {
		t.Fatalf("symphony: %d", status)
	} else {
		tunnel.Close()
	}

	if got := u.addresses(); !reflect.DeepEqual(got, []string{"api.anthropic.com:443", "symphony.tail.ts.net:8443"}) {
		t.Fatalf("dialed %v", got)
	}
	if !strings.Contains(logs.String(), "egress: refused 127.0.0.1 → example.com:443") {
		t.Fatalf("logs %q", logs.String())
	}
}

func TestASourceWithNoAllowlistReachesNothingAndForgetEndsOne(t *testing.T) {
	u := newUpstream(t)
	proxy, _ := newProxy(t, u)
	address := serve(t, proxy)

	if status, _ := connect(t, address, "api.anthropic.com:443"); status != http.StatusForbidden {
		t.Fatalf("unknown source: %d", status)
	}
	proxy.Allow("127.0.0.1", []string{"api.anthropic.com"})
	proxy.Forget("127.0.0.1")
	if status, _ := connect(t, address, "api.anthropic.com:443"); status != http.StatusForbidden {
		t.Fatalf("forgotten source: %d", status)
	}
	if len(u.addresses()) != 0 {
		t.Fatalf("dialed %v", u.addresses())
	}
}

func TestTheProxyRefusesAnythingButConnect(t *testing.T) {
	u := newUpstream(t)
	proxy, _ := newProxy(t, u)
	proxy.Allow("127.0.0.1", []string{"api.anthropic.com"})
	address := serve(t, proxy)

	response, err := http.Get("http://" + address + "/")
	if err != nil {
		t.Fatal(err)
	}
	response.Body.Close()
	if response.StatusCode != http.StatusMethodNotAllowed {
		t.Fatalf("GET: %d", response.StatusCode)
	}
}

// fakePackages stand in for the host's package cache: /packages/npm/ is the registry registry.npmjs.org.
type fakePackages struct{ closed *bool }

func (f fakePackages) Close() { *f.closed = true }

func (fakePackages) RegistryHost(path string) (string, bool) {
	return "registry.npmjs.org", strings.HasPrefix(path, "/packages/npm/")
}

func (fakePackages) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	_, _ = io.WriteString(w, "the package at "+r.URL.Path)
}

// ask sends request to the proxy as it is and answers what came back.
func ask(t *testing.T, connection net.Conn, request string) (int, string) {
	t.Helper()
	_, _ = io.WriteString(connection, request)
	response, err := http.ReadResponse(bufio.NewReader(connection), nil)
	if err != nil {
		t.Fatal(err)
	}
	defer response.Body.Close()
	body, _ := io.ReadAll(response.Body)
	return response.StatusCode, string(body)
}

func TestTheProxyAnswersForThePackagesOfARegistryTheSourceMayReachAndNothingElse(t *testing.T) {
	proxy, logs := newProxy(t, newUpstream(t))
	proxy.Packages = fakePackages{}
	address := serve(t, proxy)
	dial := func() net.Conn {
		connection, err := net.Dial("tcp", address)
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { connection.Close() })
		return connection
	}
	get := func(target, host string) string { return "GET " + target + " HTTP/1.1\r\nHost: " + host + "\r\n\r\n" }

	proxy.Allow("127.0.0.1", []string{"repo.hex.pm:443"})
	if status, _ := ask(t, dial(), get("/packages/npm/alpha", address)); status != http.StatusForbidden {
		t.Fatalf("a registry off the allowlist: %d", status)
	}
	if !strings.Contains(logs.String(), "egress: refused 127.0.0.1 → the packages of registry.npmjs.org") {
		t.Fatalf("logs %q", logs)
	}

	proxy.Allow("127.0.0.1", []string{"registry.npmjs.org:443"})
	// One connection takes several requests, in the form a client with a proxy sends and in the plain one.
	connection := dial()
	for _, target := range []string{"http://" + address + "/packages/npm/alpha", "/packages/npm/alpha"} {
		if status, body := ask(t, connection, get(target, address)); status != http.StatusOK || body != "the package at /packages/npm/alpha" {
			t.Fatalf("%s: %d %q", target, status, body)
		}
	}
	// A later request on it is judged as the first was.
	if status, _ := ask(t, connection, get("http://registry.npmjs.org/packages/npm/alpha", "registry.npmjs.org")); status != http.StatusMethodNotAllowed {
		t.Fatalf("a request for another host: %d", status)
	}
	for name, request := range map[string]string{
		"another host in clear text": get("http://registry.npmjs.org/packages/npm/alpha", address),
		"another path":               get("/alpha", address),
		"an unknown registry":        get("/packages/pypi/alpha", address),
	} {
		if status, _ := ask(t, dial(), request); status != http.StatusMethodNotAllowed {
			t.Errorf("%s: %d", name, status)
		}
	}
	proxy.Forget("127.0.0.1")
	if status, _ := ask(t, dial(), get("/packages/npm/alpha", address)); status != http.StatusForbidden {
		t.Fatalf("a source with no allowlist: %d", status)
	}
}

func TestAClosedProxyClosesItsPackages(t *testing.T) {
	proxy, closed := New(log.New(io.Discard, "", 0)), false
	proxy.Packages = fakePackages{closed: &closed}
	proxy.Close()
	if !closed {
		t.Fatal("the packages stay open")
	}
}

func TestAWildcardAllowsTheDomainsUnderIt(t *testing.T) {
	proxy := New(log.New(io.Discard, "", 0))
	proxy.Allow("10.0.0.2", []string{"*.githubusercontent.com"})
	cases := map[string]bool{
		"objects.githubusercontent.com:443": true,
		"githubusercontent.com:443":         false,
		"evilgithubusercontent.com:443":     false,
		"objects.githubusercontent.com:80":  false,
	}
	for target, want := range cases {
		if got := proxy.Allows("10.0.0.2", target); got != want {
			t.Errorf("%s: %v", target, got)
		}
	}
}

func TestListenIsOncePerAddress(t *testing.T) {
	proxy := New(log.New(io.Discard, "", 0))
	defer proxy.Close()
	first, err := proxy.Listen("127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	second, err := proxy.Listen("127.0.0.1:0")
	if err != nil || second != first {
		t.Fatalf("second listen %s %v", second, err)
	}
	if len(proxy.listeners) != 1 {
		t.Fatalf("listeners %d", len(proxy.listeners))
	}
}

func TestTheBaseAllowlistAndTheRuntimesRegistries(t *testing.T) {
	hosts := Allowlist("https://symphony.tail.ts.net/api/v1/runs/run-1", []string{"node", "elixir"}, []string{"cdn.example.com"})
	want := []string{
		"api.anthropic.com", "statsig.anthropic.com", "github.com", "api.github.com", "objects.githubusercontent.com",
		"release-assets.githubusercontent.com", "raw.githubusercontent.com", "codeload.github.com",
		"symphony.tail.ts.net:443",
		"registry.npmjs.org", "hex.pm", "repo.hex.pm", "builds.hex.pm",
		"cdn.example.com",
	}
	if !reflect.DeepEqual(hosts, want) {
		t.Fatalf("allowlist %v", hosts)
	}
	if hosts := Allowlist("http://symphony:4000/api", []string{"go"}, nil); !reflect.DeepEqual(hosts[len(Base):], []string{"symphony:4000", "proxy.golang.org", "sum.golang.org"}) {
		t.Fatalf("allowlist %v", hosts)
	}
}

// mix local.hex and mix local.rebar download from builds.hex.pm, mix deps.get from repo.hex.pm: an
// Elixir toolchain's sandbox reaches all of Hex's hosts, whichever of its two runtimes names them.
func TestAnElixirToolchainReachesEveryHostHexInstallsFrom(t *testing.T) {
	proxy := New(log.New(io.Discard, "", 0))
	for _, runtimes := range [][]string{{"erlang", "elixir"}, {"elixir"}, {"erlang"}} {
		proxy.Allow("10.0.0.2", Allowlist("https://symphony.tail.ts.net", runtimes, nil))
		for _, host := range []string{"hex.pm", "repo.hex.pm", "builds.hex.pm"} {
			if !proxy.Allows("10.0.0.2", host+":443") {
				t.Fatalf("runtimes %v: %s is refused", runtimes, host)
			}
		}
		if proxy.Allows("10.0.0.2", "registry.npmjs.org:443") {
			t.Fatalf("runtimes %v reach npm's registry", runtimes)
		}
	}
}

// On macOS every sandbox connects from 127.0.0.1: each has a listener of its own, and the
// listener, not the source, says what a connection may reach.
func TestAListenerOfItsOwnAllowsItsAllowlistWhateverTheSource(t *testing.T) {
	u := newUpstream(t)
	proxy, logs := newProxy(t, u)
	defer proxy.Close()
	// A source-keyed allowlist for 127.0.0.1 must not leak into the listeners of their own.
	proxy.Allow("127.0.0.1", []string{"example.com"})
	first, err := proxy.ListenAllowing("127.0.0.1:0", []string{"api.anthropic.com"})
	if err != nil {
		t.Fatal(err)
	}
	second, err := proxy.ListenAllowing("127.0.0.1:0", []string{"github.com"})
	if err != nil || second == first {
		t.Fatalf("second %s %v", second, err)
	}
	if status, tunnel := connect(t, first, "api.anthropic.com:443"); status != http.StatusOK {
		t.Fatalf("first → anthropic: %d", status)
	} else {
		tunnel.Close()
	}
	for _, refused := range []struct{ address, target string }{
		{first, "github.com:443"}, {first, "example.com:443"}, {second, "api.anthropic.com:443"},
	} {
		if status, _ := connect(t, refused.address, refused.target); status != http.StatusForbidden {
			t.Fatalf("%s → %s: %d", refused.address, refused.target, status)
		}
	}
	if !strings.Contains(logs.String(), "egress: refused listener "+first+" → github.com:443") {
		t.Fatalf("logs %q", logs.String())
	}

	// Listening again on the address it answered keeps the listener and sets its allowlist anew.
	again, err := proxy.ListenAllowing(first, []string{"github.com"})
	if err != nil || again != first {
		t.Fatalf("again %s %v", again, err)
	}
	if status, tunnel := connect(t, first, "github.com:443"); status != http.StatusOK {
		t.Fatalf("first → github after the new allowlist: %d", status)
	} else {
		tunnel.Close()
	}

	// Closing the listener frees its port and its allowlist.
	proxy.CloseListener(first)
	if connection, err := net.Dial("tcp", first); err == nil {
		connection.Close()
		t.Fatal("the closed listener still accepts")
	}
	if proxy.ListenerAllows(first, "github.com:443") {
		t.Fatal("the closed listener's allowlist is kept")
	}
	proxy.CloseListener(first) // closing twice is done
}

func TestAnyHostReachesAnyPublicHostAndNeverTheHostsNetworks(t *testing.T) {
	u := newUpstream(t)
	proxy, logs := newProxy(t, u)
	proxy.LookupIP = func(_ context.Context, _, host string) ([]net.IP, error) {
		switch host {
		case "example.com":
			return []net.IP{net.ParseIP("93.184.216.34")}, nil
		case "rebind.example":
			return []net.IP{net.ParseIP("93.184.216.34"), net.ParseIP("127.0.0.1")}, nil
		case "intranet.example":
			return []net.IP{net.ParseIP("10.0.0.5")}, nil
		case "peer.tail.ts.net":
			return []net.IP{net.ParseIP("100.101.102.103")}, nil
		}
		return nil, &net.DNSError{Err: "no such host", Name: host, IsNotFound: true}
	}
	proxy.Allow("127.0.0.1", []string{"symphony.tail.ts.net:8443", AnyHost})
	address := serve(t, proxy)

	for _, target := range []string{"example.com:443", "example.com:22", "93.184.216.35:8080"} {
		status, tunnel := connect(t, address, target)
		if status != http.StatusOK {
			t.Fatalf("%s: %d", target, status)
		}
		tunnel.Close()
	}
	// A host the allowlist names is dialed by its name, whatever it resolves to: Symphony on the
	// tailnet stays reachable.
	if status, tunnel := connect(t, address, "symphony.tail.ts.net:8443"); status != http.StatusOK {
		t.Fatalf("symphony: %d", status)
	} else {
		tunnel.Close()
	}
	for _, target := range []string{
		"127.0.0.1:4000", "localhost:4000", "[::1]:4000", "10.0.0.5:22", "intranet.example:443", "rebind.example:443",
		"169.254.169.254:80", "peer.tail.ts.net:443", "172.30.0.3:4000", "0.0.0.0:4000",
	} {
		if status, _ := connect(t, address, target); status != http.StatusForbidden {
			t.Fatalf("%s: %d", target, status)
		}
	}

	want := []string{"93.184.216.34:443", "93.184.216.34:22", "93.184.216.35:8080", "symphony.tail.ts.net:8443"}
	if got := u.addresses(); !reflect.DeepEqual(got, want) {
		t.Fatalf("dialed %v", got)
	}
	if !strings.Contains(logs.String(), "egress: refused 127.0.0.1 → intranet.example:443: intranet.example is 10.0.0.5, not a public address") ||
		!strings.Contains(logs.String(), "egress: refused 127.0.0.1 → localhost:4000: lookup localhost") {
		t.Fatalf("logs %q", logs.String())
	}
}

func TestAHostARepositoryNamesIsReachedOnlyAtAPublicAddress(t *testing.T) {
	u := newUpstream(t)
	proxy, _ := newProxy(t, u)
	proxy.LookupIP = func(_ context.Context, _, host string) ([]net.IP, error) {
		return map[string][]net.IP{
			"registry.example": {net.ParseIP("93.184.216.34")},
			"inside.example":   {net.ParseIP("172.18.0.4")},
			"both.example":     {net.ParseIP("172.18.0.4")},
		}[host], nil
	}
	proxy.Allow("127.0.0.1", []string{
		OnlyPublic("registry.example"), OnlyPublic("inside.example:5432"), OnlyPublic("172.18.0.4:5432"), OnlyPublic("both.example"), "both.example",
	})
	address := serve(t, proxy)
	for target, want := range map[string]int{
		"registry.example:443":  http.StatusOK,
		"registry.example:22":   http.StatusForbidden,
		"inside.example:5432":   http.StatusForbidden,
		"172.18.0.4:5432":       http.StatusForbidden,
		"elsewhere.example:443": http.StatusForbidden,
		// Symphony names it too: its own entries may be private.
		"both.example:443": http.StatusOK,
	} {
		status, tunnel := connect(t, address, target)
		if tunnel != nil {
			tunnel.Close()
		}
		if status != want {
			t.Fatalf("%s: %d, not %d", target, status, want)
		}
	}
	got := u.addresses()
	sort.Strings(got)
	if !reflect.DeepEqual(got, []string{"93.184.216.34:443", "both.example:443"}) {
		t.Fatalf("dialed %v", got)
	}
}

func TestAnAllowlistWithoutAnyHostStaysStrict(t *testing.T) {
	proxy := New(log.New(io.Discard, "", 0))
	proxy.Allow("10.0.0.2", []string{"api.anthropic.com"})
	if proxy.Allows("10.0.0.2", "example.com:443") || !proxy.Allows("10.0.0.2", "api.anthropic.com:443") {
		t.Fatal("a strict allowlist reaches only its hosts")
	}
	proxy.Allow("10.0.0.3", []string{AnyHost})
	if !proxy.Allows("10.0.0.3", "example.com:443") || proxy.Allows("10.0.0.3", "no-port") {
		t.Fatal("AnyHost reaches any host:port")
	}
}

func TestAHostResolvingToNoAddressIsRefused(t *testing.T) {
	u := newUpstream(t)
	proxy, logs := newProxy(t, u)
	proxy.LookupIP = func(context.Context, string, string) ([]net.IP, error) { return nil, nil }
	proxy.Allow("127.0.0.1", []string{AnyHost})
	address := serve(t, proxy)
	if status, _ := connect(t, address, "empty.example:443"); status != http.StatusForbidden {
		t.Fatalf("empty.example: %d", status)
	}
	if !strings.Contains(logs.String(), "empty.example resolves to no address") || len(u.addresses()) != 0 {
		t.Fatalf("logs %q dialed %v", logs.String(), u.addresses())
	}
}
