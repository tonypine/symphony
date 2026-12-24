//go:build !windows

package macuser

import (
	_ "embed"
	"errors"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"text/template"
)

//go:embed seatbelt.sb.tmpl
var profileTemplate string

var profileText = template.Must(template.New("seatbelt").Funcs(template.FuncMap{"q": quote}).Parse(profileTemplate))

// Profile is what a sandbox's Seatbelt profile says: the home (read and written), the other paths
// read (and started from) and written, the Mach services reached, the proxy's port on the loopback,
// the loopback ports of the host's own services, which the sandbox does not reach (HostPorts: the
// rest of the loopback is the sandbox's own servers'), and, for the runner, its control folder
// (where it listens) and the desktop jobs' socket. Its Unix sockets are its own under the home and
// Sockets: it listens and connects there.
type Profile struct {
	Home          string
	Reads         []string
	Writes        []string
	Sockets       []string
	Services      []string
	ControlDir    string
	DesktopSocket string
	ProxyPort     int
	HostPorts     []int
}

// macWaysIn are the macOS services a person comes into a Mac by, served on the loopback too: ssh, Kerberos,
// Apple Remote Desktop and screen sharing. They take a user's password, so whatever reached them could try it.
var macWaysIn = []int{22, 88, 3283, 5900}

// systemLoopbackPorts are the macOS services a Mac may serve on the loopback, which no sandbox
// reaches: its ways in, and the Android emulators' adb server, consoles and adb ports (emulator.go).
var systemLoopbackPorts = append(append(slices.Clone(macWaysIn), 5037), portsFrom(5554, 5585)...)

// portsFrom is first to last.
func portsFrom(first, last int) []int {
	ports := make([]int, 0, last-first+1)
	for port := first; port <= last; port++ {
		ports = append(ports, port)
	}
	return ports
}

// runnerServices are the Mach services a runner and the tools it starts reach: users and groups,
// notifications, logging, preferences, certificate trust (TLS through the proxy) and the
// per-user temporary folder. None starts, opens or reads anything for the sandbox.
var runnerServices = []string{
	"com.apple.system.opendirectoryd.libinfo",
	"com.apple.system.opendirectoryd.membership",
	"com.apple.system.DirectoryService.libinfo_v1",
	"com.apple.system.notification_center",
	"com.apple.system.logger",
	"com.apple.logd",
	"com.apple.logd.events",
	"com.apple.diagnosticd",
	"com.apple.cfprefsd.daemon",
	"com.apple.cfprefsd.agent",
	"com.apple.trustd",
	"com.apple.trustd.agent",
	"com.apple.bsd.dirhelper",
	// The process list pgrep and pkill read (libsysmon): the system's tools have no other way to it.
	"com.apple.sysmond",
}

// desktopServices are what a desktop job's build (xcodebuild build-for-testing) reaches besides:
// the simulators and the test manager (destinations), the file type map xcodebuild reads
// (lsd.mapdb: read only; opening and launching go through launchservicesd and lsd.modifydb, still
// denied), file events, and the power assertion xcodebuild takes. The job's tests run outside any
// profile (xcodebuildTestParts): xcodebuild launches the test runner through LaunchServices.
var desktopServices = []string{
	"com.apple.CoreSimulator.CoreSimulatorService",
	"com.apple.testmanagerd",
	"com.apple.testmanagerd.control",
	"com.apple.lsd.mapdb",
	"com.apple.FSEvents",
	"com.apple.PowerManagement.control",
}

// Render is profile's Seatbelt text. A path with a quote, a backslash or a line break is refused.
func Render(profile Profile) (string, error) {
	profile.Reads = append([]string{profile.Home}, profile.Reads...)
	profile.Writes = append([]string{profile.Home}, profile.Writes...)
	profile.Sockets = append([]string{profile.Home}, profile.Sockets...)
	paths := append(append(append(append([]string{profile.ControlDir, profile.DesktopSocket}, profile.Reads...), profile.Writes...), profile.Sockets...), profile.Services...)
	for _, path := range paths {
		if strings.ContainsAny(path, "\"\\\n\r") {
			return "", errors.New("a sandbox path holds a quote, a backslash or a line break")
		}
	}
	if profile.Home == "" || profile.ProxyPort <= 0 {
		return "", errors.New("a sandbox profile needs a home and a proxy port")
	}
	// The sandbox's own proxy is never among the ports refused.
	profile.HostPorts = slices.DeleteFunc(slices.Clone(profile.HostPorts), func(port int) bool { return port == profile.ProxyPort })
	var text strings.Builder
	if err := profileText.Execute(&text, profile); err != nil {
		return "", err
	}
	return text.String(), nil
}

func quote(path string) string { return `"` + path + `"` }

// systemReads are what every sandbox reads besides its home: the system, the command line tools,
// Xcode, Homebrew's tools, the agent's own, the runner's release and mise's shared installs.
func systemReads(runnerRoot, miseShared string) []string {
	paths := []string{
		"/usr", "/bin", "/sbin", "/System", "/private/etc",
		"/private/var/db/timezone", "/private/var/select", "/private/var/db/xcode_select_link",
		"/Library/Developer", "/Library/Apple", "/Library/Preferences/com.apple.dt.Xcode.plist", "/Applications/Xcode.app", "/opt/homebrew", agentToolsFolder,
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
