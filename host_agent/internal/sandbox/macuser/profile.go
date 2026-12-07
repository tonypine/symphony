package macuser

import (
	_ "embed"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"text/template"
)

//go:embed seatbelt.sb.tmpl
var profileTemplate string

var profileText = template.Must(template.New("seatbelt").Funcs(template.FuncMap{"q": quote}).Parse(profileTemplate))

// Profile is what a sandbox's Seatbelt profile says: the home (read and written), the other paths
// read and written, the proxy's port on the loopback, and, for the runner, its control folder (where
// it listens) and the desktop jobs' socket; for a desktop job, the loopback open.
type Profile struct {
	Home          string
	Reads         []string
	Writes        []string
	ControlDir    string
	DesktopSocket string
	ProxyPort     int
	Loopback      bool
}

// Render is profile's Seatbelt text. A path with a quote, a backslash or a line break is refused.
func Render(profile Profile) (string, error) {
	profile.Reads = append([]string{profile.Home}, profile.Reads...)
	profile.Writes = append([]string{profile.Home}, profile.Writes...)
	paths := append(append([]string{profile.ControlDir, profile.DesktopSocket}, profile.Reads...), profile.Writes...)
	for _, path := range paths {
		if strings.ContainsAny(path, "\"\\\n\r") {
			return "", errors.New("a sandbox path holds a quote, a backslash or a line break")
		}
	}
	if profile.Home == "" || profile.ProxyPort <= 0 {
		return "", errors.New("a sandbox profile needs a home and a proxy port")
	}
	var text strings.Builder
	if err := profileText.Execute(&text, profile); err != nil {
		return "", err
	}
	return text.String(), nil
}

func quote(path string) string { return `"` + path + `"` }

// systemReads are what every sandbox reads besides its home: the system, the command line tools,
// Xcode, Homebrew's tools, the runner's release and mise's shared installs.
func systemReads(runnerRoot, miseShared string) []string {
	paths := []string{
		"/usr", "/bin", "/sbin", "/System", "/private/etc", "/dev",
		"/private/var/db/timezone", "/private/var/select", "/private/var/db/xcode_select_link",
		"/Library/Developer", "/Library/Apple", "/Library/Preferences/com.apple.dt.Xcode.plist", "/Applications/Xcode.app", "/opt/homebrew",
		runnerRoot, miseShared,
	}
	resolved := make([]string, 0, len(paths)+1)
	for _, path := range paths {
		resolved = append(resolved, resolve(path))
	}
	if xcode := selectedXcode("/private/var/db/xcode_select_link"); xcode != "" {
		resolved = append(resolved, xcode)
	}
	return resolved
}

// selectedXcode is the .app bundle the xcode-select link points into, whatever its name
// (Xcode_27.app), or "" when it points at the command line tools or nowhere: its tools load
// frameworks from beside its Developer folder, so the whole bundle is read.
func selectedXcode(link string) string {
	developer, err := filepath.EvalSymlinks(link)
	if err != nil {
		return ""
	}
	for dir := developer; dir != "/" && dir != "."; dir = filepath.Dir(dir) {
		if strings.HasSuffix(dir, ".app") {
			return dir
		}
	}
	return ""
}

// resolve is path with its symbolic links followed as far as it exists (Seatbelt matches resolved
// paths: /var is /private/var).
func resolve(path string) string {
	if path == "" || path == "/" {
		return path
	}
	if real, err := filepath.EvalSymlinks(path); err == nil {
		return real
	}
	if _, err := os.Lstat(path); err == nil {
		return path
	}
	return filepath.Join(resolve(filepath.Dir(path)), filepath.Base(path))
}
