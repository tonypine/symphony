//go:build !windows

package macuser

import (
	"bytes"
	"context"
	"encoding/hex"
	"encoding/json"
	"log"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"

	"github.com/tonypine/symphony/host_agent/internal/desktop"
)

// tccSchema is the system TCC database's access table, the columns a grant writes and its key.
const tccSchema = `CREATE TABLE access (service TEXT NOT NULL, client TEXT NOT NULL, client_type INTEGER NOT NULL,
auth_value INTEGER NOT NULL, auth_reason INTEGER NOT NULL, auth_version INTEGER NOT NULL, csreq BLOB, policy_id INTEGER,
indirect_object_identifier_type INTEGER, indirect_object_identifier TEXT NOT NULL DEFAULT 'UNUSED', indirect_object_code_identity BLOB,
flags INTEGER, last_modified INTEGER NOT NULL DEFAULT (CAST(strftime('%s','now') AS INTEGER)),
PRIMARY KEY (service, client, client_type, indirect_object_identifier))`

func newTCC(t *testing.T, f *fixture) {
	t.Helper()
	if out, err := exec.Command("/usr/bin/sqlite3", f.driver.TCCDatabase, tccSchema).CombinedOutput(); err != nil {
		t.Fatalf("%v %s", err, out)
	}
}

func tccRows(t *testing.T, f *fixture) string {
	t.Helper()
	out, err := exec.Command("/usr/bin/sqlite3", f.driver.TCCDatabase,
		"SELECT service, client, client_type, auth_value, hex(csreq) FROM access ORDER BY service, client").CombinedOutput()
	if err != nil {
		t.Fatalf("%v %s", err, out)
	}
	return strings.TrimSpace(string(out))
}

// The requirement is the one csreq compiles from `identifier "<id>"`, whatever the identifier's length.
func TestTheIdentifierRequirementIsCsreqs(t *testing.T) {
	if _, err := os.Stat("/usr/bin/csreq"); err != nil {
		t.Skip("no csreq")
	}
	for _, id := range []string{"com.tonypine.symphony.SymphonyWindowTests.xctrunner", "a.xctrunner", "ab.xctrunner", "abc.xctrunner", "abcd.xctrunner"} {
		file := filepath.Join(t.TempDir(), "r")
		command := exec.Command("/usr/bin/csreq", "-r-", "-b", file)
		command.Stdin = strings.NewReader(`identifier "` + id + `"` + "\n")
		if out, err := command.CombinedOutput(); err != nil {
			t.Fatalf("%v %s", err, out)
		}
		want, _ := os.ReadFile(file)
		if got := identifierRequirement(id); !bytes.Equal(got, want) {
			t.Fatalf("%s: %x\nwant %x", id, got, want)
		}
	}
}

// Only accessibility and screen-capture are a desktop job's grants.
func TestADesktopJobsGrantsAreAccessibilityAndScreenCaptureOnly(t *testing.T) {
	services, err := tccGrantServices([]string{"screen-capture", "accessibility", "accessibility"})
	if err != nil || strings.Join(services, " ") != "kTCCServiceAccessibility kTCCServiceScreenCapture" {
		t.Fatalf("%v %v", services, err)
	}
	if _, err := tccGrantServices([]string{"full-disk"}); err == nil ||
		err.Error() != `the desktop job asks for the grant "full-disk", which is none a desktop job gets (accessibility, screen-capture)` {
		t.Fatal(err)
	}
}

