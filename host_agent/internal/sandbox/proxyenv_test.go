package sandbox

import (
	"slices"
	"testing"
)

func TestAProgramOfASandboxGoesOutByTheProxyNodeIncludedAndToTheLoopbackStraight(t *testing.T) {
	const proxy = "http://172.25.2.1:3128"
	environment := ProxyEnvironment(proxy)
	for _, want := range []string{"HTTPS_PROXY=" + proxy, "https_proxy=" + proxy, "HTTP_PROXY=" + proxy, "http_proxy=" + proxy,
		"NO_PROXY=localhost,127.0.0.1,::1,[::1]", "no_proxy=localhost,127.0.0.1,::1,[::1]", "NODE_USE_ENV_PROXY=1"} {
		if !slices.Contains(environment, want) {
			t.Errorf("no %s in %v", want, environment)
		}
	}
}
