package selfupdate

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"io"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"testing"
)

func digest(content string) string {
	sum := sha256.Sum256([]byte(content))
	return hex.EncodeToString(sum[:])
}

func serving(content string) Fetch {
	return func(_ context.Context, out io.Writer) error {
		_, err := io.WriteString(out, content)
		return err
	}
}

// program is a running agent's program in a folder of its own.
func program(t *testing.T) string {
	t.Helper()
	path := filepath.Join(t.TempDir(), "symphony-agent")
	if err := os.WriteFile(path, []byte("old build"), 0o755); err != nil {
		t.Fatal(err)
	}
	return path
}

func read(t *testing.T, path string) string {
	t.Helper()
	data, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	return string(data)
}

func exists(path string) bool {
	_, err := os.Stat(path)
	return err == nil
}

func TestTheArchitectureIsNamedAsSymphonyServesTheBinary(t *testing.T) {
	cases := map[[2]string]string{
		{"linux", "amd64"}:   "amd64",
		{"linux", "arm64"}:   "arm64",
		{"windows", "amd64"}: "windows-amd64",
		{"darwin", "arm64"}:  "darwin-arm64",
	}
	for given, want := range cases {
		if got := archOf(given[0], given[1]); got != want {
			t.Fatalf("archOf(%v) = %q, want %q", given, got, want)
		}
	}
	if Arch() != archOf(runtime.GOOS, runtime.GOARCH) {
		t.Fatal("Arch is not this build's")
	}
}

func TestInstallSwapsTheProgramAndKeepsTheOldOneAside(t *testing.T) {
	executable := program(t)
	if err := Install(context.Background(), executable, digest("new build"), serving("new build")); err != nil {
		t.Fatal(err)
	}
	if read(t, executable) != "new build" || read(t, executable+".old") != "old build" {
		t.Fatal("the program was not swapped")
	}
	info, err := os.Stat(executable)
	if err != nil {
		t.Fatal(err)
	}
	if runtime.GOOS != "windows" && info.Mode().Perm()&0o111 == 0 {
		t.Fatalf("the new build does not run: %v", info.Mode())
	}
	if exists(executable + ".new") {
		t.Fatal("the download was left behind")
	}
	var recorded trial
	if err := json.Unmarshal([]byte(read(t, executable+".update")), &recorded); err != nil || recorded != (trial{Previous: executable + ".old"}) {
		t.Fatalf("trial = %+v, %v", recorded, err)
	}
}

func TestADownloadWhoseDigestIsNotTheOneSentIsRefused(t *testing.T) {
	executable := program(t)
	err := Install(context.Background(), executable, digest("new build"), serving("something else"))
	if !errors.Is(err, ErrDigestMismatch) {
		t.Fatalf("err = %v", err)
	}
	if read(t, executable) != "old build" || exists(executable+".new") || exists(executable+".old") || exists(executable+".update") {
		t.Fatal("a refused download changed the program")
	}
}

func TestADownloadThatFailsLeavesTheProgram(t *testing.T) {
	executable := program(t)
	err := Install(context.Background(), executable, digest("new build"), func(context.Context, io.Writer) error { return errors.New("503") })
	if err == nil || !strings.Contains(err.Error(), "downloading the new build: 503") {
		t.Fatalf("err = %v", err)
	}
	if read(t, executable) != "old build" || exists(executable+".new") {
		t.Fatal("a failed download changed the program")
	}
}

func TestAFolderItCannotWriteToRefusesTheUpdate(t *testing.T) {
	executable := filepath.Join(t.TempDir(), "missing", "symphony-agent")
	if err := Install(context.Background(), executable, digest("x"), serving("x")); err == nil || !strings.Contains(err.Error(), "the new build's file") {
		t.Fatalf("err = %v", err)
	}
}

func TestAProgramThatCannotBeMovedAsideIsLeft(t *testing.T) {
	// No program at the path: the rename aside fails after the download.
	executable := filepath.Join(t.TempDir(), "symphony-agent")
	err := Install(context.Background(), executable, digest("new build"), serving("new build"))
	if err == nil || !strings.Contains(err.Error(), "moving the running program aside") || exists(executable+".new") {
		t.Fatalf("err = %v", err)
	}
}