// A grant is written for the runner by identifier, and taken back after; one the database already
// held (provisioning's) is kept, and never taken back. Each is logged with its runner.
func TestGrantsAreWrittenForTheRunnerAndTakenBackKeepingProvisionings(t *testing.T) {
	f := newFixture(t)
	newTCC(t, f)
	var logged bytes.Buffer
	f.driver.Log = log.New(&logged, "", 0)
	provisioned := "INSERT INTO access (service, client, client_type, auth_value, auth_reason, auth_version, csreq, flags) " +
		"VALUES ('kTCCServiceAccessibility', 'b.xctrunner', 0, 2, 4, 1, X'00', 0)"
	if out, err := exec.Command("/usr/bin/sqlite3", f.driver.TCCDatabase, provisioned).CombinedOutput(); err != nil {
		t.Fatalf("%v %s", err, out)
	}
	revoke, err := f.driver.grantTCC(context.Background(), "symphony-run-X", []string{"kTCCServiceAccessibility", "kTCCServiceScreenCapture"}, []string{"a.xctrunner", "b.xctrunner"})
	if err != nil {
		t.Fatal(err)
	}
	csreq := strings.ToUpper(hex.EncodeToString(identifierRequirement("a.xctrunner")))
	csreqB := strings.ToUpper(hex.EncodeToString(identifierRequirement("b.xctrunner")))
	want := "kTCCServiceAccessibility|a.xctrunner|0|2|" + csreq + "\nkTCCServiceAccessibility|b.xctrunner|0|2|00\n" +
		"kTCCServiceScreenCapture|a.xctrunner|0|2|" + csreq + "\nkTCCServiceScreenCapture|b.xctrunner|0|2|" + csreqB
	if got := tccRows(t, f); got != want {
		t.Fatalf("%s\nwant\n%s", got, want)
	}
	revoke()
	if got := tccRows(t, f); got != "kTCCServiceAccessibility|b.xctrunner|0|2|00" {
		t.Fatalf("after: %s", got)
	}
	for _, line := range []string{
		"sandbox symphony-run-X: TCC: granted kTCCServiceAccessibility to a.xctrunner (identifier requirement) for its desktop job's tests",
		"sandbox symphony-run-X: TCC: b.xctrunner already holds kTCCServiceAccessibility (kept, never taken back)",
		"sandbox symphony-run-X: TCC: took back kTCCServiceScreenCapture from b.xctrunner after its desktop job's tests",
	} {
		if !strings.Contains(logged.String(), line+"\n") {
			t.Fatalf("no %q in\n%s", line, logged.String())
		}
	}
	// No identifier but a runner's is written, and a database that cannot be written says so.
	if _, err := f.driver.grantTCC(context.Background(), "X", []string{"kTCCServiceAccessibility"}, []string{"com.apple.Terminal"}); err == nil {
		t.Fatal("an app's identifier was granted")
	}
	f.driver.TCCDatabase = filepath.Join(f.state, "none", "TCC.db")
	if _, err := f.driver.grantTCC(context.Background(), "X", []string{"kTCCServiceAccessibility"}, []string{"a.xctrunner"}); err == nil {
		t.Fatal("granted without a database")
	}
}

// The host offers tcc-grants only while it can write the TCC database.
func TestTheHostOffersTCCGrantsWhileItsTCCDatabaseIsWritable(t *testing.T) {
	f := newFixture(t)
	if _, offered := f.driver.Capabilities()[CapabilityTCCGrants]; offered {
		t.Fatal("offered with no database")
	}
	newTCC(t, f)
	if f.driver.Capabilities()[CapabilityTCCGrants] != "true" {
		t.Fatal("not offered with a writable database")
	}
	_ = os.Chmod(f.driver.TCCDatabase, 0o444)
	if os.Geteuid() != 0 {
		if _, offered := f.driver.Capabilities()[CapabilityTCCGrants]; offered {
			t.Fatal("offered with a read-only database")
		}
	}
}

