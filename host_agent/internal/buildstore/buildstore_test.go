//go:build unix

package buildstore

import (
	"bytes"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync"
	"syscall"
	"testing"
	"time"
)

// checkout is a git repository with one source, and a store beside it. Its build adds a line to runs each time it runs and
// writes dist/app from the source.
type checkout struct {
	t     *testing.T
	root  string
	said  *bytes.Buffer
	store Store
}

const buildScript = `echo ran >> "$RUNS"; mkdir -p dist cache; cat src/main.txt > dist/app; ln -s app dist/link; chmod 755 dist/app; echo made >> cache/objects`

func newCheckout(t *testing.T) *checkout {
	t.Helper()
	for _, name := range []string{"GITHUB_HEAD_REF", "GITHUB_REF_NAME", "GITHUB_BASE_REF"} {
		t.Setenv(name, "")
	}
	base, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	c := &checkout{t: t, root: filepath.Join(base, "repo"), said: &bytes.Buffer{}}
	t.Setenv("RUNS", filepath.Join(base, "runs"))
	c.store = Store{
		Dir: filepath.Join(base, "store"), Stdout: &bytes.Buffer{}, Stderr: c.said, Now: time.Now,
		Tools:     func(string) []string { return []string{"tool 1"} },
		FreeBytes: func(string) (uint64, error) { return 100 << 30, nil },
	}
	c.write("src/main.txt", "one")
	c.write("docs/readme.txt", "docs")
	c.write(".gitignore", "ignored\ncache\n")
	c.git("init", "-q", "-b", "main")
	c.commit()
	return c
}

func (c *checkout) git(arguments ...string) {
	c.t.Helper()
	command := exec.Command("git", append([]string{"-c", "user.name=t", "-c", "user.email=t@example.com"}, arguments...)...)
	command.Dir = c.root
	if output, err := command.CombinedOutput(); err != nil {
		c.t.Fatalf("git %v: %s", arguments, output)
	}
}

func (c *checkout) commit() { c.git("add", "-A"); c.git("commit", "-q", "-m", "c") }

func (c *checkout) write(path, contents string) {
	c.t.Helper()
	path = filepath.Join(c.root, path)
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		c.t.Fatal(err)
	}
	if err := os.WriteFile(path, []byte(contents), 0o644); err != nil {
		c.t.Fatal(err)
	}
}

func (c *checkout) read(path string) string {
	contents, _ := os.ReadFile(filepath.Join(c.root, path))
	return string(contents)
}

func (c *checkout) build() Build {
	return Build{Dir: c.root, Command: []string{"sh", "-c", buildScript}, Artifacts: []string{"dist"}}
}

func (c *checkout) runs() int {
	contents, _ := os.ReadFile(os.Getenv("RUNS"))
	return strings.Count(string(contents), "ran\n")
}

// expect runs build, and fails unless it exits 0 and the command has then run runs times in all.
func (c *checkout) expect(build Build, runs int) {
	c.t.Helper()
	if status := c.store.Run(build); status != 0 {
		c.t.Fatalf("exit %d: %s", status, c.said)
	}
	if got := c.runs(); got != runs {
		c.t.Fatalf("the command ran %d times, want %d: %s", got, runs, c.said)
	}
}

func TestABuildOfTheSameSourcesIsPutBack(t *testing.T) {
	c := newCheckout(t)
	c.expect(c.build(), 1)
	os.RemoveAll(filepath.Join(c.root, "dist"))
	c.expect(c.build(), 1)
	if c.read("dist/app") != "one" {
		t.Fatalf("dist/app: %q", c.read("dist/app"))
	}
	if target, _ := os.Readlink(filepath.Join(c.root, "dist/link")); target != "app" {
		t.Fatalf("dist/link: %q", target)
	}
	if facts, err := os.Stat(filepath.Join(c.root, "dist/app")); err != nil || facts.Mode().Perm() != 0o755 {
		t.Fatalf("dist/app: %v %v", facts, err)
	}
	if status, err := gitOutput(c.root, nil, "diff", "--cached", "--name-only"); err != nil || status != "" {
		t.Fatalf("the repository's own index changed: %q %v", status, err)
	}
}

