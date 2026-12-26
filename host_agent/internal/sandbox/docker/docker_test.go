package docker

import (
	"bufio"
	"context"
	"encoding/json"
	"io"
	"log"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/egress"
	"github.com/tonypine/symphony/host_agent/internal/heavy"
	"github.com/tonypine/symphony/host_agent/internal/sandbox"
	"github.com/tonypine/symphony/host_agent/internal/uisession"
)

// fakeDocker is a `docker` on PATH that keeps every command line in $FAKE_DOCKER_STATE/argv and
// holds containers and networks as JSON files there. `exec -d` keeps the values of the variables
// it is told to pass (-e NAME) in exec-env; the spec written through `exec -i` goes to spec.
// A UI adapter's artifact is $FAKE_ADAPTER (create without --name, then cp out of it); an adapter
// started with `exec -i … setsid` echoes its input (or runs $FAKE_ADAPTER_EXEC through the adapter's
// script; with $FAKE_EXEC_LIKE_RUNC set, through the real setsid as runc and Docker run an exec), and the kill of its session is only recorded. The run image's Node (node-bin) is
// /opt/mise/installs/node/24.11.1/bin, none while $FAKE_DOCKER_STATE/no-node exists. An app service started with `run -d` is
// kept by name in services, which `ps` lists (with --format, as its service name and image, the image without its digest unless told --no-trunc) and
// `rm` takes from, as a container whose status is
// $FAKE_SERVICE_STATUS (running by default) and whose health, when set, $FAKE_SERVICE_HEALTH; a
// connect from the sandbox to a service's port is refused while $FAKE_DOCKER_STATE/closed-<name>
// exists, and the sandbox has no bash while $FAKE_DOCKER_STATE/no-bash does; a `run -d` fails
// while $FAKE_RUN_FAILS is set, the `rm` of a service while $FAKE_SERVICE_RM_FAILS is, the next
// probe fails as docker does for a restarting sandbox once $FAKE_DOCKER_STATE/probe-restarting
// exists, and `update` is only recorded. An image is held once pulled (image-<name, / as _>); the
// pull of $FAKE_REFUSED_IMAGE fails, and with $FAKE_PULL_SECONDS every pull takes that long.
// `image ls` lists $FAKE_DOCKER_STATE/images, `ps -a` the images in used-images, and `image rm`
// is only recorded. As Docker, `start` refuses a container whose /run/symphony bind source is gone.
const fakeDocker = `#!/bin/sh
state="$FAKE_DOCKER_STATE"
printf '%s\n' "$*" >> "$state/argv"
for argument; do last="$argument"; done
case "$1 $2" in
"container inspect")
  [ -f "$state/container-$last" ] || { echo "Error: No such container: $last" >&2; exit 1; }
  status=$(cat "$state/container-$last")
  health=""
  [ -f "$state/health-$last" ] && health=$(printf ',"Health":{"Status":"%s"}' "$(cat "$state/health-$last")")
  mounts='{"Destination":"/opt/symphony/runners"},{"Destination":"/usr/local/share/mise"}'
  [ -f "$state/no-runners-mount-$last" ] && mounts='{"Destination":"/usr/local/share/mise"}'
  [ -f "$state/no-runtimes-mount-$last" ] && mounts='{"Destination":"/opt/symphony/runners"}'
  mounts="$mounts,{\"Type\":\"volume\",\"Destination\":\"/work\"}"
  [ -f "$state/control-src-$last" ] && mounts="$mounts,{\"Type\":\"bind\",\"Source\":\"$(cat "$state/control-src-$last")\",\"Destination\":\"/run/symphony\"}"
  [ -f "$state/only-workspace-volume-$last" ] || mounts="$mounts,{\"Type\":\"volume\",\"Destination\":\"/home/runner\"},{\"Type\":\"volume\",\"Destination\":\"/tmp\"}"
  image="ghcr.io/tonypine/symphony-run:abc"
  env='"SYMPHONY_PACKAGE_CACHE=http://127.0.0.1:3128/packages"'
  [ -f "$state/no-package-cache-$last" ] && env='"TMPDIR=/tmp"'
  [ -f "$state/image-of-$last" ] && image=$(cat "$state/image-of-$last")
  killed=false
  [ -f "$state/oom-killed-$last" ] && killed=true
  printf '[{"Id":"id-%s","HostConfig":{"CgroupParent":"%s"},"Config":{"Image":"%s","Env":[%s]},"State":{"Status":"%s","OOMKilled":%s%s},"Mounts":[%s],"NetworkSettings":{"Networks":{"%s-net":{"IPAddress":"172.30.0.2"}}}}]\n' "$last" "$(cat "$state/group-of-$last" 2> /dev/null)" "$image" "$env" "$status" "$killed" "$health" "$mounts" "$last"
  exit 0 ;;
"image inspect")
  [ -f "$state/image-$(echo "$last" | tr / _)" ] || { echo "Error: No such image: $last" >&2; exit 1; }
  exit 0 ;;
"image ls") [ -f "$state/images" ] && cat "$state/images"; exit 0 ;;
"image rm"|"import -") exit 0 ;;
"ps -a") [ -f "$state/used-images" ] && cat "$state/used-images"; exit 0 ;;
"network inspect")
  [ -f "$state/network-$last" ] || { echo "Error: network $last not found" >&2; exit 1; }
  echo '[{"IPAM":{"Config":[{"Subnet":"172.30.0.0/16","Gateway":"127.0.0.1"}]}}]'
  exit 0 ;;
"network create") touch "$state/network-$last"; exit 0 ;;
"network rm") rm -f "$state/network-$last"; exit 0 ;;
"volume create"|"volume rm") exit 0 ;;
esac
case "$1" in
top) printf 'PID COMMAND\n1 sleep infinity\n'; cat "$state/runner" 2> /dev/null; [ ! -f "$state/top-fails" ]; exit $? ;;
create)
  name=""; previous=""
  for argument; do [ "$previous" = "--name" ] && name="$argument"; previous="$argument"; done
  [ -n "$name" ] || { echo adapter-box; exit 0; }
  image=""; previous=""
  for argument; do [ "$previous" = "sleep" ] && image="$argument"; previous="$argument"; done
  echo "$image" > "$state/image-of-$name"
  for argument; do case "$argument" in "type=bind,src="*",dst=/run/symphony") control="${argument#type=bind,src=}"; echo "${control%,dst=/run/symphony}" > "$state/control-src-$name" ;; esac; done
  previous=""
  for argument; do [ "$previous" = "--cgroup-parent" ] && echo "$argument" > "$state/group-of-$name"; previous="$argument"; done
  echo created > "$state/container-$name"; exit 0 ;;
kill) echo exited > "$state/container-$last"; exit 0 ;;
cp)
  # A kept folder copied out of a sandbox as a tar on stdout, or into another container from stdin: here its text says
  # where it came from, and each container's copies are kept in copied-<container>. With $FAKE_COPY_FAILS the write fails.
  # As Docker, it reads no container whose control folder, a bind source, is gone.
  if [ "$last" = - ]; then
    from="${2%%:*}"
    [ ! -f "$state/control-src-$from" ] || [ -d "$(cat "$state/control-src-$from")" ] || { echo "Error response from daemon: Could not find the file ${2#*:} in container $from" >&2; exit 1; }
    echo "$2"; exit 0
  fi
  if [ "$2" = - ]; then
    [ -n "$FAKE_COPY_FAILS" ] && { echo "Error response from daemon: $FAKE_COPY_FAILS" >&2; exit 1; }
    echo "$(cat) to $last" >> "$state/copied-${last%%:*}"; exit 0
  fi
  [ -z "$FAKE_CP_SECONDS" ] || exec sleep "$FAKE_CP_SECONDS"; [ -n "$FAKE_ADAPTER" ] || { echo "Error: No such image" >&2; exit 1; }; cp -R "$FAKE_ADAPTER" "$last"; exit 0 ;;
start)
  # As Docker, it refuses a container whose control folder, a bind source, is gone.
  if [ -f "$state/control-src-$last" ] && [ ! -d "$(cat "$state/control-src-$last")" ]; then
    echo "Error response from daemon: invalid mount config for type \"bind\": bind source path does not exist: $(cat "$state/control-src-$last")" >&2; exit 1
  fi
  echo running > "$state/container-$last"; exit 0 ;;
rm)
  case "$*" in *symphony-svc-*) [ -n "$FAKE_SERVICE_RM_FAILS" ] && { echo "Error response from daemon: $FAKE_SERVICE_RM_FAILS" >&2; exit 1; } ;; esac
  for argument; do
    rm -f "$state/container-$argument" "$state/group-of-$argument" "$state/health-$argument" "$state/svc-$argument" "$state/image-of-$argument" "$state/no-runners-mount-$argument" "$state/no-runtimes-mount-$argument" "$state/no-package-cache-$argument" "$state/control-src-$argument" "$state/only-workspace-volume-$argument"
    [ -f "$state/services" ] && { grep -vxF -- "$argument" "$state/services" > "$state/services.new"; mv "$state/services.new" "$state/services"; }
  done
  exit 0 ;;
run)
  case "$*" in *" registry --json "*)
    # mise's registry: pnpm's first backend is aqua, prettier's npm, ripgrep's aqua then cargo;
    # any other name is not in it.
    case "$last" in
    pnpm) echo '{"short":"pnpm","backends":["aqua:pnpm/pnpm","npm:pnpm"]}' ;;
    prettier) echo '{"short":"prettier","backends":["npm:prettier"]}' ;;
    optioned) echo '{"short":"optioned","backends":["aqua:x/y[postinstall=id]"]}' ;;
    *) echo "mise ERROR tool not found in registry: $last" >&2; exit 1 ;;
    esac
    exit 0 ;;
  esac
  case "$*" in *" install --shared "*)
    # A runtime fill: with $FAKE_FILL_FAILS it fails saying so; else, after $FAKE_FILL_SECONDS, it
    # installs each name@version as installs/<name>/<version>.0 (and the link <version>) in the
    # folder mounted at /usr/local/share/mise and leaves a version list in its cache.
    [ -n "$FAKE_FILL_SECONDS" ] && sleep "$FAKE_FILL_SECONDS"
    fresh=""
    for argument; do case "$argument" in *",dst=/usr/local/share/mise") fresh="${argument#type=bind,src=}"; fresh="${fresh%,dst=/usr/local/share/mise}" ;; esac; done
    [ -n "$FAKE_FILL_FAILS" ] && { mkdir -p "$fresh/installs/half"; echo "$FAKE_FILL_FAILS" >&2; exit 1; }
    after=""
    for argument; do
      if [ -n "$after" ]; then
        name="${argument%@*}"; version="${argument##*@}"
        mkdir -p "$fresh/installs/$name/$version.0" "$fresh/cache/$name"
        ln -sfn "./$version.0" "$fresh/installs/$name/$version"
        echo "$version.0" >> "$fresh/cache/$name/remote_versions-fake.msgpack.z"
      fi
      [ "$argument" = "/usr/local/share/mise/installs" ] && after=1
    done
    exit 0 ;;
  esac
  [ -n "$FAKE_RUN_FAILS" ] && { echo "docker: Error response from daemon: $FAKE_RUN_FAILS" >&2; exit 125; }
  name=""; previous=""
  for argument; do [ "$previous" = "--name" ] && name="$argument"; previous="$argument"; done
  echo "$name" >> "$state/services"
  alias=""; previous=""
  for argument; do [ "$previous" = "--network-alias" ] && alias="$argument"; previous="$argument"; done
  echo "$alias $last" > "$state/svc-$name"
  echo "${FAKE_SERVICE_STATUS:-running}" > "$state/container-$name"
  [ -n "$FAKE_SERVICE_HEALTH" ] && echo "$FAKE_SERVICE_HEALTH" > "$state/health-$name"
  exit 0 ;;
version) [ -n "$FAKE_DAEMON_ARCH" ] || { echo "Cannot connect to the Docker daemon" >&2; exit 1; }; echo "$FAKE_DAEMON_ARCH"; exit 0 ;;
pull)
  [ "$last" = "$FAKE_REFUSED_IMAGE" ] && { echo "Error: pull access denied for $last" >&2; exit 1; }
  [ -n "$FAKE_PULL_SECONDS" ] && exec sleep "$FAKE_PULL_SECONDS"
  touch "$state/image-$(echo "$last" | tr / _)"; exit 0 ;;
ps)
  # Every ticket's containers that run, for what each uses, in $state/running.
  case "$*" in *'{{.Label "symphony.ticket"}} {{.ID}}') cat "$state/running" 2> /dev/null; exit $? ;; esac
  [ -f "$state/services" ] || exit 0
  case "$*" in
  *"--no-trunc"*"--format"*) while read -r name; do cat "$state/svc-$name" 2>/dev/null; done < "$state/services" ;;
  *"--format"*) while read -r name; do sed 's/@sha256:.*//' "$state/svc-$name" 2>/dev/null; done < "$state/services" ;;
  *) cat "$state/services" ;;
  esac
  exit 0 ;;
update)
  # An update fails while $state/update-fails exists.
  [ -f "$state/update-fails" ] && { echo "Error response from daemon: cannot update" >&2; exit 1; }
  exit 0 ;;
exec)
  case "$*" in
  *"/dev/tcp/"*)
    # A connect from the sandbox to a service's port: refused while $state/closed-<name> exists, or once
    # when that says "once".
    name=""; previous=""
    for argument; do name="$previous"; previous="$argument"; done
    [ -f "$state/probe-restarting" ] && { rm -f "$state/probe-restarting"; echo "Error response from daemon: Container symphony-sbx is restarting, wait until the container is running" >&2; exit 1; }
    [ -f "$state/no-bash" ] && { echo 'OCI runtime exec failed: exec: "bash": executable file not found in $PATH' >&2; exit 127; }
    [ -f "$state/closed-$name" ] && { [ "$(cat "$state/closed-$name")" = once ] && rm -f "$state/closed-$name"; printf 'bash: connect: Connection refused\nbash: line 1: /dev/tcp/%s/%s: Connection refused\n' "$name" "$last" >&2; exit 1; }
    exit 0 ;;
  *" setsid "*)
    # The adapter's script runs here in an environment like a container's, with a secret in it;
    # $FAKE_ADAPTER_EXEC stands in for the adapter, else the adapter echoes its input.
    while [ "$1" != "setsid" ]; do shift; done
    [ -n "$FAKE_ADAPTER_EXEC" ] || exec cat
    shift; options=""
    while case "$1" in -*) true ;; *) false ;; esac; do options="$options $1"; shift; done
    if [ -z "$FAKE_EXEC_LIKE_RUNC" ]; then
      exec env -i SECRET=leak PATH="$PATH" HOME=/home/runner LC_ALL=C.UTF-8 FAKE_DOCKER_STATE="$state" \
        sh -c "$3" adapter "$5" "$state/adapter.pid" "$7" "$FAKE_ADAPTER_EXEC"
    fi
    # As runc and Docker run an exec: the command starts as a session leader (runc's init calls
    # setsid), and once it exits Docker closes the exec's streams after a grace, even while a
    # process it left behind still holds them.
    streams="$state/exec.$$"; mkdir "$streams"; mkfifo "$streams/in" "$streams/out"
    exec 3<&0
    setsid -w env -i SECRET=leak PATH="$PATH" HOME=/home/runner LC_ALL=C.UTF-8 FAKE_DOCKER_STATE="$state" \
      sh -c 'exec "$@"' leader setsid $options sh -c "$3" adapter "$5" "$state/adapter.pid" "$7" "$FAKE_ADAPTER_EXEC" \
      < "$streams/in" > "$streams/out" &
    main=$!
    cat < "$streams/out" &
    output=$!
    cat <&3 > "$streams/in" &
    input=$!
    exec 3<&-
    wait "$main"
    status=$?
    sleep 0.3
    kill "$input" "$output" 2> /dev/null
    exit "$status" ;;
  *" node-bin "*)
    # The run image's Node, looked for by path: none while $state/no-node exists.
    [ -f "$state/no-node" ] && exit 1
    echo /opt/mise/installs/node/24.11.1/bin; exit 0 ;;
  *" stop SYMPHONY_UI_SESSION="*)
    # The end of an adapter's processes prints those that still run.
    cat "$state/adapter-left" 2> /dev/null; exit 0 ;;
  *" kill "*) exit 0 ;;
  *" rm -rf /home/runner/"*) exit 0 ;;
  *"/memory.current "*"/memory.stat")
    # What the sandbox holds of the host's memory and what it is made of, in $state/memory-use; an app service's, in
    # $state/memory-use-<its container>.
    case "$2" in symphony-svc-*) cat "$state/memory-use-$2" 2> /dev/null; exit $? ;; esac
    cat "$state/memory-use" 2> /dev/null; exit $? ;;
  *"/memory.events")
    # The sandbox's count of what its memory limit did, in $state/memory-events.
    cat "$state/memory-events" 2> /dev/null; exit $? ;;
  *" end-app "*)
    # The adapter's bin/end-app, in the sandbox: $state/end-app says its answer, else it fails.
    cat "$state/end-app" 2> /dev/null && exit 0; echo "android-appium: device offline" >&2; exit 1 ;;
  *" -i "*) cat > "$state/spec"; echo /tmp/tmp.spec; exit 0 ;;
  *" -d "*)
    previous=""
    for argument; do
      [ "$previous" = "-e" ] && echo "$argument=$(printenv "$argument")" >> "$state/exec-env"
      previous="$argument"
    done
    exit 0 ;;
  esac ;;
esac
echo "fake docker: unexpected $*" >&2
exit 1
`

