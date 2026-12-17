//go:build !windows

package githubrunner

import (
	"context"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

// fakeHost has stand-ins for docker and iptables that note each call, beside what they were given on their standard input.
func fakeHost(t *testing.T, docker string) (*Containers, func() string) {
	t.Helper()
	bin := t.TempDir()
	program := func(name, body string) string {
		path := filepath.Join(bin, name)
		text := "#!/bin/sh\necho " + name + " \"$*\" >> " + bin + "/calls\n" + body
		if err := os.WriteFile(path, []byte(text), 0o755); err != nil {
			t.Fatal(err)
		}
		return path
	}
	program("docker", docker)
	firewall := program("iptables", `[ "$2" = -S ] && echo "-A $3 -s 172.30.0.0/16 -m comment --comment \"symphony-github-rnr_1\" -j DROP
-A $3 -s 172.31.0.0/16 -m comment --comment symphony-github-rnr_10 -j DROP"
exit 0
`)
	t.Setenv("PATH", bin+":/usr/bin:/bin")
	return &Containers{Firewall: firewall}, func() string {
		text, _ := os.ReadFile(filepath.Join(bin, "calls"))
		return string(text)
	}
}

const dockerOK = `case "$1 $2" in
"network inspect") echo 172.30.0.0/16 ;;
"ps --all") [ "$3" = --filter ] && echo 1 ;;
"cp -") cat > "$(dirname "$0")/copied" ;;
esac
exit 0
`

func TestAJobsContainerIsFencedInBeforeItStartsAndHoldsNothingOfTheVMs(t *testing.T) {
	containers, calls := fakeHost(t, dockerOK)
	if err := containers.Start(context.Background(), Start{ID: "rnr_1", Repository: "web", Configuration: "top secret", MemoryMB: 4096}); err != nil {
		t.Fatal(err)
	}
	seen := calls()
	if strings.Contains(seen, "top secret") {
		t.Fatalf("the configuration is on a command line:\n%s", seen)
	}
	for _, want := range []string{
		"iptables -w -I INPUT -s 172.30.0.0/16 -m comment --comment symphony-github-rnr_1 -j DROP",
		"iptables -w -I DOCKER-USER -s 172.30.0.0/16 -d 192.168.0.0/16",
		"--runtime sysbox-runc",
		"--dns 1.1.1.1",
		"--memory 4096m --memory-swap 4096m",
		// Place 1 is another runner's.
		"src=symphony-github-web-2-docker,dst=/var/lib/docker",
		"/home/runner/run.sh",
	} {
		if !strings.Contains(seen, want) {
			t.Errorf("missing %q in\n%s", want, seen)
		}
	}
	for _, never := range []string{"--privileged", "docker.sock", "type=bind", "--publish"} {
		if strings.Contains(seen, never) {
			t.Errorf("%q in\n%s", never, seen)
		}
	}
	if strings.Index(seen, "DOCKER-USER") > strings.Index(seen, "docker start") {
		t.Errorf("started before it was fenced in:\n%s", seen)
	}
}

func TestOnlyTheRunnersOwnRulesGoWithIt(t *testing.T) {
	containers, calls := fakeHost(t, dockerOK)
	if err := containers.Remove(context.Background(), "rnr_1"); err != nil {
		t.Fatal(err)
	}
	if seen := calls(); strings.Count(seen, "iptables -w -D") != 2 || strings.Contains(seen, "172.31") || strings.Contains(seen, "volume") {
		t.Fatalf("calls\n%s", seen)
	}
	missing, _ := fakeHost(t, `case "$1" in rm) echo "No such container" >&2 ;; *) echo "network not found" >&2 ;; esac
exit 1
`)
	if err := missing.Remove(context.Background(), "rnr_1"); err != nil {
		t.Fatalf("err = %v: what is gone is removed", err)
	}
	broken, _ := fakeHost(t, "echo no daemon >&2; exit 1\n")
	if broken.Remove(context.Background(), "rnr_1") == nil {
		t.Fatal("no Docker, and no error")
	}
}

func TestAVMWithoutSysboxSaysWhatToDo(t *testing.T) {
	old, _ := fakeHost(t, "echo '{\"runc\":{}}'\n")
	if err := old.Ready(context.Background()); err == nil || err.Error() != "it was made before GitHub jobs: recreate it to run them" {
		t.Fatalf("err = %v", err)
	}
	ready, _ := fakeHost(t, "echo '{\"runc\":{},\"sysbox-runc\":{}}'\n")
	if err := ready.Ready(context.Background()); err != nil {
		t.Fatal(err)
	}
	none, _ := fakeHost(t, "exit 1\n")
	if none.Ready(context.Background()) == nil {
		t.Fatal("no Docker, and ready")
	}
}

func TestTheImageIsMadeOnceAndOlderOnesGo(t *testing.T) {
	there, calls := fakeHost(t, dockerOK)
	if err := there.Prepare(context.Background()); err != nil || strings.Contains(calls(), "build") {
		t.Fatalf("err = %v, calls\n%s", err, calls())
	}
	none, calls := fakeHost(t, `[ "$1 $2" = "image inspect" ] && exit 1
[ "$1" = images ] && printf 'symphony-github-runner:old\n`+image()+`\n'
exit 0
`)
	if err := none.Prepare(context.Background()); err != nil {
		t.Fatal(err)
	}
	if seen := calls(); !strings.Contains(seen, "docker build --quiet --tag "+image()) || strings.Count(seen, "image rm") != 1 || !strings.Contains(seen, "image rm symphony-github-runner:old") {
		t.Fatalf("calls\n%s", seen)
	}
}

func TestHowEachContainerStands(t *testing.T) {
	containers, _ := fakeHost(t, `case "$1 $2" in
"ps --all") echo a b c d e ;;
"logs --tail") echo out; echo err >&2 ;;
"container inspect")
  state() { echo "[{\"Config\":{\"Labels\":{\"symphony.github-runner\":\"rnr_$1\"}},\"State\":{\"Status\":\"$2\",\"ExitCode\":$3,\"OOMKilled\":$4}}]"; }
  case "$3" in
  a) state a running 0 false ;; b) state b exited 0 false ;; c) state c exited 137 true ;; d) state d created 0 false ;;
  e) echo "No such container" >&2; exit 1 ;;
  esac ;;
esac
`)
	found, err := containers.List(context.Background())
	if err != nil {
		t.Fatal(err)
	}
	want := []Found{
		{ID: "rnr_a", Running: true},
		{ID: "rnr_b", Output: "out\nerr\n"},
		{ID: "rnr_c", Status: 137, Why: "It used all the memory it may.", Output: "out\nerr\n"},
		{ID: "rnr_d", Why: "It was made and never started."},
	}
	if fmt.Sprint(found) != fmt.Sprint(want) {
		t.Fatalf("found %+v", found)
	}
}

// With a real Docker, and the job's own one inside it (SYMPHONY_TEST_GITHUB_CONTAINER=1): under sysbox where there is one,
// else privileged, which only a test is.
func TestAJobHasADockerOfItsOwn(t *testing.T) {
	if os.Getenv("SYMPHONY_TEST_GITHUB_CONTAINER") == "" {
		t.Skip("takes GitHub's runner image, over 1 GB")
	}
	docker, err := exec.LookPath("docker")
	if err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Minute)
	defer cancel()
	firewall := filepath.Join(t.TempDir(), "iptables")
	if err := os.WriteFile(firewall, []byte("#!/bin/sh\nexit 0\n"), 0o755); err != nil {
		t.Fatal(err)
	}
	containers := &Containers{Firewall: firewall}
	if containers.Ready(ctx) != nil {
		containers.Runtime, containers.Options = "runc", []string{"--privileged"}
	}
	// What GitHub's program does with it: the configuration in its environment, and a container of the job's.
	containers.Program = []string{"bash", "-c", `id -un; echo "configuration $ACTIONS_RUNNER_INPUT_JITCONFIG"; ls /run/symphony; docker run --rm hello-world | grep Hello; docker ps --all --format '{{.Names}}'; echo gone; exit 3`}
	if err := containers.Prepare(ctx); err != nil {
		t.Fatal(err)
	}
	id := "symphony_test_job"
	t.Cleanup(func() {
		if err := containers.Remove(context.Background(), id); err != nil {
			t.Error(err)
		}
		_ = exec.Command(docker, "volume", "rm", "symphony-github-symphony-test-1-docker", "symphony-github-symphony-test-1-cache").Run()
	})
	if err := containers.Start(ctx, Start{ID: id, Repository: "symphony-test", Configuration: "jit", MemoryMB: 2048}); err != nil {
		t.Fatal(err)
	}
	for ctx.Err() == nil {
		found, err := containers.List(ctx)
		if err != nil || len(found) != 1 {
			t.Fatalf("found %+v, err = %v", found, err)
		}
		if !found[0].Running {
			output := found[0].Output
			if found[0].Status != 3 || !strings.HasPrefix(output, "runner\nconfiguration jit\n") || !strings.HasSuffix(output, "Hello from Docker!\ngone\n") {
				t.Fatalf("status %d, output %q", found[0].Status, output)
			}
			return
		}
		time.Sleep(time.Second)
	}
	t.Fatal("it did not end")
}
