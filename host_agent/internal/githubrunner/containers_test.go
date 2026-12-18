//go:build !windows

package githubrunner

import (
	"context"
	"fmt"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strconv"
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
	firewall := program("iptables", `[ "$2" = -S ] && echo "-A $3 -i br-3f1c9a7be2d0 -m comment --comment \"symphony-github-rnr_1\" -j DROP
-A $3 -i br-5e6f7a8b9c0d -m comment --comment symphony-github-rnr_10 -j DROP"
exit 0
`)
	t.Setenv("PATH", bin+":/usr/bin:/bin")
	interfaces := t.TempDir()
	if err := os.Mkdir(filepath.Join(interfaces, "br-3f1c9a7be2d0"), 0o755); err != nil {
		t.Fatal(err)
	}
	return &Containers{Firewall: firewall, Interfaces: interfaces}, func() string {
		text, _ := os.ReadFile(filepath.Join(bin, "calls"))
		return string(text)
	}
}

const dockerOK = `case "$1 $2" in
"network inspect") echo 3f1c9a7be2d04c5a8e6b1f2a3c4d5e6f7a8b9c0d1e2f3a4b5c6d7e8f9a0b1c2d ;;
"ps --all") [ "$3" = --filter ] && echo 1 ;;
"cp -") cat > "$(dirname "$0")/copied" ;;
esac
exit 0
`

func TestAJobsContainerIsFencedInBeforeItStartsAndHoldsNothingOfTheVMs(t *testing.T) {
	containers, calls := fakeHost(t, dockerOK)
	if err := containers.Start(context.Background(), Start{ID: "rnr_1", Repository: "web", Configuration: "top secret", MemoryMB: 4096, CPUs: 2.5}); err != nil {
		t.Fatal(err)
	}
	seen := calls()
	if strings.Contains(seen, "top secret") {
		t.Fatalf("the configuration is on a command line:\n%s", seen)
	}
	for _, want := range []string{
		// By the bridge it comes in on, whatever source address a packet says.
		"iptables -w -I INPUT -i br-3f1c9a7be2d0 -m comment --comment symphony-github-rnr_1 -j DROP",
		"iptables -w -I DOCKER-USER -i br-3f1c9a7be2d0 -d 192.168.0.0/16",
		"--runtime sysbox-runc",
		"--dns 1.1.1.1",
		"--memory 4096m --memory-swap 4096m",
		// A fork bomb, or a build that takes every CPU, stays in its place: tickets run beside it.
		"--cpus 2.5",
		"--pids-limit 8192",
		// Place 1 is another runner's.
		"src=symphony-github-web-2-docker,dst=/var/lib/docker",
		"/home/runner/run.sh",
	} {
		if !strings.Contains(seen, want) {
			t.Errorf("missing %q in\n%s", want, seen)
		}
	}
	unlimited, calls := fakeHost(t, dockerOK)
	if err := unlimited.Start(context.Background(), Start{ID: "rnr_1", Repository: "web"}); err != nil || strings.Contains(calls(), "--cpus") || !strings.Contains(calls(), "--pids-limit") {
		t.Fatalf("err = %v, calls\n%s", err, calls())
	}
	for _, never := range []string{"--privileged", "docker.sock", "type=bind", "--publish"} {
		if strings.Contains(seen, never) {
			t.Errorf("%q in\n%s", never, seen)
		}
	}
	if strings.Index(seen, "DOCKER-USER") > strings.Index(seen, "docker start") {
		t.Errorf("started before it was fenced in:\n%s", seen)
	}
	unnamed, _ := fakeHost(t, `[ "$1 $2" = "network inspect" ] && echo short
exit 0
`)
	if err := unnamed.Start(context.Background(), Start{ID: "rnr_1", Repository: "web"}); err == nil || !strings.Contains(err.Error(), "short") {
		t.Fatalf("err = %v: a network with no bridge to fence is started", err)
	}
	// iptables takes a bridge that is not there: a Docker that names its bridges otherwise would leave the job unfenced.
	otherwise, calls := fakeHost(t, dockerOK)
	otherwise.Interfaces = t.TempDir()
	if err := otherwise.Start(context.Background(), Start{ID: "rnr_1", Repository: "web"}); err == nil ||
		!strings.Contains(err.Error(), "br-3f1c9a7be2d0") || strings.Contains(calls(), "docker start") {
		t.Fatalf("err = %v: a job started with its fence on a bridge the VM does not have\n%s", err, calls())
	}
}

