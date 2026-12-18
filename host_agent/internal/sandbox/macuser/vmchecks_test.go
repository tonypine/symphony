//go:build !windows

package macuser

import (
	"bytes"
	"context"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"image"
	"image/color"
	"image/draw"
	"image/png"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"syscall"
	"testing"
	"time"
)

// uiDriverStandIn is a WebDriverAgentMac whose screen shows a magenta window, green once clicked.
type uiDriverStandIn struct {
	clicked, deleted atomic.Bool
	// blind is a runner without the Screen Recording grant, deaf one whose clicks reach nothing.
	blind, deaf, closed bool
	// pictures is how many pictures it takes before it fails; 0 for no end.
	pictures, taken int32
}

func (u *uiDriverStandIn) ServeHTTP(w http.ResponseWriter, request *http.Request) {
	answer := func(value any) {
		_ = json.NewEncoder(w).Encode(map[string]any{"sessionId": "s1", "value": value})
	}
	switch request.Method + " " + request.URL.Path {
	case "GET /status":
		answer(map[string]any{"state": "success"})
	case "POST /session":
		var body struct {
			Capabilities struct{ AlwaysMatch map[string]string }
		}
		_ = json.NewDecoder(request.Body).Decode(&body)
		if u.closed || body.Capabilities.AlwaysMatch["bundleId"] != vmCheckBundleID || body.Capabilities.AlwaysMatch["appPath"] == "" {
			http.Error(w, "no app", http.StatusInternalServerError)
			return
		}
		answer(map[string]any{})
	case "POST /session/s1/element":
		answer(map[string]string{"element-6066-11e4-a52e-4f735466cecf": "e1"})
	case "POST /session/s1/element/e1/click":
		u.clicked.Store(!u.deaf)
		answer(nil)
	case "GET /session/s1/screenshot":
		if taken := atomic.AddInt32(&u.taken, 1); u.pictures > 0 && taken > u.pictures {
			http.Error(w, "no picture", http.StatusInternalServerError)
			return
		}
		screen := image.NewRGBA(image.Rect(0, 0, 256, 144))
		if !u.blind {
			window := color.RGBA{0xff, 0, 0xff, 0xff}
			if u.clicked.Load() {
				window = color.RGBA{0x20, 0xff, 0, 0xff}
			}
			draw.Draw(screen, image.Rect(98, 52, 158, 92), &image.Uniform{C: window}, image.Point{}, draw.Src)
		}
		var picture bytes.Buffer
		_ = png.Encode(&picture, screen)
		answer(base64.StdEncoding.EncodeToString(picture.Bytes()))
	case "DELETE /session/s1":
		u.deleted.Store(true)
		answer(nil)
	default:
		http.NotFound(w, request)
	}
}

func TestAnAppIsOpenedClickedAndPictured(t *testing.T) {
	for name, test := range map[string]struct {
		driver   *uiDriverStandIn
		settling time.Duration
		fails    string
	}{
		"all of it": {&uiDriverStandIn{}, settling, ""},
		"no app":    {&uiDriverStandIn{closed: true}, settling, "opening an app"},
		// The time to settle is over before the first picture came, as on a loaded VM: what it shows is said all the same.
		"no picture":     {&uiDriverStandIn{blind: true}, 0, "the app's window in a picture: it is not there: the screen's middle is #000000"},
		"no click lands": {&uiDriverStandIn{deaf: true}, 0, "the click in a picture: it is not there: the screen's middle is #ff00ff"},
		"no second picture": {&uiDriverStandIn{blind: true, pictures: 1}, settling,
			"the app's window in a picture: it is not there: the screen's middle is #000000; the next picture failed: WebDriverAgentMac answered 500: no picture"},
	} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			server := httptest.NewServer(test.driver)
			defer server.Close()
			err := checkApp(context.Background(), server.URL, "/tmp/Check.app", test.settling)
			if test.fails == "" && err != nil || test.fails != "" && (err == nil || !strings.Contains(err.Error(), test.fails)) {
				t.Fatalf("err = %v", err)
			}
			if !test.driver.closed && !test.driver.deleted.Load() {
				t.Fatal("the app is left open")
			}
		})
	}
}

const uiDriverPortFile = "SYMPHONY_TEST_UI_DRIVER_RUN"

// TestUIDriverProcess is the process the fake launchctl becomes: the runner, on the port the test run gives it.
func TestUIDriverProcess(t *testing.T) {
	path := os.Getenv(uiDriverPortFile)
	if path == "" {
		t.Skip("only as the UI driver's stand-in")
	}
	data, _ := os.ReadFile(path)
	var plan map[string]struct{ EnvironmentVariables map[string]string }
	_ = json.Unmarshal(data, &plan)
	environment := plan["WebDriverAgentRunner"].EnvironmentVariables
	_ = http.ListenAndServe(environment["USE_HOST"]+":"+environment["USE_PORT"], &uiDriverStandIn{})
}

