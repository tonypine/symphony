package egress

import (
	"bufio"
	"context"
	"errors"
	"io"
	"net"
	"net/http"
	"net/url"
	"strings"
	"testing"
)

// answer is what the proxy at address answers request with: its status line, headers and body.
func answer(t *testing.T, address, request string) (string, http.Header, string) {
	t.Helper()
	connection, err := net.Dial("tcp", address)
	if err != nil {
		t.Fatal(err)
	}
	defer connection.Close()
	_, _ = io.WriteString(connection, request)
	response, err := http.ReadResponse(bufio.NewReader(connection), nil)
	if err != nil {
		t.Fatal(err)
	}
	defer response.Body.Close()
	body, err := io.ReadAll(response.Body)
	if err != nil {
		t.Fatal(err)
	}
	return response.Status, response.Header, string(body)
}

func TestARefusalNamesTheHostAndSaysWhyWhereverAClientMayShowIt(t *testing.T) {
	proxy, _ := newProxy(t, newUpstream(t))
	proxy.LookupIP = func(context.Context, string, string) ([]net.IP, error) {
		return []net.IP{net.ParseIP("172.18.0.4")}, nil
	}
	proxy.Dial = func(context.Context, string, string) (net.Conn, error) { return nil, errors.New("connection refused") }
	proxy.Packages = fakePackages{}
	proxy.Allow("127.0.0.1", []string{"api.anthropic.com", OnlyPublic("inside.example")})
	address := serve(t, proxy)
	tunnel := func(target string) string { return "CONNECT " + target + " HTTP/1.1\r\nHost: " + target + "\r\n\r\n" }

	for _, refused := range []struct{ request, status, reason string }{
		{tunnel("data.example.gov:443"), "403 data.example.gov is not among the hosts this sandbox reaches", ""},
		{tunnel("api.anthropic.com:22"), "403 api.anthropic.com:22 is not among the hosts this sandbox reaches", ""},
		{tunnel("inside.example:443"), "403 inside.example does not resolve to a public address, and this sandbox reaches no other", ""},
		{tunnel("api.anthropic.com:443"), "502 api.anthropic.com could not be reached from this sandbox's host", ""},
		// net/http writes these status lines, so the header and the body say why.
		{"GET /packages/npm/alpha HTTP/1.1\r\nHost: " + address + "\r\n\r\n", "403 Forbidden", "registry.npmjs.org is not among the hosts this sandbox reaches"},
		{"GET http://example.com/ HTTP/1.1\r\nHost: example.com\r\n\r\n", "405 Method Not Allowed", "this sandbox reaches other hosts over HTTPS only"},
	} {
		reason := refused.reason
		if reason == "" {
			reason = refused.status[len("403 "):]
		}
		status, header, body := answer(t, address, refused.request)
		if status != refused.status || header.Get(refusalHeader) != reason || body != reason+"\n" {
			t.Errorf("%q:\nstatus %q\nheader %q\nbody %q", refused.request, status, header.Get(refusalHeader), body)
		}
		// It says why this host, never what else the sandbox reaches.
		if strings.Contains(body, "anthropic") && !strings.Contains(refused.request, "anthropic") {
			t.Errorf("a refusal lists the allowlist: %q", body)
		}
	}
}

func TestAClientsErrorCarriesTheRefusal(t *testing.T) {
	proxy, _ := newProxy(t, newUpstream(t))
	proxy.Allow("127.0.0.1", []string{"api.anthropic.com"})
	client := &http.Client{Transport: &http.Transport{Proxy: http.ProxyURL(&url.URL{Scheme: "http", Host: serve(t, proxy)})}}
	response, err := client.Get("https://data.example.gov/cities.json")
	if err == nil {
		response.Body.Close()
		t.Fatal("the request went through")
	}
	if !strings.Contains(err.Error(), "data.example.gov is not among the hosts this sandbox reaches") {
		t.Fatalf("the client says %q", err)
	}
}

func TestARefusalHoldsOnlyWhatAHostsNameHolds(t *testing.T) {
	if got := shown("a\r\nX-Evil \x00é.example:443"); got != "aX-Evil.example" {
		t.Fatalf("shown %q", got)
	}
}