func TestOnlyTheRunnersOwnRulesGoWithIt(t *testing.T) {
	containers, calls := fakeHost(t, dockerOK)
	if err := containers.Remove(context.Background(), "rnr_1"); err != nil {
		t.Fatal(err)
	}
	if seen := calls(); strings.Count(seen, "iptables -w -D") != 2 || strings.Contains(seen, "br-5e6f7a8b9c0d") || strings.Contains(seen, "volume rm") {
		t.Fatalf("calls\n%s", seen)
	}
	missing, _ := fakeHost(t, `case "$1" in rm) echo "No such container" >&2 ;; volume) exit 0 ;; *) echo "network not found" >&2 ;; esac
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
		// Its start was cut short: it broke, it did not end by itself.
		{ID: "rnr_d", Status: 1, Why: "It was made and never started."},
	}
	if fmt.Sprint(found) != fmt.Sprint(want) {
		t.Fatalf("found %+v", found)
	}
}

// With a real Docker, and the job's own one inside it (SYMPHONY_TEST_GITHUB_CONTAINER=1): under sysbox where there is one,
// else privileged, which only a test is. As root on Linux the fence is real too, and a job without it shows that what it closes was open.
func TestAJobHasADockerOfItsOwnAndReachesTheInternetOnly(t *testing.T) {
	if os.Getenv("SYMPHONY_TEST_GITHUB_CONTAINER") == "" {
		t.Skip("takes GitHub's runner image, over 1 GB")
	}
	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Minute)
	defer cancel()
	open := filepath.Join(t.TempDir(), "iptables")
	if err := os.WriteFile(open, []byte("#!/bin/sh\nexit 0\n"), 0o755); err != nil {
		t.Fatal(err)
	}
	listener, err := net.Listen("tcp", "0.0.0.0:0")
	if err != nil {
		t.Fatal(err)
	}
	defer listener.Close()
	port := listener.Addr().(*net.TCPAddr).Port
	isRootOnLinux := runtime.GOOS == "linux" && os.Getuid() == 0
	if isRootOnLinux {
		if output := jobOutput(ctx, t, open, port); !strings.Contains(output, "the VM answers") {
			t.Fatalf("with no fence the VM should answer: %q", output)
		}
		open = "iptables"
	}
	output := jobOutput(ctx, t, open, port)
	for _, want := range []string{"runner\nconfiguration jit\n", "Hello from Docker!", "the internet answers\n"} {
		if !strings.Contains(output, want) {
			t.Errorf("missing %q in %q", want, output)
		}
	}
	if isRootOnLinux && strings.Contains(output, "the VM answers") {
		t.Errorf("the job reached the VM: %q", output)
	}
	if rules, _ := exec.Command("iptables", "-S").Output(); strings.Contains(string(rules), "symphony-github-") {
		t.Errorf("rules are left:\n%s", rules)
	}
}

// jobOutput runs a job that tries, in place of GitHub's program, what its workflow could, and answers what it printed.
func jobOutput(ctx context.Context, t *testing.T, firewall string, port int) string {
	t.Helper()
	containers := &Containers{Firewall: firewall}
	if containers.Ready(ctx) != nil {
		containers.Runtime, containers.Options = "runc", []string{"--privileged"}
	}
	containers.Program = []string{"bash", "-c", `id -un; echo "configuration $ACTIONS_RUNNER_INPUT_JITCONFIG"; ls /run/symphony
docker run --rm hello-world | grep Hello
curl -sS --max-time 20 -o /dev/null https://github.com && echo the internet answers
gateway=$(ip route 2> /dev/null | sed -n 's/^default via \([0-9.]*\).*/\1/p')
[ -n "$gateway" ] || gateway=$(printf '%d.%d.%d.%d' $(awk '$2 == "00000000" {print $3}' /proc/net/route | sed 's/\(..\)\(..\)\(..\)\(..\)/0x\4 0x\3 0x\2 0x\1/'))
timeout 4 bash -c "< /dev/tcp/$gateway/` + strconv.Itoa(port) + `" && echo the VM answers
exit 3`}
	if err := containers.Prepare(ctx); err != nil {
		t.Fatal(err)
	}
	id := "symphony_test_job"
	defer func() {
		if err := containers.Remove(context.Background(), id); err != nil {
			t.Error(err)
		}
		_ = exec.Command("docker", "volume", "rm", "symphony-github-symphony-test-1-docker", "symphony-github-symphony-test-1-cache").Run()
	}()
	if err := containers.Start(ctx, Start{ID: id, Repository: "symphony-test", Configuration: "jit", MemoryMB: 2048}); err != nil {
		t.Fatal(err)
	}
	for ctx.Err() == nil {
		found, err := containers.List(ctx)
		if err != nil || len(found) != 1 {
			t.Fatalf("found %+v, err = %v", found, err)
		}
		if !found[0].Running {
			if found[0].Status != 3 {
				t.Fatalf("ended %+v", found[0])
			}
			return found[0].Output
		}
		time.Sleep(time.Second)
	}
	t.Fatal("it did not end")
	return ""
}

// withDisks gives containers a folder for its jobs' disks and stand-ins for mkfs.ext4 and losetup, losetup's as given.
func withDisks(t *testing.T, containers *Containers, losetup string) string {
	t.Helper()
	bin := filepath.Dir(containers.Firewall)
	for name, body := range map[string]string{"mkfs.ext4": "exit 0\n", "losetup": losetup} {
		text := "#!/bin/sh\necho " + name + " \"$*\" >> " + bin + "/calls\n" + body
		if err := os.WriteFile(filepath.Join(bin, name), []byte(text), 0o755); err != nil {
			t.Fatal(err)
		}
	}
	containers.Disks = t.TempDir()
	return containers.Disks
}

func fileSize(t *testing.T, path string) int64 {
	t.Helper()
	info, err := os.Stat(path)
	if err != nil {
		t.Fatal(err)
	}
	return info.Size()
}

// A job's Docker and caches are each a file of its own, a share of its place's disk: when it fills them, the VM's disk is
// still there for the tickets beside it.
func TestAJobsDisksAreFilesOfItsPlacesShare(t *testing.T) {
	containers, calls := fakeHost(t, dockerOK)
	disks := withDisks(t, containers, `[ "$1" = --find ] && echo /dev/loop7
exit 0
`)
	if err := containers.Start(context.Background(), Start{ID: "rnr_1", Repository: "web", DiskGB: 8}); err != nil {
		t.Fatal(err)
	}
	docker, cache := filepath.Join(disks, "symphony-github-web-2-docker.img"), filepath.Join(disks, "symphony-github-web-2-cache.img")
	if fileSize(t, docker) != 6<<30 || fileSize(t, cache) != 2<<30 {
		t.Fatalf("sizes %d %d", fileSize(t, docker), fileSize(t, cache))
	}
	seen := calls()
	for _, want := range []string{
		// The volumes with no cap that a job of the place had before are gone.
		"docker volume rm symphony-github-web-2-docker symphony-github-web-2-cache",
		"mkfs.ext4 -q -F " + docker + ".part",
		"losetup --find --show " + docker,
		"docker volume create --label symphony.github-runner=rnr_1 --label symphony.github-disk=" + docker +
			" --driver local --opt type=ext4 --opt device=/dev/loop7 symphony-github-rnr_1-docker",
		"type=volume,src=symphony-github-rnr_1-docker,dst=/var/lib/docker",
		"type=volume,src=symphony-github-rnr_1-cache,dst=/opt/cache",
	} {
		if !strings.Contains(seen, want) {
			t.Errorf("missing %q in\n%s", want, seen)
		}
	}
	if strings.Index(seen, "volume create") > strings.Index(seen, "docker create") || strings.Contains(seen, "src=symphony-github-web-") {
		t.Errorf("calls\n%s", seen)
	}

	// The next job of the repository in the place starts from what the last one left; another share is another disk.
	again, calls := fakeHost(t, dockerOK)
	withDisks(t, again, "echo /dev/loop8\n")
	again.Disks = disks
	if err := again.Start(context.Background(), Start{ID: "rnr_2", Repository: "web", DiskGB: 8}); err != nil || strings.Contains(calls(), "mkfs") {
		t.Fatalf("err = %v, calls\n%s", err, calls())
	}
	if err := again.Start(context.Background(), Start{ID: "rnr_3", Repository: "web", DiskGB: 4}); err != nil || strings.Count(calls(), "mkfs.ext4") != 2 || fileSize(t, docker) != 3<<30 {
		t.Fatalf("err = %v, calls\n%s", err, calls())
	}
	broken, _ := fakeHost(t, dockerOK)
	withDisks(t, broken, "echo busy >&2; exit 1\n")
	if err := broken.Start(context.Background(), Start{ID: "rnr_1", Repository: "web", DiskGB: 8}); err == nil || !strings.Contains(err.Error(), "busy") {
		t.Fatalf("err = %v", err)
	}
}

// A job's disks go with it: its volumes, and every loop device on their files.
func TestAJobsDisksGoWithIt(t *testing.T) {
	containers, calls := fakeHost(t, `case "$1 $2" in
"volume ls") echo symphony-github-rnr_1-docker ;;
"volume inspect") echo "rnr_1 /disks/symphony-github-web-2-docker.img" ;;
esac
exit 0
`)
	withDisks(t, containers, `[ "$1" = -j ] && echo "/dev/loop3: []: ($2)" && echo "/dev/loop9: []: ($2)"