func TestAnUncommittedChangeIsAnotherBuildAndItsCommitIsNot(t *testing.T) {
	c := newCheckout(t)
	c.expect(c.build(), 1)
	c.write("src/main.txt", "two")
	c.expect(c.build(), 2)
	c.git("add", "src")
	c.git("commit", "-q", "-m", "two")
	c.expect(c.build(), 2)
	c.write("src/new.txt", "untracked")
	c.expect(c.build(), 3)
	c.write("ignored", "no source")
	c.expect(c.build(), 3)
	c.write("src/main.txt", "one")
	os.Remove(filepath.Join(c.root, "src/new.txt"))
	c.expect(c.build(), 3)
	if c.read("dist/app") != "one" {
		t.Fatalf("dist/app: %q", c.read("dist/app"))
	}
}

func TestAChangeOfTheSameLengthInTheSameSecondIsAnotherBuild(t *testing.T) {
	c := newCheckout(t)
	source, second := filepath.Join(c.root, "src/main.txt"), time.Now().Truncate(time.Second)
	index := filepath.Join(c.root, ".git/index")
	os.Chtimes(source, second, second)
	c.git("add", "-A")
	os.Chtimes(index, second, second)
	before, err := c.store.keyOf(c.build())
	if err != nil {
		t.Fatal(err)
	}
	c.write("src/main.txt", "two")
	os.Chtimes(source, second, second)
	os.Chtimes(index, second, second)
	after, err := c.store.keyOf(c.build())
	if err != nil || after.hash == before.hash {
		t.Fatalf("the same key for another source (%v)", err)
	}
}

func TestInputsNarrowTheKey(t *testing.T) {
	c := newCheckout(t)
	build := c.build()
	build.Inputs = []string{"src", "missing"}
	c.expect(build, 1)
	c.write("docs/readme.txt", "changed")
	c.expect(build, 1)
	c.write("missing/file", "now there")
	c.expect(build, 2)
	c.write("src/main.txt", "two")
	c.expect(build, 3)
}

func TestWhatElseMakesAnotherBuild(t *testing.T) {
	c := newCheckout(t)
	t.Setenv("MODE", "debug")
	build := c.build()
	build.Env = []string{"MODE"}
	c.expect(build, 1)
	t.Setenv("MODE", "release")
	c.expect(build, 2)
	os.Unsetenv("MODE")
	c.expect(build, 3)
	c.store.Tools = func(string) []string { return []string{"tool 2"} }
	c.expect(build, 4)
	build.Command = append([]string{}, "sh", "-c", buildScript+"; true")
	c.expect(build, 5)
}

func TestAFailedBuildIsNotKeptAndItsStatusIsTheCommands(t *testing.T) {
	c := newCheckout(t)
	build := c.build()
	build.Command = []string{"sh", "-c", buildScript + "; exit 3"}
	for round := 1; round <= 2; round++ {
		if status := c.store.Run(build); status != 3 || c.runs() != round {
			t.Fatalf("status %d, %d runs", status, c.runs())
		}
	}
	build.Command = []string{"sh", "-c", "kill -TERM $$"}
	if status := c.store.Run(build); status != 128+int(syscall.SIGTERM) {
		t.Fatalf("status %d", status)
	}
	build.Command = []string{"no-such-program"}
	if status := c.store.Run(build); status != 127 {
		t.Fatalf("status %d", status)
	}
}

func TestABuildThatLeavesNoArtifactOrChangesItsSourcesIsNotKept(t *testing.T) {
	c := newCheckout(t)
	build := c.build()
	c.write("dist/app", "an earlier build's")
	build.Command = []string{"sh", "-c", `echo ran >> "$RUNS"`}
	c.expect(build, 1)
	c.expect(build, 2)
	if !strings.Contains(c.said.String(), "the command left no dist") {
		t.Fatalf("said %s", c.said)
	}
	build.Command = []string{"sh", "-c", buildScript + `; echo x >> src/main.txt`}
	c.expect(build, 3)
	if !strings.Contains(c.said.String(), "the sources changed while it was built") {
		t.Fatalf("said %s", c.said)
	}
}