// fakeIptables keeps every command line in $FAKE_DOCKER_STATE/iptables and INPUT's rules in
// rules, as iptables -S prints them: -I INPUT 1 puts a rule first, -C checks one, -D deletes one.
const fakeIptables = `#!/bin/sh
state="$FAKE_DOCKER_STATE"
printf '%s\n' "$*" >> "$state/iptables"
[ "$1" = "-w" ] && shift
touch "$state/rules"
case "$1" in
-C) shift 2; grep -qxF -- "-A INPUT $*" "$state/rules"; exit $? ;;
-I) shift 3; { echo "-A INPUT $*"; cat "$state/rules"; } > "$state/rules.new"; mv "$state/rules.new" "$state/rules"; exit 0 ;;
-D) shift 2; grep -vxF -- "-A INPUT $*" "$state/rules" > "$state/rules.new"; mv "$state/rules.new" "$state/rules"; exit 0 ;;
-S) echo "-P INPUT ACCEPT"; cat "$state/rules"; exit 0 ;;
esac
echo "fake iptables: unexpected $*" >&2
exit 2
`

// fakeSystemctl keeps every command line in $FAKE_DOCKER_STATE/systemctl, and fails while $FAKE_DOCKER_STATE/no-systemd
// exists.
const fakeSystemctl = `#!/bin/sh
printf '%s\n' "$*" >> "$FAKE_DOCKER_STATE/systemctl"
[ -f "$FAKE_DOCKER_STATE/no-systemd" ] && { echo "System has not been booted with systemd" >&2; exit 1; }
exit 0
`

