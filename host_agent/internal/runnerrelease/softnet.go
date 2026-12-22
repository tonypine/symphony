package runnerrelease

import (
	"context"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"os"
	"strings"
	"time"
)

// SoftnetReleases is where softnet, the network fence of a Mac's job VMs, is published: a folder per version, each with
// softnet.tar.gz, which holds the program (one universal binary, softnet) beside its licence and readme.
const SoftnetReleases = "https://github.com/openai/softnet/releases/download"

// SoftnetExecutable is softnet's program in its folder, from the folder's root.
const SoftnetExecutable = "softnet"

// SoftnetDownload downloads a version of softnet's tarball from releases, cancelled once no byte came for stall
// (download.StallTimeout when zero). It sends nothing but the request: no credential.
func SoftnetDownload(releases string, client *http.Client, stall time.Duration) Download {
	releases = strings.TrimRight(releases, "/")
	return func(ctx context.Context, version, _ string, out io.Writer) error {
		address := releases + "/" + url.PathEscape(version) + "/softnet.tar.gz"
		return downloadAddress(ctx, client, stall, "the download of softnet", address, out)
	}
}

// FetchSoftnet answers the folder of version of softnet, its program at SoftnetExecutable: fetched and checked as Fetch
// does a release, the tarball against digest, its SHA-256.
func (c *Cache) FetchSoftnet(ctx context.Context, version, platform, digest string, download Download) (string, error) {
	if !versionName.MatchString(version) {
		return "", fmt.Errorf("%q is not a version of softnet", version)
	}
	program := artifact{what: "softnet " + version, executable: SoftnetExecutable, settle: func(tarball *os.File, partial string) error {
		return unpack(tarball, partial)
	}}
	return c.fetch(ctx, program, version, version, platform, digest, download)
}