exit 0
`)
	if err := containers.Remove(context.Background(), "rnr_1"); err != nil {
		t.Fatal(err)
	}
	seen := calls()
	for _, want := range []string{
		"docker volume ls --quiet --filter label=symphony.github-runner=rnr_1",
		"docker volume rm symphony-github-rnr_1-docker",
		"losetup -j /disks/symphony-github-web-2-docker.img",
		"losetup -d /dev/loop3",
		"losetup -d /dev/loop9",
	} {
		if !strings.Contains(seen, want) {
			t.Errorf("missing %q in\n%s", want, seen)
		}
	}
	if strings.Index(seen, "docker rm") > strings.Index(seen, "volume rm") || strings.Index(seen, "volume rm") > strings.Index(seen, "losetup -d") {
		t.Errorf("out of order:\n%s", seen)
	}
}

// What a crash left of the jobs' disks goes at the agent's start: the volumes of a runner whose container is gone, and a
// loop device on a disk no volume holds. Those of a runner the VM still has stay, and loop devices of other files.
func TestTheAgentsStartRemovesWhatACrashLeftOfTheDisks(t *testing.T) {
	containers, calls := fakeHost(t, `case "$1 $2" in
"ps --all") echo rnr_live ;;
"volume ls") [ "$5" = label=symphony.github-runner ] && echo symphony-github-rnr_live-docker symphony-github-rnr_gone-docker
  [ "$5" = label=symphony.github-runner=rnr_gone ] && echo symphony-github-rnr_gone-docker ;;
