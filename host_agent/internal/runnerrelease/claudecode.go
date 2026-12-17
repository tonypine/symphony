package runnerrelease

import (
	"context"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"strings"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/download"
)

// ClaudeCodeReleases is where Anthropic publishes Claude Code's native releases:
// <version>/<platform>/claude, with the release's manifest.json, which holds each platform's SHA-256
// (the one SymphonyElixir.ClaudeCode.Release pins).
const ClaudeCodeReleases = "https://downloads.claude.ai/claude-code-releases"

// claudeCodePlatforms are Anthropic's names of the platforms Symphony names hosts by.
var claudeCodePlatforms = map[string]string{
	"linux-amd64":  "linux-x64",
	"linux-arm64":  "linux-arm64",
	"darwin-arm64": "darwin-arm64",
}

// ClaudeCodeDownload downloads a Claude Code version's native binary for a platform from releases
// (ClaudeCodeReleases when empty) with client, cancelled once no byte came for stall
// (download.StallTimeout when zero). It sends nothing but the request: no credential.
func ClaudeCodeDownload(releases string, client *http.Client, stall time.Duration) Download {
	if releases == "" {
		releases = ClaudeCodeReleases
	}
	releases = strings.TrimRight(releases, "/")
	return func(ctx context.Context, version, platform string, out io.Writer) error {
		name, ok := claudeCodePlatforms[platform]
		if !ok {
			return fmt.Errorf("Anthropic publishes no Claude Code for %s", platform)
		}
		address := releases + "/" + url.PathEscape(version) + "/" + name + "/claude"
		return downloadAddress(ctx, client, stall, "the Claude Code download", address, out)
	}
}

func downloadAddress(ctx context.Context, client *http.Client, stall time.Duration, what, address string, out io.Writer) error {
	return download.Guarded(ctx, stall, what, func(ctx context.Context, moved func()) error {
		request, err := http.NewRequestWithContext(ctx, http.MethodGet, address, nil)
		if err != nil {
			return err
		}
		response, err := client.Do(request)
		if err != nil {
			return err
		}
		defer response.Body.Close()
		if response.StatusCode/100 != 2 {
			return fmt.Errorf("GET %s: %s", address, response.Status)
		}
		_, err = io.Copy(out, download.Progress{Reader: response.Body, Moved: moved})
		return err
	})
}
