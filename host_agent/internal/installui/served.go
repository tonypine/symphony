package installui

import (
	"context"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"strings"
	"time"
)

// AgentArch is the agent build a Windows machine runs, as Symphony serves it.
const AgentArch = "windows-amd64"

// ServedDigest asks Symphony's agent channel at address (".../agent") for the SHA-256 of the agent
// build it serves (GET <address>/binary/windows-amd64/sha256): the build the install puts in place.
func ServedDigest(client *http.Client, address string) func(ctx context.Context) (string, error) {
	return func(ctx context.Context) (string, error) {
		ctx, cancel := context.WithTimeout(ctx, 10*time.Second)
		defer cancel()
		request, err := http.NewRequestWithContext(ctx, http.MethodGet, strings.TrimRight(address, "/")+"/binary/"+AgentArch+"/sha256", nil)
		if err != nil {
			return "", err
		}
		response, err := client.Do(request)
		if err != nil {
			return "", err
		}
		defer response.Body.Close()
		body, err := io.ReadAll(io.LimitReader(response.Body, 1024))
		if err != nil {
			return "", err
		}
		if response.StatusCode != http.StatusOK {
			return "", fmt.Errorf("Symphony's agent build: %d", response.StatusCode)
		}
		digest := strings.ToLower(strings.TrimSpace(string(body)))
		if len(digest) != 64 || strings.Trim(digest, "0123456789abcdef") != "" {
			return "", fmt.Errorf("Symphony's agent build: not a SHA-256: %q", digest)
		}
		return digest, nil
	}
}

// DisplayAddress is the Symphony at the agent channel address as a person knows it: its scheme,
// host and port, without the channel's path ("http://100.87.127.95:9080").
func DisplayAddress(address string) string {
	parsed, err := url.Parse(address)
	if err != nil || parsed.Scheme == "" || parsed.Host == "" {
		return address
	}
	return parsed.Scheme + "://" + parsed.Host
}