"volume inspect") case "$5" in *live*) echo "rnr_live DISKS/live.img" ;; *) echo "rnr_gone DISKS/gone.img" ;; esac ;;
esac
exit 0
`)
	disks := withDisks(t, containers, `case "$1" in
--list) echo "/dev/loop1 DISKS/live.img"; echo "/dev/loop2 DISKS/gone.img"; echo "/dev/loop4 DISKS/left.img (deleted)"; echo "/dev/loop5 /var/lib/snapd/snaps/core.snap" ;;
-j) echo "/dev/loop2: []: ($2)" ;;
esac
exit 0
`)
	bin := filepath.Dir(containers.Firewall)
	for _, name := range []string{"docker", "losetup"} {
		text, _ := os.ReadFile(filepath.Join(bin, name))
		if err := os.WriteFile(filepath.Join(bin, name), []byte(strings.ReplaceAll(string(text), "DISKS", disks)), 0o755); err != nil {
			t.Fatal(err)
		}
	}
	if err := containers.Clean(context.Background()); err != nil {
		t.Fatal(err)
	}
	seen := calls()
	for _, want := range []string{"docker volume rm symphony-github-rnr_gone-docker", "losetup -d /dev/loop2", "losetup -d /dev/loop4"} {
		if !strings.Contains(seen, want) {
			t.Errorf("missing %q in\n%s", want, seen)
		}
	}
	for _, never := range []string{"volume rm symphony-github-rnr_live-docker", "losetup -d /dev/loop1\n", "losetup -d /dev/loop5", "docker rm --force symphony-github-rnr_live"} {
		if strings.Contains(seen, never) {
			t.Errorf("%q in\n%s", never, seen)
		}
	}
	broken, _ := fakeHost(t, "echo no daemon >&2; exit 1\n")
	withDisks(t, broken, "exit 0\n")
	if err := broken.Clean(context.Background()); err == nil || !strings.Contains(err.Error(), "no daemon") {
		t.Fatalf("err = %v", err)
	}
}