// A desktop job that asks for grants gives them to the runner its build made, once it holds the
// lock and its home is open, and takes them back before the home closes; a host that cannot write
// the TCC database, an unknown grant, or a runner whose identifier is not a runner's refuses or
// fails the job.
func TestADesktopJobGrantsItsRunnerWhileItsTestsRun(t *testing.T) {
	if _, err := os.Stat("/usr/bin/plutil"); err != nil {
		t.Skip("plutil, which reads the runner's identifier, is macOS's")
	}
	f := newFixture(t)
	if _, err := f.driver.Create(context.Background(), spec(t)); err != nil {
		t.Fatal(err)
	}
	home := resolve(filepath.Join(f.driver.HomeRoot, user))
	macos := filepath.Join(home, "repo", "macos")
	if err := os.MkdirAll(filepath.Join(macos, "UITests", "W.xcodeproj"), 0o700); err != nil {
		t.Fatal(err)
	}
	request := desktop.Request{Argv: []string{"xcodebuild", "test", "-project", "UITests/W.xcodeproj", "-scheme", "W"}, Cwd: macos, Timeout: 60,
		Grants: []string{"accessibility", "screen-capture"}}
	if _, err := f.driver.prepareDesktopJob(ticket)(request); err == nil || !strings.Contains(err.Error(), "this host cannot grant them") {
		t.Fatalf("no database: %v", err)
	}
	newTCC(t, f)
	bad := request
	bad.Grants = []string{"camera"}
	if _, err := f.driver.prepareDesktopJob(ticket)(bad); err == nil {
		t.Fatal("an unknown grant was taken")
	}
	var logged bytes.Buffer
	f.driver.Log = log.New(&logged, "", 0)
	job, err := f.driver.prepareDesktopJob(ticket)(request)
	if err != nil {
		t.Fatal(err)
	}
	// The TCC rows the tests ran with.
	during := ""
	open := job.Open
	job.Open = func() (func(), error) {
		closer, err := open()
		during = tccRows(t, f)
		return closer, err
	}
	f.resetArgv()
	result, err := f.driver.Desktop.Run(context.Background(), job)
	if err != nil || result.Status != 0 {
		t.Fatalf("%+v %v", result, err)
	}
	if !strings.Contains(during, "kTCCServiceAccessibility|com.example.W.xctrunner|0|2|") || !strings.Contains(during, "kTCCServiceScreenCapture|com.example.W.xctrunner|0|2|") {
		t.Fatalf("during the tests: %s", during)
	}
	if got := tccRows(t, f); got != "" {
		t.Fatalf("after the tests: %s", got)
	}
	var order []string
	for _, line := range f.argv(t) {
		switch {
		case strings.HasPrefix(line, "chmod +a "+f.driver.desktopOpen()):
			order = append(order, "open")
		case strings.HasPrefix(line, "chmod -a "+f.driver.desktopOpen()):
			order = append(order, "close")
		case strings.HasPrefix(line, "launchctl asuser") && strings.Contains(line, " build-for-testing "):
			order = append(order, "build")
		case strings.HasPrefix(line, "launchctl asuser"):
			order = append(order, "tests")
		}
	}
	if strings.Join(order, " ") != "build open tests close" {
		t.Fatalf("%v", order)
	}
	if !strings.Contains(logged.String(), "granted kTCCServiceAccessibility to com.example.W.xctrunner") ||
		!strings.Contains(logged.String(), "took back kTCCServiceScreenCapture from com.example.W.xctrunner") {
		t.Fatalf("log:\n%s", logged.String())
	}

	// A build whose runner is named like an app's: the job fails, nothing is granted.
	_ = os.WriteFile(filepath.Join(f.state, "runner-id"), []byte("com.apple.Terminal\n"), 0o644)
	job, err = f.driver.prepareDesktopJob(ticket)(request)
	if err != nil {
		t.Fatal(err)
	}
	result, err = f.driver.Desktop.Run(context.Background(), job)
	if err != nil || result.Status != 1 || !strings.Contains(result.Output, "is not a UI test runner's") || tccRows(t, f) != "" {
		t.Fatalf("%+v %v %s", result, err, tccRows(t, f))
	}
}

// The runner sends its grants on the socket as "grants".
func TestADesktopRequestCarriesItsGrants(t *testing.T) {
	var request desktop.Request
	if err := json.Unmarshal([]byte(`{"argv":["xcodebuild"],"cwd":"/x","timeout":1,"grants":["accessibility"]}`), &request); err != nil ||
		strings.Join(request.Grants, ",") != "accessibility" {
		t.Fatalf("%+v %v", request, err)
	}
}