type fixture struct {
	driver  *Driver
	proxy   *egress.Proxy
	state   string
	control string
}

func setup(t *testing.T) fixture {
	t.Helper()
	bin := t.TempDir()
	if err := os.WriteFile(filepath.Join(bin, "docker"), []byte(fakeDocker), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(bin, "fake-iptables"), []byte(fakeIptables), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(bin, "fake-systemctl"), []byte(fakeSystemctl), 0o755); err != nil {
		t.Fatal(err)
	}
	t.Setenv("PATH", bin+string(os.PathListSeparator)+os.Getenv("PATH"))
	state := t.TempDir()
	t.Setenv("FAKE_DOCKER_STATE", state)
	// A Unix socket's path is short: macOS's temporary folders are too deep for one.
	control, err := os.MkdirTemp(shortTempRoot(), "sbx")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { os.RemoveAll(control) })
	proxy := egress.New(log.New(io.Discard, "", 0))
	t.Cleanup(func() { proxy.Close() })
	driver := New(proxy)
	driver.ControlRoot = control
	driver.AdapterRoot = filepath.Join(t.TempDir(), "adapters")
	driver.RunnerRoot = filepath.Join(t.TempDir(), "runners")
	driver.RuntimeRoot = filepath.Join(t.TempDir(), "runtimes")
	driver.StateRoot = filepath.Join(t.TempDir(), "state")
	driver.ProxyPort = 0
	// Never the host's own firewall in a test.
	driver.Firewall = filepath.Join(bin, "fake-iptables")
	driver.Systemctl = filepath.Join(bin, "fake-systemctl")
	driver.ControlGroups = t.TempDir()
	return fixture{driver: driver, proxy: proxy, state: state, control: control}
}

func (f fixture) commandLines(t *testing.T) []string {
	t.Helper()
	data, err := os.ReadFile(filepath.Join(f.state, "argv"))
	if err != nil {
		t.Fatal(err)
	}
	return strings.Split(strings.TrimSpace(string(data)), "\n")
}

// linesStarting are the command lines that start with prefix.
func (f fixture) linesStarting(t *testing.T, prefix string) []string {
	t.Helper()
	var lines []string
	for _, line := range f.commandLines(t) {
		if strings.HasPrefix(line, prefix) {
			lines = append(lines, line)
		}
	}
	return lines
}

// sandboxScripts are the scripts run in the ticket's container as its user, but the look for the
// run image's Node each adapter's launch makes first.
func (f fixture) sandboxScripts(t *testing.T) []string {
	t.Helper()
	launched := strings.Join(f.linesStarting(t, "exec -i -u runner -w "), "\n")
	return slices.DeleteFunc(f.linesStarting(t, "exec -u runner symphony-sbx-formbricks-SY-1 sh -c "), func(line string) bool {
		// The end of a session of the test before this one, which finds docker where this one put it.
		_, mark, isEnd := strings.Cut(line, " stop "+uisession.SessionMark+"=")
		return strings.Contains(line, " node-bin ") || (isEnd && !strings.Contains(launched, " "+mark+" "))
	})
}

const specJSON = `{
  "protocol": 1,
  "run_id": "run-1",
  "ticket": {"repo_key": "formbricks", "issue_id": "SY-1", "identifier": "SY-1"},
  "image": "ghcr.io/tonypine/symphony-run:abc",
  "limits": {"cpus": 2, "memory_mb": 4096},
  "egress": ["cdn.example.com"],
  "credentials": ["CLAUDE_CODE_OAUTH_TOKEN"],
  "api_url": "https://symphony.tail.ts.net/api/v1/runs/run-1",
  "app_service_images": ["postgres:16", "redis:latest"],
  "manifest": {"version": 5, "toolchain": {"runtimes": {"node": "24"}, "secrets": ["DATABASE_URL"], "network": ["registry.example.com"]}}
}`

