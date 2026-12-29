//go:build !windows

package githubrunner

import (
	"context"
	"errors"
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

	"github.com/tonypine/symphony/host_agent/internal/manifest"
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
	return &Containers{Firewall: firewall, Interfaces: interfaces, WithoutDisks: true}, func() string {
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
	containers.AgentProgram = "/usr/local/bin/symphony-agent"
	if err := containers.Start(context.Background(), Start{ID: "rnr_1", Repository: "web", Configuration: "top secret", MemoryMB: 4096}); err != nil {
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
		"docker cp --follow-link /usr/local/bin/symphony-agent symphony-github-rnr_1:/usr/local/bin/symphony-build",
		// A fork bomb stays in its place: tickets run beside it.
		"--pids-limit 8192",
		// What it prints is on the VM's disk too.
		"--log-driver json-file --log-opt max-size=10m --log-opt max-file=2",
		// The image has GitHub's program print its trace, thousands of lines of it.
		"--env ACTIONS_RUNNER_PRINT_LOG_TO_STDOUT=0",
		// What its tools fetch and make stays on its cache disk for the repository's next job.
		"--env RUNNER_TOOL_CACHE=/opt/cache/tools",
		"--env AGENT_TOOLSDIRECTORY=/opt/cache/tools",
		"--env XDG_CACHE_HOME=/opt/cache/xdg",
		"--env npm_config_cache=/opt/cache/npm",
		"--env npm_config_store_dir=/opt/cache/pnpm-store",
		"--env TURBO_CACHE_DIR=/opt/cache/turbo",
		"--env SYMPHONY_BUILD_STORE=/opt/cache/builds",
		"--env SYMPHONY_BUILD_KEPT=/opt/cache/build-folders",
		"-cache,dst=/opt/cache",
		// Place 1 is another runner's.
		"src=symphony-github-web-2-docker,dst=/var/lib/docker",
		"/home/runner/run.sh",
	} {
		if !strings.Contains(seen, want) {
			t.Errorf("missing %q in\n%s", want, seen)
		}
	}
	unlimited, calls := fakeHost(t, dockerOK)
	if err := unlimited.Start(context.Background(), Start{ID: "rnr_1", Repository: "web"}); err != nil || strings.Contains(calls(), "--memory") || !strings.Contains(calls(), "--pids-limit") {
		t.Fatalf("err = %v, calls\n%s", err, calls())
	}
	for _, never := range []string{"--privileged", "docker.sock", "type=bind", "--publish", "--cpus"} {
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
"ps --all") echo a b c d e f g ;;
"logs "*) [ "$2" = f ] && echo "2026-12-18 20:37:50Z: Running job: build"; echo out; echo err >&2 ;;
"container inspect")
  state() { echo "[{\"Config\":{\"Labels\":{\"symphony.github-runner\":\"rnr_$1\"}},\"State\":{\"Status\":\"$2\",\"ExitCode\":$3,\"OOMKilled\":$4}}]"; }
  case "$3" in
  a) state a running 0 false ;; b) state b exited 0 false ;; c) state c exited 137 true ;; d) state d created 0 false ;;
  e) echo "No such container" >&2; exit 1 ;; f) state f running 0 false ;;
  g) state g removing 0 false ;;
  esac ;;
