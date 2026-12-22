//go:build !windows

package macuser

import (
	"bytes"
	"context"
	_ "embed"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"image"
	_ "image/png"
	"io"
	"net"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/vmcheck"
)

//go:embed vmcheck.swift
var vmCheckApp string

const (
	vmCheckBundleID = "com.tonypine.symphony.vm-check"
	vmCheckInfo     = `<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>` + vmCheckBundleID + `</string>
<key>CFBundleExecutable</key><string>Check</string>
<key>CFBundleName</key><string>Symphony check</string>
<key>CFBundlePackageType</key><string>APPL</string>
</dict></plist>
`
	// uiDriverStart is how long WebDriverAgentMac has to answer, as the macOS UI adapter gives it.
	uiDriverStart = 90 * time.Second
	// settling is how long the window has to be drawn, or drawn again after the click.
	settling = 10 * time.Second
	// pictureWithin is how long one picture may take, beside settling: a loaded VM takes seconds for it.
	pictureWithin = time.Minute
)

// VMChecks are what a new macOS host VM shows before it takes work: what a desktop test needs, through
// WebDriverAgentMac as a test goes, and that nobody else gets in.
func (d *Driver) VMChecks() []vmcheck.Check {
	return []vmcheck.Check{
		vmcheck.ScreenPortClosed(),
		{Failing: "The image's own password still works", Run: func(ctx context.Context) error {
			if d.opensWithImagePassword(ctx) {
				return errors.New("dscl took it")
			}
			return ctx.Err()
		}},
		{Failing: "An app can't be opened, clicked and pictured", Run: d.checkDesktopTest},
	}
}

// checkDesktopTest opens an app, finds its window in a picture of the screen, clicks it and finds the click in another.
func (d *Driver) checkDesktopTest(ctx context.Context) error {
	if err := d.checkDesktop(ctx); err != nil {
		return err
	}
	user, found, err := d.consoleUser(ctx)
	if err != nil {
		return err
	}
	if !found || user.name != d.desktopUserName() {
		return fmt.Errorf("%s is not at the desktop", d.desktopUserName())
	}
	// Under /tmp, which the desktop user can pass through: what is made here is root's, for it to read.
	folder, err := os.MkdirTemp("/tmp", "symphony-vm-check")
	if err != nil {
		return err
	}
	defer os.RemoveAll(folder)
	if err := os.Chmod(folder, 0o755); err != nil {
		return err
	}
	app, err := d.buildVMCheckApp(ctx, folder)
	if err != nil {
		return err
	}
	driver, stop, err := d.startUIDriver(ctx, folder, user)
	if err != nil {
		return err
	}
	defer stop()
	return checkApp(ctx, driver, app, settling)
}

func (d *Driver) buildVMCheckApp(ctx context.Context, folder string) (string, error) {
	app, source := filepath.Join(folder, "Check.app"), filepath.Join(folder, "main.swift")
	programs := filepath.Join(app, "Contents", "MacOS")
	if err := errors.Join(
		os.MkdirAll(programs, 0o755),
		os.WriteFile(filepath.Join(app, "Contents", "Info.plist"), []byte(vmCheckInfo), 0o644),
		os.WriteFile(source, []byte(vmCheckApp), 0o644),
	); err != nil {
		return "", err
	}
	for _, command := range []stepCommand{
		{tool: d.Tools.Swiftc, args: []string{"-o", filepath.Join(programs, "Check"), source}},
		{tool: d.Tools.Codesign, args: []string{"--force", "--sign", "-", app}},
	} {
		if _, err := runStepCommand(ctx, command); err != nil {
			return "", err
		}
	}
	return app, nil
}

