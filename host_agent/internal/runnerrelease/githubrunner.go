package runnerrelease

import (
	"context"
	"io"
	"net/http"
	"strings"
	"time"
)

// GitHubRunnerReleases is where GitHub publishes its runner program, a folder per version.
const GitHubRunnerReleases = "https://github.com/actions/runner/releases/download"

// GitHubRunnerDownload downloads a version of GitHub's runner program for an arm64 Mac from releases, cancelled once no byte came for stall
// (download.StallTimeout when zero).
func GitHubRunnerDownload(releases string, client *http.Client, stall time.Duration) Download {
	releases = strings.TrimRight(releases, "/")
	return func(ctx context.Context, version, _ string, out io.Writer) error {
		address := releases + "/v" + version + "/actions-runner-osx-arm64-" + version + ".tar.gz"
		return downloadAddress(ctx, client, stall, "the download of GitHub's runner", address, out)
	}
}