func parsedSpec(t *testing.T) sandbox.Spec {
	t.Helper()
	spec, err := sandbox.ParseSpec([]byte(specJSON))
	if err != nil {
		t.Fatal(err)
	}
	return spec
}

func TestCreateMakesTheContainerWithItsLimitsNetworkAndVolumeOnce(t *testing.T) {
	f := setup(t)
	f.driver.AgentProgram = "/usr/local/bin/symphony-agent"
	ctx := context.Background()

	first, err := f.driver.Create(ctx, parsedSpec(t))
	if err != nil {
		t.Fatal(err)
	}
	second, err := f.driver.Create(ctx, parsedSpec(t))
	if err != nil {
		t.Fatal(err)
	}
	if first != second || first.Key != "formbricks-SY-1" {
		t.Fatalf("sandboxes %+v %+v", first, second)
	}

	creates := f.linesStarting(t, "create ")
	if len(creates) != 1 {
		t.Fatalf("create ran %d times: %v", len(creates), f.commandLines(t))
	}
	create := creates[0]
	for _, want := range []string{
		"--name symphony-sbx-formbricks-SY-1 ",
		"--cpus 2 ",
		"--memory 4096m ",
		"--shm-size 1g ",
		"--network symphony-sbx-formbricks-SY-1-net ",
		"--mount type=volume,src=symphony-sbx-formbricks-SY-1-work,dst=/work ",
		"--mount type=volume,src=symphony-sbx-formbricks-SY-1-home,dst=/home/runner ",
		"--mount type=volume,src=symphony-sbx-formbricks-SY-1-tmp,dst=/tmp ",
		"--mount type=bind,src=" + filepath.Join(f.control, "formbricks-SY-1") + ",dst=/run/symphony ",
		"--mount type=bind,src=" + f.driver.AdapterRoot + ",dst=/opt/symphony/adapters,readonly ",
		"--mount type=bind,src=" + f.driver.RunnerRoot + ",dst=/opt/symphony/runners,readonly ",
		"--mount type=bind,src=/usr/local/bin/symphony-agent,dst=/usr/local/bin/symphony-build,readonly ",
		"-e HTTPS_PROXY=http://127.0.0.1:",
		"-e NO_PROXY=localhost,127.0.0.1,::1,[::1] -e no_proxy=localhost,127.0.0.1,::1,[::1] -e NODE_USE_ENV_PROXY=1 ",
		"-e SYMPHONY_PACKAGE_CACHE=http://127.0.0.1:",
		"-e TMPDIR=/tmp ",
		"--pull never ",
		"ghcr.io/tonypine/symphony-run:abc infinity",
	} {
		if !strings.Contains(create+" ", want) {
			t.Errorf("create lacks %q: %s", want, create)
		}
	}
	if strings.Contains(create, "CLAUDE") || strings.Contains(create, "SYMPHONY_RUN_TOKEN") || strings.Contains(create, "DATABASE_URL") {
		t.Fatalf("a credential is in the container's config: %s", create)
	}
	networks := f.linesStarting(t, "network create ")
	if len(networks) != 1 || !strings.Contains(networks[0], "--internal") {
		t.Fatalf("network create %v", networks)
	}
	if starts := f.linesStarting(t, "start "); len(starts) != 1 {
		t.Fatalf("start %v", starts)
	}

	// The proxy lets the container reach its allowlist and nothing else.
	for target, want := range map[string]bool{
		"api.anthropic.com:443":        true,
		"symphony.tail.ts.net:443":     true,
		"registry.npmjs.org:443":       true,
		"registry.example.com:443":     true,
		"cdn.example.com:443":          true,
		"example.com:443":              false,
		"repo.hex.pm:443":              false,
		"api.anthropic.com:443 ignore": false,
	} {
		if got := f.proxy.Allows("172.30.0.2", target); got != want {
			t.Errorf("%s: %v", target, got)
		}
	}
	if f.proxy.Allows("172.30.0.3", "api.anthropic.com:443") {
		t.Error("another source is allowed")
	}
}

// A Symphony with its own CA: every sandbox reads the bundle of the system's roots and that CA, and
// its runner's calls trust it. With none, the run image's bundle, as before.
func TestASandboxWithAReservationKeepsItAndUsesNoSwap(t *testing.T) {
	f := setup(t)
	ctx := context.Background()
	spec := parsedSpec(t)
	spec.Limits.MemoryReservationMB = 2048
	if _, err := f.driver.Create(ctx, spec); err != nil {
		t.Fatal(err)
	}
	if create := f.linesStarting(t, "create ")[0]; !strings.Contains(create, " --cpus 2 --memory 4096m --memory-swap 4096m --memory-reservation 2048m --cgroup-parent symphonyruns.slice --oom-score-adj 500 ") {
		t.Fatalf("create %s", create)
	}

	// The limits may have changed by the ticket's next run: its sandbox and its services follow.
	spec.Limits.MemoryMB, spec.Limits.MemoryReservationMB = 6144, 1024
	if _, err := f.driver.Create(ctx, spec); err != nil {
		t.Fatal(err)
	}
	if updates := f.linesStarting(t, "update "); len(updates) != 1 || updates[0] != "update --cpus 2 --memory 6144m --memory-swap 6144m --memory-reservation 1024m symphony-sbx-formbricks-SY-1" {
		t.Fatalf("sized %q", updates)
	}
	if limits := (ticketServices{driver: f.driver, ticket: "formbricks-SY-1"}).now().limits; limits != spec.Limits {
		t.Fatalf("the services' limits %+v", limits)
	}
}

func TestASandboxSaysTheSystemKilledAProcessOfItForItsMemory(t *testing.T) {
	f := setup(t)
	ctx := context.Background()
	box, err := f.driver.Create(ctx, parsedSpec(t))
	if err != nil {
		t.Fatal(err)
	}
	count := func(events string) {
		if err := os.WriteFile(filepath.Join(f.state, "memory-events"), []byte(events), 0o644); err != nil {
			t.Fatal(err)
		}
	}

	wants := func(want sandbox.MemoryStop) {
		t.Helper()
		if stop, stopped := f.driver.StoppedForMemory(ctx, box); stop != want || stopped != (want.UsedMB > 0) {
			t.Fatalf("stopped %v %+v, want %+v", stopped, stop, want)
		}
	}

	// A kill of an earlier run of the ticket is not this run's.
	count("low 0\noom 1\noom_kill 1\noom_group_kill 0\n")
	f.driver.startCountingMemoryKills(ctx, box.Key)
	wants(sandbox.MemoryStop{})
	count("low 0\noom 2\noom_kill 2\noom_group_kill 0\n")
	wants(sandbox.MemoryStop{UsedMB: 4096})

	// A sandbox that can't say, at either end, says nothing.
	count("nothing here\n")
	wants(sandbox.MemoryStop{})
	f.driver.startCountingMemoryKills(ctx, box.Key)
	count("oom_kill 3\n")
	wants(sandbox.MemoryStop{})
}