// startUIDriver starts WebDriverAgentMac in the desktop user's session, as the macOS UI adapter does
// (adapters/macos-appium/lib/host.mjs), and answers its address once it answers, and what ends it.
func (d *Driver) startUIDriver(ctx context.Context, folder string, user account) (string, func(), error) {
	port, err := freePort()
	if err != nil {
		return "", nil, err
	}
	testRun, err := d.writeUIDriverTestRun(ctx, folder, port)
	if err != nil {
		return "", nil, err
	}
	own := filepath.Join(folder, "own")
	if err := os.Mkdir(own, 0o700); err != nil {
		return "", nil, err
	}
	if _, err := runStepCommand(ctx, stepCommand{tool: d.Tools.Chown, args: []string{user.owner(), own}}); err != nil {
		return "", nil, err
	}
	argv := append([]string{"asuser", user.uid}, d.AsUser...)
	argv = append(argv, user.uid, user.gid, "--", d.Tools.Xcodebuild, "test-without-building", "-xctestrun", testRun, "-destination", "platform=macOS",
		"-derivedDataPath", own)
	running, cancel := context.WithCancel(ctx)
	command := exec.CommandContext(running, d.Tools.Launchctl, argv...)
	command.Dir, command.Env = "/", []string{"PATH=" + searchPath, "USER=" + user.name, "HOME=" + filepath.Join(d.HomeRoot, user.name), "TMPDIR=" + own}
	var output bytes.Buffer
	command.Stdout, command.Stderr = &output, &output
	command.WaitDelay = time.Second
	if err := command.Start(); err != nil {
		cancel()
		return "", nil, err
	}
	ended := make(chan struct{})
	go func() {
		defer close(ended)
		_ = command.Wait()
	}()
	stop := func() {
		// The runner is launchd's, no child of xcodebuild: it is the one that listens on the port made for it.
		d.endListener(context.WithoutCancel(ctx), port)
		cancel()
		<-ended
	}
	address := "http://127.0.0.1:" + strconv.Itoa(port)
	starting, cancelStart := context.WithTimeout(ctx, uiDriverStart)
	defer cancelStart()
	for {
		if _, err := callUIDriver(starting, http.MethodGet, address+"/status", nil); err == nil {
			return address, stop, nil
		}
		select {
		case <-ended:
			stop()
			return "", nil, fmt.Errorf("WebDriverAgentMac ended as it started: %s", getTail(output.String(), commandOutputTailSize))
		case <-starting.Done():
			stop()
			return "", nil, fmt.Errorf("WebDriverAgentMac did not answer within %s: %s", uiDriverStart, getTail(output.String(), commandOutputTailSize))
		case <-time.After(500 * time.Millisecond):
		}
	}
}

// writeUIDriverTestRun is the prebuilt test run with the port the runner is to listen on: xcodebuild hands the runner
// only the file's environment.
func (d *Driver) writeUIDriverTestRun(ctx context.Context, folder string, port int) (string, error) {
	products := filepath.Join(d.getWebDriverAgentBuildFolder(), "Build", "Products")
	found, _ := filepath.Glob(filepath.Join(products, "*.xctestrun"))
	if len(found) == 0 {
		return "", fmt.Errorf("WebDriverAgentMac is not built in %s", products)
	}
	text, err := runStepCommand(ctx, stepCommand{tool: d.Tools.Plutil, args: []string{"-convert", "json", "-o", "-", found[0]}})
	if err != nil {
		return "", err
	}
	// The file's own folder, which the copy is not in.
	quoted, err := json.Marshal(products)
	if err != nil {
		return "", err
	}
	rooted := strings.ReplaceAll(string(text), "__TESTROOT__", strings.Trim(string(quoted), `"`))
	var plan map[string]map[string]any
	if err := json.Unmarshal([]byte(rooted), &plan); err != nil {
		return "", fmt.Errorf("%s: %w", found[0], err)
	}
	for name, target := range plan {
		if name == "__xctestrun_metadata__" {
			continue
		}
		environment, _ := target["EnvironmentVariables"].(map[string]any)
		if environment == nil {
			environment = map[string]any{}
		}
		environment["USE_HOST"], environment["USE_PORT"] = "127.0.0.1", strconv.Itoa(port)
		target["EnvironmentVariables"] = environment
	}
	planned, err := json.Marshal(plan)
	if err != nil {
		return "", err
	}
	asJSON, testRun := filepath.Join(folder, "check.json"), filepath.Join(folder, "check.xctestrun")
	if err := os.WriteFile(asJSON, planned, 0o644); err != nil {
		return "", err
	}
	_, err = runStepCommand(ctx, stepCommand{tool: d.Tools.Plutil, args: []string{"-convert", "xml1", "-o", testRun, asJSON}})
	return testRun, err
}

func (d *Driver) endListener(ctx context.Context, port int) {
	output, _ := runStepCommand(ctx, stepCommand{tool: d.Tools.Lsof, args: []string{"-nP", "-t", "-iTCP:" + strconv.Itoa(port), "-sTCP:LISTEN"}})
	kill := d.Signal
	if kill == nil {
		kill = syscall.Kill
	}
	for _, field := range strings.Fields(string(output)) {
		if pid, err := strconv.Atoi(field); err == nil && pid > 1 {
			_ = kill(pid, syscall.SIGKILL)
		}
	}
}

func freePort() (int, error) {
	listener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		return 0, err
	}
	defer listener.Close()
	return listener.Addr().(*net.TCPAddr).Port, nil
}