func TestOutsideAGitRepositoryTheCommandRunsPlainly(t *testing.T) {
	c := newCheckout(t)
	build := c.build()
	build.Dir = t.TempDir()
	build.Command = []string{"sh", "-c", `echo ran >> "$RUNS"`}
	c.expect(build, 1)
	if !strings.Contains(c.said.String(), "is in no git repository") {
		t.Fatalf("said %s", c.said)
	}
}

func TestASubmoduleWithChangesOfItsOwnIsNotKept(t *testing.T) {
	c := newCheckout(t)
	library := newCheckout(t)
	c.git("-c", "protocol.file.allow=always", "submodule", "add", "-q", library.root, "library")
	c.commit()
	runs := library.runs()
	c.expect(c.build(), runs+1)
	c.expect(c.build(), runs+1)
	c.write("library/src/main.txt", "changed")
	c.expect(c.build(), runs+2)
	c.expect(c.build(), runs+3)
}

func TestTwoJobsAskingForOneBuildMakeItOnce(t *testing.T) {
	c := newCheckout(t)
	other := filepath.Join(filepath.Dir(c.root), "other")
	if output, err := exec.Command("git", "clone", "-q", c.root, other).CombinedOutput(); err != nil {
		t.Fatalf("%s", output)
	}
	var jobs sync.WaitGroup
	for _, dir := range []string{c.root, other} {
		jobs.Add(1)
		go func() {
			defer jobs.Done()
			build := c.build()
			build.Dir, build.Command = dir, []string{"sh", "-c", "sleep 0.5; " + buildScript}
			store := c.store
			store.Stderr = &bytes.Buffer{}
			if status := store.Run(build); status != 0 {
				t.Errorf("exit %d", status)
			}
		}()
	}
	jobs.Wait()
	if c.runs() != 1 {
		t.Fatalf("the command ran %d times", c.runs())
	}
	if contents, _ := os.ReadFile(filepath.Join(other, "dist/app")); string(contents) != "one" || c.read("dist/app") != "one" {
		t.Fatalf("dist/app: %q and %q", contents, c.read("dist/app"))
	}
}

func TestKeptFoldersFollowTheBranchAndACleanBuildHasNone(t *testing.T) {
	c := newCheckout(t)
	c.store.KeptDir = filepath.Join(filepath.Dir(c.root), "kept")
	build := c.build()
	build.Kept = []string{"cache"}
	fresh := func() { os.RemoveAll(filepath.Join(c.root, "cache")); os.RemoveAll(filepath.Join(c.root, "dist")) }

	c.expect(build, 1)
	fresh()
	c.git("checkout", "-q", "-b", "feature")
	c.write("src/main.txt", "feature")
	c.expect(build, 2)
	if c.read("cache/objects") != "made\nmade\n" {
		t.Fatalf("a branch's first build did not start from main's: %q", c.read("cache/objects"))
	}
	fresh()
	c.write("src/main.txt", "feature 2")
	c.expect(build, 3)
	if c.read("cache/objects") != "made\nmade\nmade\n" {
		t.Fatalf("a branch's next build did not start from its own: %q", c.read("cache/objects"))
	}
	source := filepath.Join(c.root, "docs/readme.txt")
	before, _ := os.Stat(source)
	now := time.Now()
	os.Chtimes(source, now, now)
	c.write("src/main.txt", "feature 3")
	c.expect(build, 4)
	if after, _ := os.Stat(source); !after.ModTime().Equal(before.ModTime()) {
		t.Fatalf("a source of the same content has another time: %v, then %v", before.ModTime(), after.ModTime())
	}

	build.Clean = true
	c.expect(build, 5)
	if c.read("cache/objects") != "made\n" {
		t.Fatalf("a clean build started from what was kept: %q", c.read("cache/objects"))
	}
	c.expect(build, 5)
	// Another clean build of the same sources goes on from it, one of other sources starts from nothing.
	t.Setenv("NUMBER", "2")
	build.Env = []string{"NUMBER"}
	c.expect(build, 6)
	if c.read("cache/objects") != "made\nmade\n" {
		t.Fatalf("a second clean build of the same sources did not go on from the first: %q", c.read("cache/objects"))
	}
	c.write("src/main.txt", "feature 4")
	c.expect(build, 7)
	if c.read("cache/objects") != "made\n" {
		t.Fatalf("a clean build of other sources went on from the last: %q", c.read("cache/objects"))
	}
	// A build that is not clean leaves none that is.
	build.Clean = false
	t.Setenv("NUMBER", "3")
	c.expect(build, 8)
	build.Clean = true
	t.Setenv("NUMBER", "4")
	c.expect(build, 9)
	if c.read("cache/objects") != "made\n" {
		t.Fatalf("a clean build went on from one that was not: %q", c.read("cache/objects"))
	}
}

