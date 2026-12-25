package hyperv

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"fmt"
	"io"
	"net/http"
	"os"
	"os/exec"
	"strings"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/console"
	"github.com/tonypine/symphony/host_agent/internal/download"
)

// PowerShell runs scripts with Windows PowerShell (Path, `powershell.exe` by default), the script
// on its standard input, never on its command line, with no window on the person's screen.
type PowerShell struct {
	Path string
}

// wholeScript is the command that runs the script on standard input as one script block under
// $ErrorActionPreference 'Stop': the first failure ends the script and exits 1. `-Command -` would
// read standard input as a console does, line by line: a failed line would not stop the next, and a
// `return` would end only its own line.
const wholeScript = `$ErrorActionPreference = 'Stop'; try { & ([scriptblock]::Create([Console]::In.ReadToEnd())) } catch { [Console]::Error.WriteLine(($_ | Out-String)); exit 1 }`

// arguments is PowerShell's command line for a script: no profile, no prompt, no window,
// wholeScript.
func arguments() []string {
	return []string{"-NoProfile", "-NonInteractive", "-WindowStyle", "Hidden", "-ExecutionPolicy", "Bypass", "-Command", wholeScript}
}

// Run runs script and answers its output; a script that fails answers its output's last lines.
func (p PowerShell) Run(ctx context.Context, script string) (string, error) {
	output, err := p.command(ctx, script).CombinedOutput()
	if err != nil {
		return string(output), fmt.Errorf("%w: %s", err, tail(string(output), 2000))
	}
	return string(output), nil
}

// command is PowerShell running script, with no window.
func (p PowerShell) command(ctx context.Context, script string) *exec.Cmd {
	path := p.Path
	if path == "" {
		path = "powershell.exe"
	}
	command := exec.CommandContext(ctx, path, arguments()...)
	command.Stdin = strings.NewReader(script)
	// What it started may keep its output open past its end.
	command.WaitDelay = 5 * time.Second
	console.HideWindow(command)
	return command
}

// counting tells progress the bytes read so far through it.
type counting struct {
	reader   io.Reader
	done     int64
	total    int64
	progress func(done, total int64)
}

func (c *counting) Read(p []byte) (int, error) {
	n, err := c.reader.Read(p)
	if n > 0 {
		c.done += int64(n)
		c.progress(c.done, c.total)
	}
	return n, err
}

func tail(text string, size int) string {
	text = strings.TrimSpace(text)
	if len(text) > size {
		return text[len(text)-size:]
	}
	return text
}

// Download fetches image to path, through path.part, and keeps it only when its SHA-256 matches.
func Download(ctx context.Context, image Image, path string) error {
	return DownloadReporting(nil)(ctx, image, path)
}

// DownloadReporting is Download telling progress, when set, the bytes so far and in all (0 when
// the server does not say) as they arrive.
func DownloadReporting(progress func(done, total int64)) Fetcher {
	return func(ctx context.Context, image Image, path string) error {
		return downloadImage(ctx, image, path, 0, progress)
	}
}

// downloadImage takes as long as bytes come: it ends only once none came for stall (download.StallTimeout when zero). What
// a download that failed left is removed, and the next try starts over.
func downloadImage(ctx context.Context, image Image, path string, stall time.Duration, progress func(done, total int64)) error {
	return download.Guarded(ctx, stall, "the download of "+image.URL, func(ctx context.Context, moved func()) error {
		return fetchImage(ctx, image, path, progress, moved)
	})
}

func fetchImage(ctx context.Context, image Image, path string, progress func(done, total int64), moved func()) error {
	request, err := http.NewRequestWithContext(ctx, http.MethodGet, image.URL, nil)
	if err != nil {
		return err
	}
	response, err := http.DefaultClient.Do(request)
	if err != nil {
		return err
	}
	defer response.Body.Close()
	if response.StatusCode != http.StatusOK {
		return fmt.Errorf("GET %s: %d", image.URL, response.StatusCode)
	}
	part := path + ".part"
	file, err := os.Create(part)
	if err != nil {
		return err
	}
	hash := sha256.New()
	var body io.Reader = download.Progress{Reader: response.Body, Moved: moved}
	if progress != nil {
		total := response.ContentLength
		if total < 0 {
			total = 0
		}
		progress(0, total)
		body = &counting{reader: body, total: total, progress: progress}
	}
	_, err = io.Copy(io.MultiWriter(file, hash), body)
	if closeErr := file.Close(); err == nil {
		err = closeErr
	}
	if err != nil {
		os.Remove(part)
		return err
	}
	if got := hex.EncodeToString(hash.Sum(nil)); got != image.SHA256 {
		os.Remove(part)
		return fmt.Errorf("%s: SHA-256 %s, want %s", image.URL, got, image.SHA256)
	}
	return os.Rename(part, path)
}