func TestCreateMountsSymphonysCABundleOnlyWhenThereIsOne(t *testing.T) {
	f := setup(t)
	if _, err := f.driver.Create(context.Background(), parsedSpec(t)); err != nil {
		t.Fatal(err)
	}
	if create := f.linesStarting(t, "create ")[0]; strings.Contains(create, "ca-bundle") || strings.Contains(create, "SSL_CERT_FILE") {
		t.Fatalf("a bundle with no CA: %s", create)
	}

	g := setup(t)
	g.driver.CABundle = "/etc/symphony-agent/ca-bundle.pem"
	if _, err := g.driver.Create(context.Background(), parsedSpec(t)); err != nil {
		t.Fatal(err)
	}
	create := g.linesStarting(t, "create ")[0] + " "
	for _, want := range []string{
		"--mount type=bind,src=/etc/symphony-agent/ca-bundle.pem,dst=/opt/symphony/ca-bundle.pem,readonly ",
		"-e SSL_CERT_FILE=/opt/symphony/ca-bundle.pem -e HEX_CACERTS_PATH=/opt/symphony/ca-bundle.pem -e NODE_EXTRA_CA_CERTS=/opt/symphony/ca-bundle.pem -e GIT_SSL_CAINFO=/opt/symphony/ca-bundle.pem ",
	} {
		if !strings.Contains(create, want) {
			t.Errorf("create lacks %q: %s", want, create)
		}
	}
}

func TestCreateMakesAgainASandboxMadeBeforeTheRunnerCacheWasMounted(t *testing.T) {
	f := setup(t)
	ctx := context.Background()
	if _, err := f.driver.Create(ctx, parsedSpec(t)); err != nil {
		t.Fatal(err)
	}
	_ = os.WriteFile(filepath.Join(f.state, "no-runners-mount-symphony-sbx-formbricks-SY-1"), nil, 0o644)
	if _, err := f.driver.Create(ctx, parsedSpec(t)); err != nil {
		t.Fatal(err)
	}
	if creates := f.linesStarting(t, "create "); len(creates) != 2 {
		t.Fatalf("creates %v", creates)
	}
}

// An older agent's sandbox has no package cache, and may mount a per-lockfile folder that is gone: it is made again.
func TestCreateMakesAgainASandboxMadeBeforeThePackageCache(t *testing.T) {
	f := setup(t)
	ctx := context.Background()
	if _, err := f.driver.Create(ctx, parsedSpec(t)); err != nil {
		t.Fatal(err)
	}
	_ = os.WriteFile(filepath.Join(f.state, "container-symphony-sbx-formbricks-SY-1"), []byte("exited"), 0o644)
	_ = os.WriteFile(filepath.Join(f.state, "no-package-cache-symphony-sbx-formbricks-SY-1"), nil, 0o644)
	if _, err := f.driver.Create(ctx, parsedSpec(t)); err != nil {
		t.Fatal(err)
	}
	if creates, volumesRemoved := f.linesStarting(t, "create "), f.linesStarting(t, "volume rm "); len(creates) != 2 || len(volumesRemoved) != 0 {
		t.Fatalf("creates %v, volumes removed %v", creates, volumesRemoved)
	}
}