func TestAnOldProgramThatCannotBeRemovedIsMovedAsideUnderANameOfItsOwn(t *testing.T) {
	executable := program(t)
	// A folder named .old cannot be removed while it holds a file: as a Windows program still running.
	if err := os.MkdirAll(filepath.Join(executable+".old", "held"), 0o755); err != nil {
		t.Fatal(err)
	}
	aside := asidePath(executable)
	if aside == executable+".old" || !strings.HasSuffix(aside, ".old") {
		t.Fatalf("aside = %q", aside)
	}
}

func TestANewBuildThatReportsIsCommitted(t *testing.T) {
	executable := program(t)
	if err := Install(context.Background(), executable, digest("new build"), serving("new build")); err != nil {
		t.Fatal(err)
	}
	if start, err := Settle(executable); start != Trial || err != nil {
		t.Fatalf("Settle = %v, %v", start, err)
	}
	if err := Commit(executable); err != nil {
		t.Fatal(err)
	}
	if exists(executable+".update") || exists(executable+".old") || read(t, executable) != "new build" {
		t.Fatal("the commit left the trial")
	}
	if start, err := Settle(executable); start != Usual || err != nil {
		t.Fatalf("Settle after the commit = %v, %v", start, err)
	}
	if err := Commit(executable); err != nil {
		t.Fatalf("a commit with no trial: %v", err)
	}
}

func TestANewBuildThatNeverReportsIsRolledBack(t *testing.T) {
	executable := program(t)
	if err := Install(context.Background(), executable, digest("new build"), serving("new build")); err != nil {
		t.Fatal(err)
	}
	for i := 0; i < MaxStarts; i++ {
		if start, err := Settle(executable); start != Trial || err != nil {
			t.Fatalf("start %d: %v, %v", i+1, start, err)
		}
	}
	start, err := Settle(executable)
	if start != RolledBack || err != nil {
		t.Fatalf("Settle = %v, %v", start, err)
	}
	if read(t, executable) != "old build" || read(t, executable+".failed") != "new build" || exists(executable+".update") {
		t.Fatal("the old program is not back")
	}
}

func TestARollbackWithTheOldProgramGoneKeepsTheNewBuild(t *testing.T) {
	executable := program(t)
	if err := writeTrial(executable, trial{Previous: executable + ".gone", Starts: MaxStarts}); err != nil {
		t.Fatal(err)
	}
	start, err := Settle(executable)
	if start != Trial || err == nil || !strings.Contains(err.Error(), "putting the old program back") {
		t.Fatalf("Settle = %v, %v", start, err)
	}
	if read(t, executable) != "old build" {
		t.Fatal("the running build was lost")
	}
}

func TestARollbackThatCannotMoveTheFailingBuildKeepsIt(t *testing.T) {
	executable := filepath.Join(t.TempDir(), "symphony-agent")
	if err := writeTrial(executable, trial{Previous: executable + ".old", Starts: MaxStarts}); err != nil {
		t.Fatal(err)
	}
	if start, err := Settle(executable); start != Trial || err == nil || !strings.Contains(err.Error(), "moving the failing build aside") {
		t.Fatalf("Settle = %v, %v", start, err)
	}
}

func TestAnUnreadableTrialIsRemoved(t *testing.T) {
	executable := program(t)
	if err := os.WriteFile(executable+".update", []byte("{"), 0o600); err != nil {
		t.Fatal(err)
	}
	if start, err := Settle(executable); start != Usual || err == nil {
		t.Fatalf("Settle = %v, %v", start, err)
	}
	if exists(executable + ".update") {
		t.Fatal("the unreadable trial stayed")
	}
}

func TestATrialThatCannotBeCountedSaysSo(t *testing.T) {
	executable := program(t)
	// A folder in the trial file's place reads as an error that is not a missing file.
	if err := os.Mkdir(executable+".update", 0o755); err != nil {
		t.Fatal(err)
	}
	if err := Commit(executable); err == nil {
		t.Fatal("a commit of an unreadable trial said nothing")
	}
}

func TestATrialRecordThatCannotBeWrittenPutsTheOldProgramBack(t *testing.T) {
	executable := program(t)
	if err := os.Mkdir(executable+".update", 0o755); err != nil {
		t.Fatal(err)
	}
	err := Install(context.Background(), executable, digest("new build"), serving("new build"))
	if err == nil || !strings.Contains(err.Error(), "recording the update") {
		t.Fatalf("err = %v", err)
	}
	if read(t, executable) != "old build" {
		t.Fatal("the old program is not back")
	}
}