esac
`)
	found, err := containers.List(context.Background())
	if err != nil {
		t.Fatal(err)
	}
	if found[2].MemoryKill == nil || *found[2].MemoryKill != (manifest.GitHubRunnerMemoryKill{Processes: 1}) {
		t.Fatalf("memory kill %+v", found[2].MemoryKill)
	}
	found[2].MemoryKill = nil
	want := []Found{
		{ID: "rnr_a", Running: true},
		{ID: "rnr_b", Output: "out\nerr\n"},
		{ID: "rnr_c", Status: 137, Why: "The system ended it for memory.", Output: "out\nerr\n"},
		// Its start was cut short: it broke, it did not end by itself.
		{ID: "rnr_d", Status: 1, Why: "It was made and never started."},
		{ID: "rnr_f", Running: true, TookJob: true},
		// Its job is over: it holds no update of the agent.
		{ID: "rnr_g", Output: "out\nerr\n"},
	}
	if fmt.Sprint(found) != fmt.Sprint(want) {
		t.Fatalf("found %+v", found)
	}
}

// The log of a container made while its program still printed its trace, as one on a host has it.
func TestWhatARunnersProgramSaidIsFoundInALogFullOfItsTrace(t *testing.T) {
	log := filepath.Join(t.TempDir(), "log")
	said := "[RUNNER 2026-12-18 21:00:19Z INFO Terminal] WRITE LINE: 2026-12-18 21:00:19Z: Running job: ci-gate\n" +
		"2026-12-18 21:00:19Z: Running job: ci-gate\n" +
		"[WORKER 2026-12-18 21:00:20Z INFO Worker] Listening for cancel message from the channel.\n"
	noise := strings.Repeat("[RUNNER 2026-12-18 21:05:00Z ERR  BrokerServer] System.IO.IOException: Operation canceled\n", 5000)
	text := said + noise + "An error occurred: the registration was deleted.\n" + noise
	containers, _ := fakeHost(t, `case "$1 $2" in
"ps --all") echo running ended never unread ;;
"logs never") tail -n 5000 `+log+` ;;
"logs unread") echo "no such file" >&2; exit 1 ;;
"logs running") cat `+log+`; while echo "[RUNNER 2026-12-18 21:06:00Z INFO Terminal] goes on"; do :; done ;;
"logs "*) cat `+log+` ;;
"container inspect")
  status=exited; [ "$3" = running ] && status=running
  echo "[{\"Config\":{\"Labels\":{\"symphony.github-runner\":\"rnr_$3\"}},\"State\":{\"Status\":\"$status\"}}]" ;;
esac
`)
	if err := os.WriteFile(log, []byte(text), 0o600); err != nil {
		t.Fatal(err)
	}
	// The running one's log never ends: it is read no further than the line, or this does not either.
	ctx, cancel := context.WithTimeout(context.Background(), time.Minute)
	defer cancel()
	found, err := containers.List(ctx)
	if err != nil || ctx.Err() != nil {
		t.Fatalf("err = %v, %v", err, ctx.Err())
	}
	want := []Found{
		{ID: "rnr_running", Running: true, TookJob: true},
		{ID: "rnr_ended", TookJob: true, Output: "2026-12-18 21:00:19Z: Running job: ci-gate\nAn error occurred: the registration was deleted.\n"},
		// The trace alone says nothing a person reads, and no job.
		{ID: "rnr_never"},
		{ID: "rnr_unread", Output: "no such file\nWhat it printed could not be read: exit status 1"},
	}
	if fmt.Sprint(found) != fmt.Sprint(want) {
		t.Fatalf("found %+v", found)
	}
}

func TestOnlyTheEndOfWhatARunnersProgramSaidIsKept(t *testing.T) {
	said := &Printed{}
	for _, text := range []string{strings.Repeat("x", 3*longestLine), "\nthe e", "nd"} {
		if _, err := said.Write([]byte(text)); err != nil {
			t.Fatal(err)
		}
	}
	if last := said.Last(); len(last) != OutputBytes || !strings.HasSuffix(last, "x\nthe end") {
		t.Fatalf("%d bytes, ending %q", len(last), last[max(0, len(last)-20):])
	}
}

func TestTheEndOfAContainerIsWaitedFor(t *testing.T) {
	containers, calls := fakeHost(t, "exit 0\n")
	if err := containers.AwaitEnd(context.Background(), "rnr_1"); err != nil || !strings.Contains(calls(), "docker wait symphony-github-rnr_1") {
		t.Fatalf("err = %v, calls\n%s", err, calls())
	}
	gone, _ := fakeHost(t, "echo No such container >&2; exit 1\n")
	if gone.AwaitEnd(context.Background(), "rnr_1") == nil {
		t.Fatal("no container, and no error")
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
	for _, want := range []string{"runner\nconfiguration jit\n", "Hello from Docker!", "the internet answers\n", "its caches are its own\n"} {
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
	containers := &Containers{Firewall: firewall, WithoutDisks: true}
	if containers.Ready(ctx) != nil {
		containers.Runtime, containers.Options = "runc", []string{"--privileged"}
	}
	containers.Program = []string{"bash", "-c", `id -un; echo "configuration $ACTIONS_RUNNER_INPUT_JITCONFIG"; ls /run/symphony