func TestTheLockfileCachesOfAnOlderAgentAreRemovedAndNothingElse(t *testing.T) {
	hash := strings.Repeat("0a", 32)
	root := filepath.Join(t.TempDir(), "symphony")
	if err := RemoveLockfileCaches(root); err != nil {
		t.Fatalf("with none: %v", err)
	}
	if err := os.MkdirAll(filepath.Join(root, hash, "left"), 0o777); err != nil {
		t.Fatal(err)
	}
	if err := os.Mkdir(filepath.Join(root, "adapters"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := RemoveLockfileCaches(root); err != nil {
		t.Fatal(err)
	}
	if left, err := os.ReadDir(root); err != nil || len(left) != 1 || left[0].Name() != "adapters" {
		t.Fatalf("left %v, %v", left, err)
	}
	if err := os.Remove(filepath.Join(root, "adapters")); err != nil {
		t.Fatal(err)
	}
	if err := RemoveLockfileCaches(root); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(root); !os.IsNotExist(err) {
		t.Fatalf("the empty folder stays: %v", err)
	}
}

func TestCreateMakesAgainASandboxMadeFromAnotherImageAndKeepsItsWorkspace(t *testing.T) {
	f := setup(t)
	ctx := context.Background()
	if _, err := f.driver.Create(ctx, parsedSpec(t)); err != nil {
		t.Fatal(err)
	}
	// The sandbox was made from an older run image, and a newer one is the run's.
	_ = os.WriteFile(filepath.Join(f.state, "image-of-symphony-sbx-formbricks-SY-1"), []byte("ghcr.io/tonypine/symphony-run:old\n"), 0o644)
	if _, err := f.driver.Create(ctx, parsedSpec(t)); err != nil {
		t.Fatal(err)
	}
	if removed := f.linesStarting(t, "rm -f symphony-sbx-"); len(removed) != 1 || removed[0] != "rm -f symphony-sbx-formbricks-SY-1" {
		t.Fatalf("removed %q", removed)
	}
	if volumesRemoved := f.linesStarting(t, "volume rm "); len(volumesRemoved) != 0 {
		t.Fatalf("the workspace volume went: %q", volumesRemoved)
	}
	creates := f.linesStarting(t, "create ")
	if len(creates) != 2 || !strings.Contains(creates[1], " ghcr.io/tonypine/symphony-run:abc infinity") {
		t.Fatalf("creates %v", creates)
	}
	// The runner clones into the volume, so the new container finds the ticket's work there.
	if !strings.Contains(creates[1], "--mount type=volume,src=symphony-sbx-formbricks-SY-1-work,dst=/work ") || !strings.Contains(creates[1], " -e SYMPHONY_WORKSPACE=/work ") {
		t.Fatalf("creates %v", creates)
	}
}

func TestCreateKeepsASandboxFromAnotherImageWhileItsRunnerStillAnswers(t *testing.T) {
	f := setup(t)
	ctx := context.Background()
	if _, err := f.driver.Create(ctx, parsedSpec(t)); err != nil {
		t.Fatal(err)
	}
	_ = os.WriteFile(filepath.Join(f.state, "image-of-symphony-sbx-formbricks-SY-1"), []byte("ghcr.io/tonypine/symphony-run:old\n"), 0o644)
	// The agent restarted under a live run: its runner still answers on the control socket.
	listen(t, f, "formbricks-SY-1")
	if _, err := f.driver.Create(ctx, parsedSpec(t)); err != nil {
		t.Fatal(err)
	}
	if creates := f.linesStarting(t, "create "); len(creates) != 1 {
		t.Fatalf("creates %v", creates)
	}
}

func TestCreateStartsAStoppedSandboxAgain(t *testing.T) {
	f := setup(t)
	ctx := context.Background()
	if _, err := f.driver.Create(ctx, parsedSpec(t)); err != nil {
		t.Fatal(err)
	}
	_ = os.WriteFile(filepath.Join(f.state, "container-symphony-sbx-formbricks-SY-1"), []byte("exited"), 0o644)
	if _, err := f.driver.Create(ctx, parsedSpec(t)); err != nil {
		t.Fatal(err)
	}
	if creates, starts := f.linesStarting(t, "create "), f.linesStarting(t, "start "); len(creates) != 1 || len(starts) != 2 {
		t.Fatalf("creates %v starts %v", creates, starts)
	}
}

// restarted is a driver as the agent has one once it started again: f.driver's roots, nothing else.
func (f fixture) restarted() *Driver {
	driver := New(f.proxy)
	driver.ControlRoot, driver.AdapterRoot = f.driver.ControlRoot, f.driver.AdapterRoot
	driver.RunnerRoot, driver.RuntimeRoot, driver.StateRoot = f.driver.RunnerRoot, f.driver.RuntimeRoot, f.driver.StateRoot
	driver.ProxyPort, driver.Firewall = f.driver.ProxyPort, f.driver.Firewall
	return driver
}

// The host restarted: /run, a tmpfs, lost the stopped sandbox's control folder, which Docker needs to
// start it. The agent makes it again, as at creation, and serves the sandbox's agent socket in it.
func TestCreateRemakesTheControlFolderOfAStoppedSandbox(t *testing.T) {
	f := setup(t)
	ctx := context.Background()
	if _, err := f.driver.Create(ctx, parsedSpec(t)); err != nil {
		t.Fatal(err)
	}
	_ = os.WriteFile(filepath.Join(f.state, "container-symphony-sbx-formbricks-SY-1"), []byte("exited"), 0o644)
	folder := filepath.Join(f.control, "formbricks-SY-1")
	if err := os.RemoveAll(folder); err != nil {
		t.Fatal(err)
	}
	if _, err := f.restarted().Create(ctx, parsedSpec(t)); err != nil {
		t.Fatal(err)
	}
	if creates, starts := f.linesStarting(t, "create "), f.linesStarting(t, "start "); len(creates) != 1 || len(starts) != 2 {
		t.Fatalf("creates %v starts %v", creates, starts)
	}
	info, err := os.Stat(folder)
	if err != nil || !info.IsDir() || info.Mode().Perm() != 0o777 {
		t.Fatalf("the control folder: %v, %v", info, err)
	}
	if socket, err := os.Stat(filepath.Join(folder, agentSocket)); err != nil || socket.Mode()&os.ModeSocket == 0 {
		t.Fatalf("the agent socket: %v, %v", socket, err)
	}
}

func TestCreateGivesASandboxItFindsItsSlotBackAndRemovesLeftOverServices(t *testing.T) {
	f := setup(t)
	ctx := context.Background()
	if _, err := f.driver.Create(ctx, parsedSpec(t)); err != nil {
		t.Fatal(err)
	}
	// An earlier run's services were left up, the sandbox on the other half of its slot.
	if err := os.WriteFile(filepath.Join(f.state, "services"), []byte("symphony-svc-formbricks-SY-1-postgres\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	if updates := f.linesStarting(t, "update "); len(updates) != 0 {
		t.Fatalf("a new sandbox was sized again: %q", updates)
	}
	if _, err := f.driver.Create(ctx, parsedSpec(t)); err != nil {
		t.Fatal(err)
	}
	if removed := f.linesStarting(t, "rm -f "); len(removed) != 1 || removed[0] != "rm -f -v symphony-svc-formbricks-SY-1-postgres" {
		t.Fatalf("removed %q", removed)
	}
	if updates := f.linesStarting(t, "update "); len(updates) != 1 || updates[0] != "update --cpus 2 --memory 4096m symphony-sbx-formbricks-SY-1" {
		t.Fatalf("sandbox sized %q", updates)
	}
}

func TestCreateLeavesTheServicesOfARunWhoseRunnerStillAnswers(t *testing.T) {
	f := setup(t)
	ctx := context.Background()
	if _, err := f.driver.Create(ctx, parsedSpec(t)); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(f.state, "services"), []byte("symphony-svc-formbricks-SY-1-postgres\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	// The agent restarted under a live run: its runner still answers on the control socket.
	listen(t, f, "formbricks-SY-1")
	if _, err := f.driver.Create(ctx, parsedSpec(t)); err != nil {
		t.Fatal(err)
	}
	if removed := f.linesStarting(t, "rm -f "); len(removed) != 0 {
		t.Fatalf("removed a live run's services: %q", removed)
	}
	if updates := f.linesStarting(t, "update "); len(updates) != 0 {
		t.Fatalf("resized a live run's sandbox: %q", updates)
	}
}

func TestRemoveUpdatesNoLimitsAndRemovesTheRestWhenAServiceWillNotGo(t *testing.T) {
	f := setup(t)
	ctx := context.Background()
	box, err := f.driver.Create(ctx, parsedSpec(t))
	if err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(f.state, "services"), []byte("symphony-svc-formbricks-SY-1-postgres\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	t.Setenv("FAKE_SERVICE_RM_FAILS", "removal of container is already in progress")
	err = f.driver.Remove(ctx, box)
	if err == nil || !strings.Contains(err.Error(), "removing the app services") {
		t.Fatalf("error %v", err)
	}
	if updates := f.linesStarting(t, "update "); len(updates) != 0 {
		t.Fatalf("a removal resized the sandbox: %q", updates)
	}
	for _, want := range []string{"rm -f -v symphony-sbx-formbricks-SY-1", "network rm symphony-sbx-formbricks-SY-1-net", "volume rm symphony-sbx-formbricks-SY-1-work"} {
		if len(f.linesStarting(t, want)) != 1 {
			t.Fatalf("no %q in %q", want, f.commandLines(t))
		}
	}
	if _, err := os.Stat(filepath.Join(f.control, box.Key)); !os.IsNotExist(err) {
		t.Fatalf("control folder left: %v", err)
	}
}

func TestStartRunnerWritesTheSpecAndPassesCredentialsOnlyThroughTheExecEnvironment(t *testing.T) {
	f := setup(t)
	ctx := context.Background()
	box, err := f.driver.Create(ctx, parsedSpec(t))
	if err != nil {
		t.Fatal(err)
	}
	start := sandbox.RunStart{
		Spec:              []byte(specJSON),
		Env:               map[string]string{"SYMPHONY_RUN_TOKEN": "rt-value", "CLAUDE_CODE_OAUTH_TOKEN": "sk-value", "DATABASE_URL": "pg-value"},
		RunnerTree:        runnerTree,
		ClaudeCodeVersion: "2.1.337",
	}
	if err := f.driver.StartRunner(ctx, box, start); err != nil {
		t.Fatal(err)
	}

	written, _ := os.ReadFile(filepath.Join(f.state, "spec"))
	if string(written) != specJSON {
		t.Fatalf("spec written %q", written)
	}
	writes := f.linesStarting(t, "exec -i ")
	if len(writes) != 1 || !strings.Contains(writes[0], "umask 077") {
		t.Fatalf("spec write %v", writes)
	}

	runs := f.linesStarting(t, "exec -d ")
	if len(runs) != 1 {
		t.Fatalf("exec -d %v", runs)
	}
	want := "exec -d -e CLAUDE_CODE_OAUTH_TOKEN -e DATABASE_URL -e SYMPHONY_RUN_TOKEN symphony-sbx-formbricks-SY-1 sh -c " +
		runnerScript + " runner /opt/symphony/runners/" + runnerTree + " /opt/symphony/runners/claude-code-2.1.337 start --spec /tmp/tmp.spec --control /run/symphony/control.sock"
	if runs[0] != want {
		t.Fatalf("exec -d\n got %s\nwant %s", runs[0], want)
	}
	for _, line := range f.commandLines(t) {
		if strings.Contains(line, "-value") {
			t.Fatalf("a credential's value is on a command line: %s", line)
		}
	}
	env, _ := os.ReadFile(filepath.Join(f.state, "exec-env"))
	if string(env) != "CLAUDE_CODE_OAUTH_TOKEN=sk-value\nDATABASE_URL=pg-value\nSYMPHONY_RUN_TOKEN=rt-value\n" {
		t.Fatalf("exec env %q", env)
	}
}

func TestStartRunnerRefusesAVariableNameThatIsNotOne(t *testing.T) {
	f := setup(t)
	box, _ := f.driver.Create(context.Background(), parsedSpec(t))
	err := f.driver.StartRunner(context.Background(), box, sandbox.RunStart{Spec: []byte(specJSON), Env: map[string]string{"A B": "x"}, RunnerTree: runnerTree, ClaudeCodeVersion: "2.1.337"})
	if err == nil || len(f.linesStarting(t, "exec -d ")) != 0 {
		t.Fatalf("err %v", err)
	}
}

func TestStartRunnerRefusesARunnerTreeThatIsNotOne(t *testing.T) {
	f := setup(t)
	box, _ := f.driver.Create(context.Background(), parsedSpec(t))
	for _, tree := range []string{"", "../etc", strings.Repeat("g", 40)} {
		err := f.driver.StartRunner(context.Background(), box, sandbox.RunStart{Spec: []byte(specJSON), RunnerTree: tree, ClaudeCodeVersion: "2.1.337"})
		if err == nil {
			t.Errorf("tree %q started", tree)
		}
	}
	for _, version := range []string{"", "../etc", "latest"} {
		err := f.driver.StartRunner(context.Background(), box, sandbox.RunStart{Spec: []byte(specJSON), RunnerTree: runnerTree, ClaudeCodeVersion: version})
		if err == nil {
			t.Errorf("Claude Code %q started", version)
		}
	}
	if runs := f.linesStarting(t, "exec -"); len(runs) != 0 {
		t.Fatalf("exec %v", runs)
	}
}

func TestPruneImagesRemovesOnlyTheRunImagesNoContainerUsesAndKeepDoesNotName(t *testing.T) {
	f := setup(t)
	write := func(name string, lines ...string) {
		if err := os.WriteFile(filepath.Join(f.state, name), []byte(strings.Join(lines, "\n")+"\n"), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	write("images", RunImageRepository+":kept", RunImageRepository+":used", RunImageRepository+":old", RunImageRepository+":<none>")
	write("used-images", RunImageRepository+":used", "postgres:16")

	if err := f.driver.PruneImages(context.Background(), []string{RunImageRepository + ":kept"}); err != nil {
		t.Fatal(err)
	}
	removed := f.linesStarting(t, "image rm ")
	if len(removed) != 1 || removed[0] != "image rm "+RunImageRepository+":old" {
		t.Fatalf("removed %v", removed)
	}
}

// runnerTree is the tree of the runner release a test run starts.
var runnerTree = strings.Repeat("a", 40)

// listen is the runner's control socket in the ticket's folder: it answers the lines it reads.
func listen(t *testing.T, f fixture, ticket string) <-chan string {
	t.Helper()
	dir := filepath.Join(f.control, ticket)
	if err := os.MkdirAll(dir, 0o700); err != nil {
		t.Fatal(err)
	}
	listener, err := net.Listen("unix", filepath.Join(dir, "control.sock"))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { listener.Close() })
	lines := make(chan string, 8)
	go func() {
		for {
			connection, err := listener.Accept()
			if err != nil {
				return
			}
			scanner := bufio.NewScanner(connection)
			for scanner.Scan() {
				lines <- scanner.Text()
			}
			connection.Close()
		}
	}()
	return lines
}

func receive(t *testing.T, lines <-chan string) string {
	t.Helper()
	select {
	case line := <-lines:
		return line
	case <-time.After(2 * time.Second):
		t.Fatal("nothing reached the control socket")
		return ""
	}
}

func TestDeliverWritesOneLineOfJSONToTheControlSocket(t *testing.T) {
	f := setup(t)
	lines := listen(t, f, "formbricks-SY-1")
	box := sandbox.Sandbox{Key: "formbricks-SY-1"}
	answer := sandbox.ControlMessage{Type: sandbox.ControlAnswer, QuestionID: "q-1", Answer: json.RawMessage(`{"text":"yes","option":null,"label":"Yes"}`)}
	if err := f.driver.Deliver(context.Background(), box, answer); err != nil {
		t.Fatal(err)
	}
	if line := receive(t, lines); line != `{"type":"answer","question_id":"q-1","answer":{"text":"yes","option":null,"label":"Yes"}}` {
		t.Fatalf("line %s", line)
	}

	if err := f.driver.Stop(context.Background(), box); err != nil {
		t.Fatal(err)
	}
	if line := receive(t, lines); line != `{"type":"stop"}` {
		t.Fatalf("stop line %s", line)
	}
	if _, err := os.Stat(filepath.Join(f.state, "argv")); !os.IsNotExist(err) {
		t.Fatalf("stop ran docker %v: it keeps the sandbox", f.commandLines(t))
	}

	// Another ticket's socket in the place of this one's, of the same user: nothing is said to it.
	others := listen(t, f, "formbricks-SY-2")
	control := filepath.Join(f.control, "formbricks-SY-1", "control.sock")
	if err := os.Remove(control); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(filepath.Join(f.control, "formbricks-SY-2", "control.sock"), control); err != nil {
		t.Fatal(err)
	}
	if err := f.driver.Deliver(context.Background(), box, answer); err == nil {
		t.Fatal("delivered through a link")
	}
	select {
	case line := <-others:
		t.Fatalf("another ticket was told %s", line)
	case <-time.After(200 * time.Millisecond):
	}
}

func TestDeliverWithoutARunnerFailsAndStopIsDone(t *testing.T) {
	f := setup(t)
	box := sandbox.Sandbox{Key: "formbricks-SY-1"}
	if err := f.driver.Deliver(context.Background(), box, sandbox.ControlMessage{Type: sandbox.ControlStop}); err == nil {
		t.Fatal("delivered to no runner")
	}
	if err := f.driver.Stop(context.Background(), box); err != nil {
		t.Fatalf("stop with no runner: %v", err)
	}
}

func TestRemoveCancelsTheRunnerAndDeletesTheContainerNetworkVolumesAndFolder(t *testing.T) {
	f := setup(t)
	ctx := context.Background()
	box, err := f.driver.Create(ctx, parsedSpec(t))
	if err != nil {
		t.Fatal(err)
	}
	lines := listen(t, f, box.Key)
	if err := f.driver.Remove(ctx, box); err != nil {
		t.Fatal(err)
	}
	if line := receive(t, lines); line != `{"type":"cancel"}` {
		t.Fatalf("line %s", line)
	}
	for _, want := range []string{
		"rm -f -v symphony-sbx-formbricks-SY-1",
		"network rm symphony-sbx-formbricks-SY-1-net",
		"rm -f symphony-sbx-formbricks-SY-1-carrier",
		"volume rm symphony-sbx-formbricks-SY-1-work",
		"volume rm symphony-sbx-formbricks-SY-1-home",
		"volume rm symphony-sbx-formbricks-SY-1-tmp",
	} {
		if len(f.linesStarting(t, want)) != 1 {
			t.Errorf("no %q in %v", want, f.commandLines(t))
		}
	}
	if _, err := os.Stat(filepath.Join(f.control, box.Key)); !os.IsNotExist(err) {
		t.Fatal("the control folder is still there")
	}
	if f.proxy.Allows("172.30.0.2", "api.anthropic.com:443") {
		t.Fatal("the removed sandbox still reaches out")
	}
	// Removing what is gone is done.
	if err := f.driver.Remove(ctx, box); err != nil {
		t.Fatal(err)
	}
	if state, err := f.driver.Health(ctx, box); err != nil || state != sandbox.StateMissing {
		t.Fatalf("health %s %v", state, err)
	}
}

func TestHealthIsTheContainerAndTheRunner(t *testing.T) {
	f := setup(t)
	ctx := context.Background()
	box := sandbox.Sandbox{Key: "formbricks-SY-1"}
	if state, err := f.driver.Health(ctx, box); err != nil || state != sandbox.StateMissing {
		t.Fatalf("missing: %s %v", state, err)
	}
	if _, err := f.driver.Create(ctx, parsedSpec(t)); err != nil {
		t.Fatal(err)
	}
	if state, _ := f.driver.Health(ctx, box); state != sandbox.StateIdle {
		t.Fatalf("idle: %s", state)
	}
	// A runner whose socket refuses, on a paused or busy machine, is still there: its process says so.
	runner := filepath.Join(f.state, "runner")
	_ = os.WriteFile(runner, []byte("7 /opt/symphony/runner --control "+controlDir+"/"+controlSocket+"\n"), 0o644)
	if state, err := f.driver.Health(ctx, box); err != nil || state != sandbox.StateRunning {
		t.Fatalf("a runner that refuses: %s %v", state, err)
	}
	// Whether it is there cannot be asked: nothing is said of it, so no run is told gone.
	topFails := filepath.Join(f.state, "top-fails")
	_ = os.WriteFile(topFails, nil, 0o644)
	if state, err := f.driver.Health(ctx, box); err == nil {
		t.Fatalf("a container that does not answer: %s", state)
	}
	_ = os.Remove(topFails)
	_ = os.Remove(runner)
	listen(t, f, box.Key)
	if state, _ := f.driver.Health(ctx, box); state != sandbox.StateRunning {
		t.Fatalf("running: %s", state)
	}
	_ = os.WriteFile(filepath.Join(f.state, "container-symphony-sbx-formbricks-SY-1"), []byte("exited"), 0o644)
	if state, _ := f.driver.Health(ctx, box); state != sandbox.StateStopped {
		t.Fatalf("stopped: %s", state)
	}
}

func TestASandboxNameMustBeSafe(t *testing.T) {
	f := setup(t)
	for _, ticket := range []string{"", "../etc", "a/b", "-x", "a b"} {
		if _, err := f.driver.Health(context.Background(), sandbox.Sandbox{Key: ticket}); err == nil {
			t.Errorf("%q accepted", ticket)
		}
	}
}

func (f fixture) rules(t *testing.T) []string {
	t.Helper()
	data, _ := os.ReadFile(filepath.Join(f.state, "rules"))
	text := strings.TrimSpace(string(data))
	if text == "" {
		return nil
	}
	return strings.Split(text, "\n")
}

func TestTheSandboxNetworkReachesTheHostOnlyAtTheProxy(t *testing.T) {
	f := setup(t)
	ctx := context.Background()
	if _, err := f.driver.Create(ctx, parsedSpec(t)); err != nil {
		t.Fatal(err)
	}
	if _, err := f.driver.Create(ctx, parsedSpec(t)); err != nil {
		t.Fatal(err)
	}
	rules := f.rules(t)
	if len(rules) != 2 {
		t.Fatalf("rules %v", rules)
	}
	accept, drop := rules[0], rules[1]
	port := strings.TrimPrefix(f.linesStarting(t, "create ")[0][strings.Index(f.linesStarting(t, "create ")[0], "HTTPS_PROXY=http://127.0.0.1:"):], "HTTPS_PROXY=http://127.0.0.1:")
	port = strings.Fields(port)[0]
	if accept != "-A INPUT -s 172.30.0.0/16 -d 127.0.0.1 -p tcp --dport "+port+" -m comment --comment symphony-sbx-formbricks-SY-1 -j ACCEPT" {
		t.Fatalf("accept %s", accept)
	}
	if drop != "-A INPUT -s 172.30.0.0/16 -m comment --comment symphony-sbx-formbricks-SY-1 -j DROP" {
		t.Fatalf("drop %s", drop)
	}
	// The fence is up before the container is made.
	data, _ := os.ReadFile(filepath.Join(f.state, "iptables"))
	if !strings.Contains(string(data), "-w -I INPUT 1 ") {
		t.Fatalf("iptables %s", data)
	}

	if err := f.driver.Remove(ctx, sandbox.Sandbox{Key: "formbricks-SY-1"}); err != nil {
		t.Fatal(err)
	}
	if rules := f.rules(t); len(rules) != 0 {
		t.Fatalf("rules left %v", rules)
	}
}

func TestRemoveTakesOnlyItsOwnTicketsRules(t *testing.T) {
	f := setup(t)
	ctx := context.Background()
	_ = os.WriteFile(filepath.Join(f.state, "rules"), []byte("-A INPUT -s 172.31.0.0/16 -m comment --comment symphony-sbx-formbricks-SY-10 -j DROP\n"), 0o644)
	if _, err := f.driver.Create(ctx, parsedSpec(t)); err != nil {
		t.Fatal(err)
	}
	if err := f.driver.Remove(ctx, sandbox.Sandbox{Key: "formbricks-SY-1"}); err != nil {
		t.Fatal(err)
	}
	if rules := f.rules(t); len(rules) != 1 || !strings.Contains(rules[0], "symphony-sbx-formbricks-SY-10 ") {
		t.Fatalf("rules %v", rules)
	}
}

func TestWithoutAFirewallNoSandboxIsMade(t *testing.T) {
	f := setup(t)
	f.driver.Firewall = "symphony-no-such-firewall"
	_, err := f.driver.Create(context.Background(), parsedSpec(t))
	if err == nil || !strings.Contains(err.Error(), "no firewall (symphony-no-such-firewall) to fence the sandbox's network in") {
		t.Fatalf("err %v", err)
	}
	if _, err := os.Stat(filepath.Join(f.state, "argv")); !os.IsNotExist(err) {
		t.Fatalf("docker ran: %v", f.commandLines(t))
	}
}

func TestCreateRefusesASpecWithoutAnImageOrWithAFlagForOne(t *testing.T) {
	f := setup(t)
	for _, image := range []string{"", "--privileged"} {
		spec := parsedSpec(t)
		spec.Image = image
		if _, err := f.driver.Create(context.Background(), spec); err == nil {
			t.Errorf("image %q: accepted", image)
		}
	}
	if _, err := os.Stat(filepath.Join(f.state, "argv")); !os.IsNotExist(err) {
		t.Fatalf("docker ran: %v", f.commandLines(t))
	}
}

// shortTempRoot is where a test makes a folder for Unix sockets: $TMPDIR when it is short (a
// sandbox's), else /tmp, since a Mac's own TMPDIR leaves too little of sun_path's 104 bytes.
func shortTempRoot() string {
	if root := os.TempDir(); len(root) <= 32 {
		return root
	}
	return "/tmp"
}

func TestTheAgentSocketAnswersHeavySteps(t *testing.T) {
	f := setup(t)
	if _, err := f.driver.Create(context.Background(), parsedSpec(t)); err != nil {
		t.Fatal(err)
	}
	recorder := httptest.NewRecorder()
	f.driver.agentServers["formbricks-SY-1"].ServeHTTP(recorder, httptest.NewRequest(http.MethodPost, heavy.Path, strings.NewReader(`{}`)))
	if recorder.Code != http.StatusBadRequest || f.driver.HeavySteps() == nil {
		t.Fatalf("answer %d %s", recorder.Code, recorder.Body)
	}
}

func TestIsMissingReadsEveryWordingOfDocker(t *testing.T) {
	for stderr, missing := range map[string]bool{
		"Error response from daemon: No such container: web":       true,
		"Error response from daemon: get web-data: no such volume": true,
		"Error response from daemon: network web not found":        true,
		"Error response from daemon: volume is in use":             false,
	} {
		if err := (&commandError{program: "docker", command: "volume", err: os.ErrInvalid, stderr: stderr}); isMissing(err) != missing {
			t.Errorf("isMissing(%q) is not %v", stderr, missing)
		}
	}
}

// A docker that is killed at its deadline may leave one it started with its output open: the command ends all the same.
func TestACommandEndsAtItsDeadlineWhateverStillHoldsItsOutput(t *testing.T) {
	ctx, cancel := context.WithTimeout(context.Background(), 200*time.Millisecond)
	defer cancel()
	began := time.Now()
	_, err := runProgram(ctx, "/bin/sh", nil, nil, "-c", "sleep 30 & wait")
	if err == nil {
		t.Fatal("it ended well")
	}
	if took := time.Since(began); took > 15*time.Second {
		t.Fatalf("it took %s", took)
	}
}
