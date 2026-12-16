//go:build !windows

package macuser

import (
	"context"
	"io"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/uisession"
)

const leftDark = `{"closed":false,"detail":"the desktop's appearance was not put back to light: it is still dark"}`

// endedPass runs one session of a pass on the desktop, its adapter killed with the connection, and answers
// what the host says of the pass's end.
func endedPass(t *testing.T, f *fixture) string {
	t.Helper()
	connection, reader, status, _ := openSession(t, f, `{"adapter":"macos-appium","tree":"`+adapterTree+`","pass_id":"qa-1","target":{"bundle_id":"dev.app"}}`)
	if !strings.Contains(status, "101") {
		body, _ := io.ReadAll(reader)
		t.Fatalf("%s %s", status, body)
	}
	connection.Close()
	response, err := desktopClient(f).Post("http://agent"+uisession.EndPath, "application/json", strings.NewReader(`{"pass_id":"qa-1"}`))
	if err != nil {
		t.Fatal(err)
	}
	defer response.Body.Close()
	body, _ := io.ReadAll(response.Body)
	return strings.TrimSpace(string(body))
}

func hostWithADesktopAdapter(t *testing.T) (f *fixture, folder string) {
	t.Helper()
	f = newFixture(t)
	if _, err := f.driver.Create(context.Background(), spec(t)); err != nil {
		t.Fatal(err)
	}
	return f, cachedAdapter(t, f)
}

func say(t *testing.T, f *fixture, name, text string) {
	t.Helper()
	path := filepath.Join(f.state, name)
	if err := os.WriteFile(path+".new", []byte(text), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.Rename(path+".new", path); err != nil {
		t.Fatal(err)
	}
}

func TestAPassThatLeftTheDesktopDarkIsNotClosedAndTheDesktopIsHeldUntilItIsPutBack(t *testing.T) {
	f, folder := hostWithADesktopAdapter(t)
	say(t, f, "end-app", leftDark)
	if answer := endedPass(t, f); !strings.Contains(answer, `"closed":false`) || !strings.Contains(answer, "not put back to light: it is still dark") {
		t.Fatalf("the pass's end: %s", answer)
	}
	// As the desktop user, in its session, with the adapter's own environment.
	want := "launchctl asuser 502 /opt/symphony/symphony-agent as-user 502 20 -- " + filepath.Join(folder, "bin", "end-app") + ` {"bundle_id":"dev.app"}`
	if !contains(f.argv(t), want) {
		t.Fatalf("argv %v\nwant %s", f.argv(t), want)
	}
	env, _ := os.ReadFile(filepath.Join(f.state, "end-app-env"))
	if !strings.Contains(string(env), "HOME="+filepath.Join(f.driver.HomeRoot, DesktopUser)+"\n") {
		t.Fatalf("env %s", env)
	}
	if held := f.driver.Desktop.Lock.BlockedBy(); held == nil {
		t.Fatal("the desktop was given back dark")
	}

	// Asked again once it is put back, the pass is closed and the desktop free.
	say(t, f, "end-app", `{"closed":true}`)
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	if unchecked, err := f.driver.sessions().AwaitEnd(ctx, ticket+"/qa-1"); unchecked != "" || err != nil {
		t.Fatalf("%q %v", unchecked, err)
	}
	if held := f.driver.Desktop.Lock.BlockedBy(); held != nil {
		t.Fatal(held)
	}
}

func TestADesktopNoOneCouldLookAtIsSaidUncheckedWithWhy(t *testing.T) {
	for name, test := range map[string]struct {
		given func(t *testing.T, f *fixture, folder string)
		want  string
	}{
		"its adapter fails":     {func(t *testing.T, f *fixture, _ string) { say(t, f, "end-app-fails", "no window server") }, "no window server"},
		"its answer is not one": {func(t *testing.T, f *fixture, _ string) { say(t, f, "end-app", "hm") }, `its adapter answered \"hm\"`},
		"its adapter does not look": {func(t *testing.T, _ *fixture, folder string) {
			if err := os.Remove(filepath.Join(folder, "bin", "end-app")); err != nil {
				t.Fatal(err)
			}
		}, "its adapter cannot look"},
	} {
		t.Run(name, func(t *testing.T) {
			f, folder := hostWithADesktopAdapter(t)
			test.given(t, f, folder)
			answer := endedPass(t, f)
			if !strings.Contains(answer, `"checked":false`) || !strings.Contains(answer, test.want) {
				t.Fatalf("the pass's end: %s", answer)
			}
			if held := f.driver.Desktop.Lock.BlockedBy(); held != nil {
				t.Fatalf("held by what is not known: %v", held)
			}
		})
	}
}

// The agent died, or the Mac restarted, with the desktop dark: the next agent's start puts it back.
func TestTheAgentsStartPutsBackWhatAPassLeftOfTheDesktop(t *testing.T) {
	f, folder := hostWithADesktopAdapter(t)
	looks := func() int {
		looked := 0
		for _, line := range f.argv(t) {
			if strings.Contains(line, "/bin/end-app") {
				looked++
			}
		}
		return looked
	}
	f.driver.SweepDesktop(context.Background())
	if looks() != 0 {
		t.Fatalf("a desktop no adapter drove was looked at: %v", f.argv(t))
	}
	if err := os.WriteFile(f.driver.desktopAdapterFile(), []byte(`{"folder":"`+folder+`","target":{"bundle_id":"dev.app"}}`), 0o600); err != nil {
		t.Fatal(err)
	}
	f.driver.SweepDesktop(context.Background())
	if looks() != 1 {
		t.Fatalf("argv %v", f.argv(t))
	}
	if _, err := os.Stat(f.driver.desktopAdapterFile()); !os.IsNotExist(err) {
		t.Fatalf("an adapter that put the desktop back is asked again: %v", err)
	}
	for kept, want := range map[string]string{"torn": "does not parse", `{"folder":"/tmp/else"}`: "not an adapter in the cache"} {
		if err := os.WriteFile(f.driver.desktopAdapterFile(), []byte(kept), 0o600); err != nil {
			t.Fatal(err)
		}
		if unchecked, err := f.driver.putDesktopBack(context.Background()); err != nil || !strings.Contains(unchecked, want) {
			t.Fatalf("%q %v", unchecked, err)
		}
	}
}