func TestACommandThatLeavesNothingRunsEachTimeOnWhatItsCompilerKeeps(t *testing.T) {
	c := newCheckout(t)
	c.store.KeptDir = filepath.Join(filepath.Dir(c.root), "kept")
	tests := func(end string) Build {
		return Build{Dir: c.root, Kept: []string{"cache"}, Command: []string{"sh", "-c", `echo ran >> "$RUNS"; mkdir -p cache; echo made >> cache/objects; ` + end}}
	}
	c.expect(tests("true"), 1)
	c.expect(tests("true"), 2)
	if _, err := os.Stat(c.store.Dir); !os.IsNotExist(err) {
		t.Fatalf("it is filed as a build: %v", err)
	}
	// Tests that fail were compiled all the same; the next job, on a fresh checkout, goes on from it.
	if status := c.store.Run(tests("exit 3")); status != 3 {
		t.Fatalf("exit %d", status)
	}
	os.RemoveAll(filepath.Join(c.root, "cache"))
	c.expect(tests("true"), 4)
	if made := strings.Count(c.read("cache/objects"), "made"); made != 4 {
		t.Fatalf("compiled on %d earlier runs, want 3", made-1)
	}
	// One that was killed may have stopped in a write: what the run before it left is kept.
	if status := c.store.Run(tests("kill -9 $$")); status != 137 {
		t.Fatalf("exit %d", status)
	}
	os.RemoveAll(filepath.Join(c.root, "cache"))
	c.expect(tests("true"), 6)
	if made := strings.Count(c.read("cache/objects"), "made"); made != 5 {
		t.Fatalf("compiled on %d earlier runs, want 4", made-1)
	}
}

func TestACleanBuildServesAnyJobAndAnotherServesNoCleanOne(t *testing.T) {
	c := newCheckout(t)
	build := c.build()
	c.expect(build, 1)
	build.Clean = true
	c.expect(build, 2)
	build.Clean = false
	c.expect(build, 2)
}

func TestPruneDropsTheUnusedAndUnderTheFloorTheLeastRecent(t *testing.T) {
	c := newCheckout(t)
	start := time.Now()
	sources := []string{"oldest", "older", "newest"}
	entries := []string{}
	for index, source := range sources {
		c.write("src/main.txt", source)
		c.expect(c.build(), index+1)
		key, err := c.store.keyOf(c.build())
		if err != nil {
			t.Fatal(err)
		}
		entry := c.store.entry(key)
		used := start.Add(time.Duration(index-3) * time.Hour)
		os.Chtimes(entry, used, used)
		entries = append(entries, entry)
	}
	left := func() string {
		found := []string{}
		for index, entry := range entries {
			if _, err := os.Stat(entry); err == nil {
				found = append(found, sources[index])
			}
		}
		return strings.Join(found, " ")
	}
	free := []uint64{0, 0, 100 << 30}
	c.store.FreeBytes = func(string) (uint64, error) {
		now := free[0]
		free = free[1:]
		return now, nil
	}
	lock, held := tryAcquire(entries[0][:len(entries[0])-32]+"."+filepath.Base(entries[0])+".lock", syscall.LOCK_SH)
	if !held {
		t.Fatal("the lock is held")
	}
	c.store.prune()
	if left() != "oldest newest" {
		t.Fatalf("left %s: one being taken stays, and the next goes", left())
	}
	lock.release()
	c.store.Now = func() time.Time { return start.Add(unusedAfter + time.Hour) }
	c.store.FreeBytes = func(string) (uint64, error) { return 100 << 30, nil }
	c.store.prune()
	if left() != "" {
		t.Fatalf("left %s", left())
	}
}

