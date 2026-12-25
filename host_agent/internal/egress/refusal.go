package egress

import (
	"fmt"
	"net"
	"net/http"
	"strings"
)

// refusalHeader carries why the proxy refused, for a client that shows the headers of its proxy's answer.
const refusalHeader = "X-Symphony-Egress"

// refusal is an answer that opens no tunnel, and why, in a sentence for whoever runs the client.
type refusal struct {
	status int
	reason string
}

// notAllowed refuses target ("host:port"), which the sandbox's allowlist does not name.
func notAllowed(target string) refusal {
	return refusal{http.StatusForbidden, shown(target) + " is not among the hosts this sandbox reaches"}
}

// notPublic refuses target, which the allowlist lets through only as a public host.
func notPublic(target string) refusal {
	return refusal{http.StatusForbidden, shown(target) + " does not resolve to a public address, and this sandbox reaches no other"}
}

// unreached says target is allowed and did not take the connection.
func unreached(target string) refusal {
	return refusal{http.StatusBadGateway, shown(target) + " could not be reached from this sandbox's host"}
}

// clearText refuses a request that asks for no tunnel.
var clearText = refusal{http.StatusMethodNotAllowed, "this sandbox reaches other hosts over HTTPS only"}

// shown is target as a reader names it: its host alone on HTTPS's port. The client wrote it, so only what a host's name
// holds is kept, and never a line of a header.
func shown(target string) string {
	if host, port, err := net.SplitHostPort(target); err == nil && port == "443" {
		target = host
	}
	return strings.Map(func(r rune) rune {
		if r <= ' ' || r > '~' {
			return -1
		}
		return r
	}, target)
}

// respondRefused answers a CONNECT with why it opened no tunnel, wherever a client may show it: the status line (Go, and
// curl and git when verbose), the header, and the body (npm and pnpm, which read the proxy's answer as the registry's).
func respondRefused(connection net.Conn, r refusal) {
	body := r.reason + "\n"
	_, _ = fmt.Fprintf(connection, "HTTP/1.1 %d %s\r\n%s: %s\r\nContent-Type: text/plain; charset=utf-8\r\nContent-Length: %d\r\nConnection: close\r\n\r\n%s",
		r.status, r.reason, refusalHeader, r.reason, len(body), body)
}

// refuse answers a request that asks for no tunnel, as respondRefused does but for the status line, which is net/http's.
func refuse(w http.ResponseWriter, r refusal) {
	w.Header().Set(refusalHeader, r.reason)
	w.Header().Set("Connection", "close")
	http.Error(w, r.reason, r.status)
}
