package sandbox

// LoopbackHosts are the loopback's names, NO_PROXY's. The IPv6 address is there with its brackets
// too: Node's fetch compares a URL's host as it is written, "[::1]".
const LoopbackHosts = "localhost,127.0.0.1,::1,[::1]"

// ProxyEnvironment sends what a program of a sandbox sends out of it to the egress proxy at proxy
// ("http://<address>:<port>"), and what goes to the loopback (the sandbox's own servers: a QA app,
// a test's) straight there: the proxy serves only CONNECT to its allowlist. Node reads the proxy
// variables only when NODE_USE_ENV_PROXY says so, from 22.21 and 24.5 (its fetch from 24.0); an older
// Node ignores it.
func ProxyEnvironment(proxy string) []string {
	return []string{"HTTPS_PROXY=" + proxy, "https_proxy=" + proxy, "HTTP_PROXY=" + proxy, "http_proxy=" + proxy,
		"NO_PROXY=" + LoopbackHosts, "no_proxy=" + LoopbackHosts, "NODE_USE_ENV_PROXY=1"}
}