mkdir -p "$TURBO_CACHE_DIR" "$npm_config_store_dir" "$XDG_CACHE_HOME" && echo its caches are its own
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

// summary is what dumpe2fs -h prints of a file system of 1,000,000 blocks of 4 KiB a job can use, and of 1000 files, with
// those free.
func summary(freeBlocks, freeInodes int) string {
	return fmt.Sprintf(`Filesystem volume name:   <none>
Filesystem features:      has_journal ext_attr resize_inode dir_index filetype extent 64bit flex_bg metadata_csum
Filesystem state:         clean
Inode count:              1000000
Block count:              1060000
Reserved block count:     50000
Overhead clusters:        10000
Free blocks:              %d
Free inodes:              %d000
Block size:               16384
`, freeBlocks+50000, freeInodes)
}

// withDisks gives containers a folder for its jobs' disks and stand-ins for mkfs.ext4, dumpe2fs and losetup, losetup's as
// given. Every disk is nearly empty, but one that sayUse says otherwise of.
func withDisks(t *testing.T, containers *Containers, losetup string) string {
	t.Helper()
	bin := filepath.Dir(containers.Firewall)
	for name, body := range map[string]string{"mkfs.ext4": "exit 0\n", "losetup": losetup,
		"dumpe2fs": "[ -f \"" + bin + "/$(basename \"$2\").summary\" ] && exec cat \"" + bin + "/$(basename \"$2\").summary\"\ncat <<'END'\n" + summary(990000, 990) + "END\n"} {
		text := "#!/bin/sh\necho " + name + " \"$*\" >> " + bin + "/calls\n" + body
		if err := os.WriteFile(filepath.Join(bin, name), []byte(text), 0o755); err != nil {
			t.Fatal(err)
		}
	}
	containers.Disks, containers.WithoutDisks = t.TempDir(), false
	containers.FileSystem = func() (float64, float64) { return 80, 78 }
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
	if err := containers.Start(context.Background(), Start{ID: "rnr_1", Repository: "web", DiskGB: 16}); err != nil {
		t.Fatal(err)
	}
	docker, cache := filepath.Join(disks, "symphony-github-web-2-docker.img"), filepath.Join(disks, "symphony-github-web-2-cache.img")
	if fileSize(t, docker) != 12<<30 || fileSize(t, cache) != 4<<30 {
		t.Fatalf("sizes %d %d", fileSize(t, docker), fileSize(t, cache))
	}
	seen := calls()
	for _, want := range []string{
		// The volumes with no cap that a job of the place had before are gone.
		"docker volume rm --force symphony-github-web-2-docker symphony-github-web-2-cache",
		"mkfs.ext4 -q -F " + docker + ".part",
		"losetup --find --show " + docker,
		"docker volume create --label symphony.github-runner=rnr_1 --label symphony.github-disk=" + docker +
			` --label symphony.github-disk-start={"name":"docker","size_bytes":12884901888,"reused":false,"made_why":"none was kept",` +
			`"start":{"used_bytes":163840000,"size_bytes":16384000000,"used_inodes":10000,"inodes":1000000}}` +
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
	if err := again.Start(context.Background(), Start{ID: "rnr_2", Repository: "web", DiskGB: 16}); err != nil || strings.Contains(calls(), "mkfs") {
		t.Fatalf("err = %v, calls\n%s", err, calls())
	}
	if err := again.Start(context.Background(), Start{ID: "rnr_3", Repository: "web", DiskGB: 8}); err != nil || strings.Count(calls(), "mkfs.ext4") != 2 || fileSize(t, docker) != 6<<30 {
		t.Fatalf("err = %v, calls\n%s", err, calls())
	}
	broken, _ := fakeHost(t, dockerOK)
	withDisks(t, broken, "echo busy >&2; exit 1\n")
	if err := broken.Start(context.Background(), Start{ID: "rnr_1", Repository: "web", DiskGB: 16}); err == nil || !strings.Contains(err.Error(), "busy") {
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
		"docker volume rm --force symphony-github-rnr_1-docker",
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
	for _, want := range []string{"docker volume rm --force symphony-github-rnr_gone-docker", "losetup -d /dev/loop2", "losetup -d /dev/loop4"} {
		if !strings.Contains(seen, want) {
			t.Errorf("missing %q in\n%s", want, seen)
		}
	}
	for _, never := range []string{"volume rm --force symphony-github-rnr_live-docker", "losetup -d /dev/loop1\n", "losetup -d /dev/loop5", "docker rm --force symphony-github-rnr_live"} {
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

// keepDisks leaves the two files of a job's disks, sizeGB in all, as one that ended hours ago did.
func keepDisks(t *testing.T, disks, volumes string, sizeGB int64, hours time.Duration) {
	t.Helper()
	for part, quarters := range map[string]int64{"docker": 3, "cache": 1} {
		file := filepath.Join(disks, volumes+"-"+part+".img")
		used := time.Now().Add(-hours * time.Hour)
		if err := errors.Join(os.WriteFile(file, nil, 0o600), os.Truncate(file, sizeGB<<30*quarters/4), os.Chtimes(file, used, used)); err != nil {
			t.Fatal(err)
		}
	}
}

// keptGB is what the files of the jobs' disks may grow to together, and which jobs' they are.
func keptGB(t *testing.T, disks string) (gb int64, names string) {
	t.Helper()
	files, err := filepath.Glob(filepath.Join(disks, "*"))
	if err != nil {
		t.Fatal(err)
	}
	for _, file := range files {
		gb += fileSize(t, file)
		if name, found := strings.CutSuffix(filepath.Base(file), "-docker.img"); found {
			names += strings.TrimPrefix(name, "symphony-github-") + " "
		}
	}
	return gb >> 30, names
}

// What the jobs' disks may grow to together, the files kept from other repositories' jobs included, leaves the VM its
// reserve: the files unused longest go first, and those of a runner the VM still has never.
func TestTheJobsDisksTogetherLeaveTheVMItsReserve(t *testing.T) {
	// The VM has two runners' containers: one in place 1, which holds api's disks, and the one to start.
	const held = `case "$1 $2" in
"network inspect") echo 3f1c9a7be2d04c5a8e6b1f2a3c4d5e6f7a8b9c0d1e2f3a4b5c6d7e8f9a0b1c2d ;;
"ps --all") echo 1 ;;
"volume ls") [ "$5" = label=symphony.github-runner ] && echo one two ;;
"volume inspect") case "$5" in one) echo "rnr_9 DISKS/symphony-github-api-1-docker.img" ;; two) echo "rnr_9 DISKS/symphony-github-api-1-cache.img" ;; esac ;;
"cp -") cat > /dev/null ;;
esac
exit 0
`
	for name, c := range map[string]struct {
		keep   func(disks string)
		share  int
		freeGB float64
		total  int64
		names  string
		why    string
	}{
		"one place": {share: 60, freeGB: 75, total: 60, names: "web-2 "},
		"kept files of other repositories": {share: 30, freeGB: 75, total: 60, names: "api-1 web-2 ", keep: func(disks string) {
			keepDisks(t, disks, "symphony-github-api-1", 30, 90)
			keepDisks(t, disks, "symphony-github-old-2", 30, 80)
			keepDisks(t, disks, "symphony-github-new-2", 20, 2)
		}},
		"only as many as needed": {share: 20, freeGB: 75, total: 60, names: "api-1 new-2 web-2 ", keep: func(disks string) {
			keepDisks(t, disks, "symphony-github-api-1", 20, 90)
			keepDisks(t, disks, "symphony-github-old-2", 20, 80)
			keepDisks(t, disks, "symphony-github-new-2", 20, 2)
		}},
		"its own, smaller than the share now is": {share: 30, freeGB: 75, total: 20, names: "web-2 ", keep: func(disks string) {
			keepDisks(t, disks, "symphony-github-web-2", 20, 80)
		}},
		"the rest of the VM took more": {share: 60, freeGB: 40, total: 30, names: "web-2 "},
		"a cut short making": {share: 60, freeGB: 75, total: 60, names: "web-2 ", keep: func(disks string) {
			file := filepath.Join(disks, "symphony-github-old-2-docker.img.part")
			if err := errors.Join(os.WriteFile(file, nil, 0o600), os.Truncate(file, 30<<30)); err != nil {
				t.Fatal(err)
			}
		}},
		"too little free": {share: 60, freeGB: 14, total: 0, why: "only 4 GB of the VM's 80 GB disk can go to a GitHub job's disks, and one needs 5 GB: 14 GB are free, 10 GB of them stay free for the rest of the VM"},
		"a running job's disks leave too little": {share: 30, freeGB: 75, total: 57, names: "api-1 ", why: "only 3 GB", keep: func(disks string) {
			keepDisks(t, disks, "symphony-github-api-1", 57, 90)
			keepDisks(t, disks, "symphony-github-old-2", 20, 80)
		}},
		"a disk with no room for a place": {share: 0, freeGB: 75, why: "a place of this VM has only 0 GB"},
		"a disk that can't be read":       {share: 60, freeGB: 0, why: "could not be read"},
	} {
		t.Run(name, func(t *testing.T) {
			containers, calls := fakeHost(t, "")
			disks := withDisks(t, containers, "[ \"$1\" = --find ] && echo /dev/loop7\nexit 0\n")
			docker := filepath.Join(filepath.Dir(containers.Firewall), "docker")
			if err := os.WriteFile(docker, []byte("#!/bin/sh\necho docker \"$*\" >> \"$(dirname \"$0\")/calls\"\n"+strings.ReplaceAll(held, "DISKS", disks)), 0o755); err != nil {
				t.Fatal(err)
			}
			containers.FileSystem = func() (float64, float64) { return 80, c.freeGB }
			if c.freeGB == 0 {
				containers.FileSystem = func() (float64, float64) { return 0, 0 }
			}
			if c.keep != nil {
				c.keep(disks)
			}
			err := containers.Start(context.Background(), Start{ID: "rnr_1", Repository: "web", DiskGB: c.share})
			if c.why == "" && err != nil || c.why != "" && (err == nil || !strings.Contains(err.Error(), c.why)) {
				t.Fatalf("err = %v, want %q\n%s", err, c.why, calls())
			}
			if strings.Contains(calls(), "docker start") != (c.why == "") {
				t.Fatalf("calls\n%s", calls())
			}
			if total, names := keptGB(t, disks); total != c.total || names != c.names {
				t.Fatalf("%d GB of %q, want %d GB of %q", total, names, c.total, c.names)
			}
		})
	}
}

// What a job wrote outside its disks is its container's own layer, which Docker measures; one that ended meanwhile wrote
// nothing more.
func TestWhatEachRunningJobWroteOutsideItsDisks(t *testing.T) {
	containers, calls := fakeHost(t, `case "$1 $2" in
"ps --quiet") echo a b gone ;;
"container inspect") for last; do :; done
  case "$last" in a) echo "rnr_a 34359738368 a1" ;; b) echo "rnr_b 0 b1" ;; *) echo "No such container" >&2; exit 1 ;; esac ;;
esac
`)
	written, err := containers.WrittenBytes(context.Background())
	if err != nil || len(written) != 2 || written["rnr_a"] != 32<<30 || written["rnr_b"] != 0 {
		t.Fatalf("written %v, err = %v", written, err)
	}
	if seen := calls(); !strings.Contains(seen, "docker ps --quiet --filter label=symphony.github-runner\n") || !strings.Contains(seen, "docker container inspect --size --format") {
		t.Fatalf("calls\n%s", seen)
	}
	for said, docker := range map[string]string{
		"no daemon":   "echo no daemon >&2; exit 1\n",
		"broken":      `[ "$1" = ps ] && echo a || { echo broken >&2; exit 1; }`,
		"rnr_a <nil>": `[ "$1" = ps ] && echo a || echo "rnr_a <nil> a1"`,
		"rnr_a 0":     `[ "$1" = ps ] && echo a || echo "rnr_a 0"`,
	} {
		failing, _ := fakeHost(t, docker)
		if _, err := failing.WrittenBytes(context.Background()); err == nil || !strings.Contains(err.Error(), said) {
			t.Fatalf("err = %v, want %q", err, said)
		}
	}
}

// What a job writes to /var/lib/kubelet and its like is in folders of Sysbox's on the VM's disk, which Docker does not count.
func TestWhatAJobWritesToSysboxsFoldersIsCounted(t *testing.T) {
	const id = "3f1c9a7be2d04c5a8e6b1f2a3c4d5e6f7a8b9c0d1e2f3a4b5c6d7e8f9a0b1c2d"
	containers, _ := fakeHost(t, `[ "$1" = ps ] && echo a || echo "rnr_a 4096 `+id+`"
`)
	containers.SysboxFolders = t.TempDir()
	write := func(megabytes int, path ...string) string {
		t.Helper()
		file := filepath.Join(append([]string{containers.SysboxFolders}, path...)...)
		if err := os.MkdirAll(filepath.Dir(file), 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(file, make([]byte, megabytes<<20), 0o600); err != nil {
			t.Fatal(err)
		}
		return file
	}
	writtenMB := func() int64 {
		t.Helper()
		written, err := containers.WrittenBytes(context.Background())
		if err != nil {
			t.Fatal(err)
		}
		return written["rnr_a"] >> 20
	}
	if written := writtenMB(); written != 0 {
		t.Fatalf("%d MB, and Sysbox mounts nothing in it", written)
	}
	write(3, "kubelet", id, "fill")
	write(2, "containerd", id, "io.containerd", "layer")
	// Sysbox's own, and another container's.
	image := write(8, "ro-anchors", id, "image")
	write(8, "devices", id, "device")
	write(8, "kubelet", "another", "fill")
	// Links a job planted are counted as links.
	for name, target := range map[string]string{"file": image, "folder": filepath.Dir(image)} {
		if err := os.Symlink(target, filepath.Join(containers.SysboxFolders, "kubelet", id, name)); err != nil {
			t.Fatal(err)
		}
	}
	if written := writtenMB(); written != 5 {
		t.Fatalf("%d MB, want 5", written)
	}

	bin := filepath.Dir(containers.Firewall)
	du := func(body string) {
		t.Helper()
		if err := os.WriteFile(filepath.Join(bin, "du"), []byte("#!/bin/sh\n"+body), 0o755); err != nil {
			t.Fatal(err)
		}
	}
	kubelet, containerd := filepath.Join(containers.SysboxFolders, "kubelet", id), filepath.Join(containers.SysboxFolders, "containerd", id)
	// A file the job removed as it was read.
	du("echo gone >&2; printf '3072\\t" + kubelet + "\\n2048\\t" + containerd + "\\n'; exit 1\n")
	if written := writtenMB(); written != 5 {
		t.Fatalf("%d MB, want 5", written)
	}
	// A folder that was not read.
	du("echo no permission >&2; printf '2048\\t" + containerd + "\\n'; exit 1\n")
	if _, err := containers.WrittenBytes(context.Background()); err == nil || !strings.Contains(err.Error(), "no permission") || !strings.Contains(err.Error(), kubelet) {
		t.Fatalf("err = %v", err)
	}
	// A container that ended as it was read took its folders with it.
	du("rm -r " + kubelet + " " + containerd + "; exit 1\n")
	if written := writtenMB(); written != 0 {
		t.Fatalf("%d MB", written)
	}
}