// checkApp opens app through the WebDriverAgentMac at driver and looks for its button in pictures of the screen:
// magenta before a click, green after, each within settling.
func checkApp(ctx context.Context, driver, app string, settling time.Duration) error {
	opened, err := callUIDriver(ctx, http.MethodPost, driver+"/session", map[string]any{
		"capabilities": map[string]any{"alwaysMatch": map[string]any{"bundleId": vmCheckBundleID, "appPath": app}, "firstMatch": []any{map[string]any{}}},
	})
	if err != nil {
		return fmt.Errorf("opening an app: %w", err)
	}
	session := driver + "/session/" + opened.SessionID
	// It ends the app too.
	defer func() { _, _ = callUIDriver(context.WithoutCancel(ctx), http.MethodDelete, session, nil) }()
	found, err := callUIDriver(ctx, http.MethodPost, session+"/element", map[string]any{"using": "accessibility id", "value": "vm-check"})
	if err != nil {
		return fmt.Errorf("finding the app's window: %w", err)
	}
	var element map[string]string
	if err := json.Unmarshal(found.Value, &element); err != nil || len(element) == 0 {
		return fmt.Errorf("finding the app's window: %s", found.Value)
	}
	var id string
	for _, id = range element {
	}
	if err := awaitColour(ctx, session, isMagenta, settling); err != nil {
		return fmt.Errorf("the app's window in a picture: %w", err)
	}
	if _, err := callUIDriver(ctx, http.MethodPost, session+"/element/"+id+"/click", map[string]any{}); err != nil {
		return fmt.Errorf("clicking the app: %w", err)
	}
	if err := awaitColour(ctx, session, isGreen, settling); err != nil {
		return fmt.Errorf("the click in a picture: %w", err)
	}
	return nil
}

func isMagenta(r, g, b uint32) bool { return r > 0xb000 && g < 0x7000 && b > 0xb000 }

func isGreen(r, g, b uint32) bool { return r < 0xa000 && g > 0xb000 && b < 0xa000 }

// awaitColour takes pictures of the screen until its middle, where the window is, has the colour. A picture taken
// without the Screen Recording grant shows the desktop only. The end of settling cuts no picture short: what the last one
// shows is the answer, and one that fails after it says both.
func awaitColour(ctx context.Context, session string, is func(r, g, b uint32) bool, settling time.Duration) error {
	settled := time.After(settling)
	var notThere error
	for {
		r, g, b, err := readMiddleColour(ctx, session)
		if err != nil && notThere != nil {
			return fmt.Errorf("%w; the next picture failed: %w", notThere, err)
		}
		if err != nil {
			return err
		}
		if is(r, g, b) {
			return nil
		}
		notThere = fmt.Errorf("it is not there: the screen's middle is #%02x%02x%02x", r>>8, g>>8, b>>8)
		select {
		case <-ctx.Done():
			return notThere
		case <-settled:
			return notThere
		case <-time.After(500 * time.Millisecond):
		}
	}
}

// readMiddleColour takes a picture of the screen and reads its colour a little off the middle, which the button's title covers.
func readMiddleColour(ctx context.Context, session string) (r, g, b uint32, err error) {
	ctx, cancel := context.WithTimeout(ctx, pictureWithin)
	defer cancel()
	taken, err := callUIDriver(ctx, http.MethodGet, session+"/screenshot", nil)
	if err != nil {
		return 0, 0, 0, err
	}
	var encoded string
	if err := json.Unmarshal(taken.Value, &encoded); err != nil {
		return 0, 0, 0, err
	}
	picture, _, err := image.Decode(base64.NewDecoder(base64.StdEncoding, strings.NewReader(encoded)))
	if err != nil {
		return 0, 0, 0, err
	}
	bounds := picture.Bounds()
	r, g, b, _ = picture.At(bounds.Min.X+bounds.Dx()/2, bounds.Min.Y+bounds.Dy()/2-bounds.Dy()/20).RGBA()
	return r, g, b, nil
}

type uiDriverAnswer struct {
	SessionID string          `json:"sessionId"`
	Value     json.RawMessage `json:"value"`
}

// maxUIDriverAnswer bounds an answer: a picture of a 2560x1440 screen, in base64.
const maxUIDriverAnswer = 64 << 20

func callUIDriver(ctx context.Context, method, url string, body any) (uiDriverAnswer, error) {
	var answer uiDriverAnswer
	var sent io.Reader
	if body != nil {
		data, err := json.Marshal(body)
		if err != nil {
			return answer, err
		}
		sent = bytes.NewReader(data)
	}
	request, err := http.NewRequestWithContext(ctx, method, url, sent)
	if err != nil {
		return answer, err
	}
	request.Header.Set("Content-Type", "application/json")
	response, err := http.DefaultClient.Do(request)
	if err != nil {
		return answer, err
	}
	defer response.Body.Close()
	data, err := io.ReadAll(io.LimitReader(response.Body, maxUIDriverAnswer))
	if err != nil {
		return answer, err
	}
	if response.StatusCode != http.StatusOK {
		return answer, fmt.Errorf("WebDriverAgentMac answered %d: %s", response.StatusCode, getTail(string(data), commandOutputTailSize))
	}
	return answer, json.Unmarshal(data, &answer)
}