// The whole check, with a stand-in for each of macOS's tools: the app is built, WebDriverAgentMac started as the desktop
// user on a port of its own, and nothing of it left after.
func TestTheDesktopsCheckStartsTheUIDriverAndLeavesNothing(t *testing.T) {
	f, _ := newSetUpFixture(t)
	products := filepath.Join(f.driver.getWebDriverAgentBuildFolder(), "Build", "Products")
	if err := os.MkdirAll(products, 0o755); err != nil {
		t.Fatal(err)
	}
	built := `{"__xctestrun_metadata__":{"FormatVersion":1},"WebDriverAgentRunner":{"TestHostPath":"__TESTROOT__/Debug/R.app","EnvironmentVariables":{"USE_PORT":""}}}`
	if err := os.WriteFile(filepath.Join(products, "a.xctestrun"), []byte(built), 0o644); err != nil {
		t.Fatal(err)
	}
	self, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	tool := func(name, script string) string {
		path := filepath.Join(f.root, "bin", name)
		if err := os.WriteFile(path, []byte("#!/bin/sh\nprintf '%s %s\\n' "+name+" \"$*\" >> '"+f.state+"/argv'\n"+script), 0o755); err != nil {
			t.Fatal(err)
		}
		return path
	}
	tools := &f.driver.Tools
	tools.Stat = tool("stat", "echo "+DesktopUser)
	tools.Swiftc = tool("swiftc", "echo built > \"$2\"")
	tools.Codesign = tool("codesign", "")
	tools.Chown = tool("chown", "")
	tools.Plutil = tool("plutil", `if [ "$4" = - ]; then cat "$5"; else cp "$5" "$4"; cp "$5" '`+f.state+`/run'; fi`)
	tools.Lsof = tool("lsof", "cat '"+f.state+"/pid'")
	// The desktop's own check is swift's; anything else is xcodebuild.
	tools.Launchctl = tool("launchctl", fmt.Sprintf(`case "$*" in *xcodebuild*) ;; *) exit 0 ;; esac
echo $$ > '%[1]s/pid'
%[2]s='%[1]s/run' exec '%[3]s' -test.run='^TestUIDriverProcess$'`, f.state, uiDriverPortFile, self))
	var ended []int
	f.driver.Signal = func(pid int, signal syscall.Signal) error {
		ended = append(ended, pid)
		return syscall.Kill(pid, signal)
	}
	if err := f.driver.checkDesktopTest(context.Background()); err != nil {
		t.Fatalf("%v\n%s", err, f.seen())
	}
	if len(ended) != 1 {
		t.Fatalf("ended %v", ended)
	}
	run, _ := os.ReadFile(filepath.Join(f.state, "run"))
	if !strings.Contains(string(run), products+"/Debug/R.app") {
		t.Fatalf("test run %s", run)
	}
	for _, line := range f.argv() {
		if _, folder, found := strings.Cut(line, "-derivedDataPath "); found {
			if _, err := os.Stat(filepath.Dir(folder)); err == nil {
				t.Fatalf("%s is left", filepath.Dir(folder))
			}
		}
	}

	// One that dies as it starts is said with what it said.
	tools.Launchctl = tool("launchctl", `case "$*" in *xcodebuild*) echo "no Automation Mode"; exit 65 ;; esac`)
	f.set("pid", "")
	if err := f.driver.checkDesktopTest(context.Background()); err == nil || !strings.Contains(err.Error(), "ended as it started: no Automation Mode") {
		t.Fatalf("err = %v", err)
	}
	tools.Stat = tool("stat", "echo root")
	if err := f.driver.checkDesktopTest(context.Background()); err == nil || !strings.Contains(err.Error(), "is not at the desktop") {
		t.Fatalf("err = %v", err)
	}
}

func TestAVMThatTakesTheImagesPasswordFailsItsCheck(t *testing.T) {
	f, _ := newSetUpFixture(t)
	var password func(context.Context) error
	for _, check := range f.driver.VMChecks() {
		if strings.Contains(check.Failing, "password") {
			password = check.Run
		}
	}
	if password(context.Background()) == nil {
		t.Fatal("the image's password works, and the check passes")
	}
	f.set("random", "")
	if err := password(context.Background()); err != nil {
		t.Fatal(err)
	}
}