func TestAFolderOfSourcesOrOneOutsideIsNeverCleared(t *testing.T) {
	c := newCheckout(t)
	c.write("src/main.txt", "uncommitted work")
	outside := filepath.Join(filepath.Dir(c.root), "outside")
	os.MkdirAll(filepath.Join(outside, "data"), 0o755)
	if err := os.Symlink(outside, filepath.Join(c.root, "link")); err != nil {
		t.Fatal(err)
	}
	for index, wrong := range []Build{{Artifacts: []string{"src"}}, {Artifacts: []string{"dist"}, Kept: []string{"src"}, Clean: true}, {Artifacts: []string{"link/data"}}} {
		wrong.Dir, wrong.Command = c.root, []string{"sh", "-c", `echo ran >> "$RUNS"`}
		c.expect(wrong, index+1)
		if c.read("src/main.txt") != "uncommitted work" {
			t.Fatal("the uncommitted work is gone")
		}
		if _, err := os.Stat(filepath.Join(outside, "data")); err != nil {
			t.Fatal(err)
		}
	}
	if said := c.said.String(); strings.Count(said, "src holds files the repository tracks") != 2 || !strings.Contains(said, "outside the repository") {
		t.Fatalf("why is not said: %s", said)
	}
}

func TestAFullDiskGetsRoomBeforeTheBuildAndIsNamedWhenNoneIsLeft(t *testing.T) {
	c := newCheckout(t)
	c.expect(c.build(), 1)
	c.write("src/main.txt", "two")
	// The disk has room once the first build is gone, which the command reads for itself.
	builds := func() int { found, _ := filepath.Glob(filepath.Join(c.store.Dir, "*", recordName)); return len(found) }
	c.store.FreeBytes = func(string) (uint64, error) {
		if builds() > 0 {
			return 0, nil
		}
		return 3 << 30, nil
	}
	build := c.build()
	build.Command = []string{"sh", "-c", `ls "` + c.store.Dir + `"/*/` + recordName + ` 2>/dev/null && exit 9; ` + buildScript}
	c.expect(build, 2)
	if !strings.Contains(c.said.String(), "the disk has 3 GB free") {
		t.Fatalf("the disk is not named: %s", c.said)
	}
}

func TestTheCommandsArguments(t *testing.T) {
	c := newCheckout(t)
	before, err := os.Getwd()
	if err != nil {
		t.Fatal(err)
	}
	if err := os.Chdir(c.root); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { os.Chdir(before) })
	t.Setenv(StoreVariable, filepath.Join(filepath.Dir(c.root), "store"))
	// Its versions of tools are the machine's own, which stay the same within the test.
	if one, other := ToolVersions(c.root), ToolVersions(c.root); strings.Join(one, "\n") != strings.Join(other, "\n") {
		t.Fatalf("the tools' versions differ between two reads:\n%q\n%q", one, other)
	}
	arguments := []string{"--artifact", "dist", "--input", "src", "--env", "MODE", "--keep", "cache", "--", "sh", "-c", buildScript}
	for range 2 {
		var said bytes.Buffer
		if status := Main(arguments, nil, &said, &said); status != 0 {
			t.Fatalf("exit %d: %s", status, said.String())
		}
	}
	if c.runs() != 1 {
		t.Fatalf("the command ran %d times", c.runs())
	}
	for _, wrong := range [][]string{
		{"--", "true"}, {"--artifact", "dist"}, {"--artifact", "/dist", "--", "true"}, {"--artifact", "../dist", "--", "true"},
		{"--artifact", ".", "--", "true"}, {"--artifact", "dist", "--keep", "a/../..", "--", "true"}, {"--unknown"},
	} {
		var said bytes.Buffer
		if status := Main(wrong, nil, &said, &said); status != 2 || !strings.Contains(said.String(), "Usage:") {
			t.Fatalf("%v: exit %d, %s", wrong, status, said.String())
		}
	}
}
