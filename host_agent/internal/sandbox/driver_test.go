package sandbox

import (
	"encoding/json"
	"fmt"
	"os"
	"reflect"
	"strings"
	"testing"

	"github.com/tonypine/symphony/host_agent/internal/egress"
)

func TestASpecNamesItsTicketItsSecretsAndItsAllowlist(t *testing.T) {
	spec, err := ParseSpec([]byte(`{
	  "run_id": "run-1",
	  "ticket": {"repo_key": "formbricks", "issue_id": "SY-1"},
	  "image": "run:abc",
	  "limits": {"cpus": 2, "memory_mb": 4096},
	  "egress": ["cdn.example.com"],
	  "credentials": ["CLAUDE_CODE_OAUTH_TOKEN"],
	  "api_url": "https://symphony.tail.ts.net/api/v1/runs/run-1",
	  "manifest": {"toolchain": {"runtimes": {"node": "24", "elixir": "1.19"}, "secrets": ["DATABASE_URL", "CLAUDE_CODE_OAUTH_TOKEN"], "network": ["registry.example.com"]}}
	}`))
	if err != nil {
		t.Fatal(err)
	}
	if spec.SandboxKey() != "formbricks-SY-1" {
		t.Fatalf("ticket %s", spec.SandboxKey())
	}
	if got := spec.SecretNames(); !reflect.DeepEqual(got, []string{"CLAUDE_CODE_OAUTH_TOKEN", "DATABASE_URL"}) {
		t.Fatalf("secrets %v", got)
	}
	want := []string{
		"api.anthropic.com", "statsig.anthropic.com", "github.com", "api.github.com", "objects.githubusercontent.com",
		"release-assets.githubusercontent.com", "raw.githubusercontent.com", "codeload.github.com",
		"symphony.tail.ts.net:443", "hex.pm", "repo.hex.pm", "builds.hex.pm", "registry.npmjs.org",
		"cdn.example.com", egress.OnlyPublic("registry.example.com"),
	}
	if got := spec.Allowlist(); !reflect.DeepEqual(got, want) {
		t.Fatalf("allowlist %v", got)
	}
}

func TestARepositoryWithOpenInternetAccessReachesAnyHostBesideItsAllowlist(t *testing.T) {
	data := `{"run_id": "run-1", "ticket": {"repo_key": "formbricks", "issue_id": "SY-1"}, "limits": {"cpus": 1, "memory_mb": 1}, "api_url": "https://symphony.tail.ts.net/api/v1/runs/run-1", "internet_access": %q}`
	strict := append(append([]string(nil), egress.Base...), "symphony.tail.ts.net:443")
	for access, want := range map[string][]string{
		"":       strict,
		"strict": strict,
		"open":   append(append([]string(nil), strict...), egress.AnyHost),
	} {
		spec, err := ParseSpec([]byte(fmt.Sprintf(data, access)))
		if err != nil {
			t.Fatal(err)
		}
		if got := spec.Allowlist(); !reflect.DeepEqual(got, want) {
			t.Fatalf("%q: allowlist %v", access, got)
		}
	}
}

func TestAPullRequestsRunHasASandboxOfItsOwnAndATicketsRunsShareTheTickets(t *testing.T) {
	ticket, err := ParseSpec([]byte(`{"run_id": "run-1", "subject": {"type": "ticket", "issue_id": "SY-1"}, "ticket": {"repo_key": "formbricks", "issue_id": "SY-1"}, "limits": {"cpus": 1, "memory_mb": 1}}`))
	if err != nil {
		t.Fatal(err)
	}
	if ticket.SandboxKey() != "formbricks-SY-1" {
		t.Fatalf("a ticket's run keys %s", ticket.SandboxKey())
	}
	pullRequest, err := ParseSpec([]byte(`{"run_id": "pr-formbricks-7-1", "subject": {"type": "pull_request", "repository": "acme/formbricks", "number": 7, "head_sha": null}, "ticket": {"repo_key": "formbricks", "issue_id": "pr:formbricks:7"}, "limits": {"cpus": 1, "memory_mb": 1}}`))
	if err != nil {
		t.Fatal(err)
	}
	if pullRequest.SandboxKey() != "run-pr-formbricks-7-1" {
		t.Fatalf("a pull request's run keys %s", pullRequest.SandboxKey())
	}
}

func TestASpecThatCannotMakeASandboxIsRefused(t *testing.T) {
	for name, data := range map[string]string{
		"not json":      `{`,
		"no run":        `{"ticket": {"repo_key": "r", "issue_id": "1"}, "image": "i", "limits": {"cpus": 1, "memory_mb": 1}}`,
		"unsafe ticket": `{"run_id": "r", "ticket": {"repo_key": "../r", "issue_id": "1"}, "image": "i", "limits": {"cpus": 1, "memory_mb": 1}}`,
		"no limits":     `{"run_id": "r", "ticket": {"repo_key": "r", "issue_id": "1"}, "image": "i"}`,
		"reserves more": `{"run_id": "r", "ticket": {"repo_key": "r", "issue_id": "1"}, "image": "i", "limits": {"cpus": 1, "memory_mb": 1, "memory_reservation_mb": 2}}`,
		"unsafe secret": `{"run_id": "r", "ticket": {"repo_key": "r", "issue_id": "1"}, "image": "i", "limits": {"cpus": 1, "memory_mb": 1}, "credentials": ["A=B"]}`,
		"unsafe run id": `{"run_id": "r/1", "ticket": {"repo_key": "r", "issue_id": "1"}, "image": "i", "limits": {"cpus": 1, "memory_mb": 1}}`,
	} {
		if _, err := ParseSpec([]byte(data)); err == nil {
			t.Errorf("%s: accepted", name)
		}
	}
}

func TestCheckNameAndVariableName(t *testing.T) {
	for _, name := range []string{"formbricks-SY-1", "a.b_c"} {
		if CheckName(name) != nil {
			t.Errorf("%q refused", name)
		}
	}
	for _, name := range []string{"", ".", "..", "-a", "a/b", "a b", ".hidden"} {
		if CheckName(name) == nil {
			t.Errorf("%q accepted", name)
		}
	}
	if !IsVariableName("CLAUDE_CODE_OAUTH_TOKEN") || IsVariableName("1A") || IsVariableName("A=B") || IsVariableName("") {
		t.Error("variable names")
	}
}

// A macOS sandbox is a user, made from no image: the spec without one is a sandbox's all the same.
func TestASpecWithoutAnImageIsAccepted(t *testing.T) {
	spec, err := ParseSpec([]byte(`{"run_id": "r", "ticket": {"repo_key": "r", "issue_id": "1"}, "limits": {"cpus": 1, "memory_mb": 1}}`))
	if err != nil {
		t.Fatal(err)
	}
	if spec.Image != "" || spec.SandboxKey() != "r-1" {
		t.Fatalf("spec %+v", spec)
	}
}

// A Symphony from before the package cache names a cache per lockfile in the spec: this agent reads past them, whatever they say.
func TestASpecOfAnOlderSymphonyWithLockfileCachesIsAccepted(t *testing.T) {
	spec, err := ParseSpec([]byte(`{"run_id": "r", "ticket": {"repo_key": "r", "issue_id": "1"}, "image": "i", "limits": {"cpus": 1, "memory_mb": 1}, "caches": [{"path": "mix.lock", "sha256": "../x"}]}`))
	if err != nil || spec.SandboxKey() != "r-1" {
		t.Fatalf("spec %+v, %v", spec, err)
	}
}

// The browser adapter of a coding run's spec, as Symphony encodes it (the contract its run spec tests
// hold to): the host fetches it before it makes the sandbox.
func TestASpecsBrowserAdapterIsDecodedAndAnUnsafeOneRefused(t *testing.T) {
	data, err := os.ReadFile("../../../test/support/fixtures/host_agent/run_spec_browser_adapter.json")
	if err != nil {
		t.Fatal(err)
	}
	spec, err := ParseSpec(data)
	if err != nil {
		t.Fatal(err)
	}
	tree := strings.Repeat("b", 40)
	want := &Adapter{Name: "web-playwright", Tree: tree, Artifact: "ghcr.io/tonypine/symphony-ui-adapter-web-playwright:" + tree}
	if !reflect.DeepEqual(spec.BrowserAdapter, want) {
		t.Fatalf("browser adapter %+v", spec.BrowserAdapter)
	}
	for field, unsafe := range map[string]string{"name": "../etc", "tree": "a/b"} {
		var fields map[string]any
		if err := json.Unmarshal(data, &fields); err != nil {
			t.Fatal(err)
		}
		fields["browser_adapter"].(map[string]any)[field] = unsafe
		bad, _ := json.Marshal(fields)
		if _, err := ParseSpec(bad); err == nil || !strings.Contains(err.Error(), "browser adapter") {
			t.Fatalf("%s %q: %v", field, unsafe, err)
		}
	}
	none, err := ParseSpec([]byte(strings.Replace(string(data), `"browser_adapter"`, `"other"`, 1)))
	if err != nil || none.BrowserAdapter != nil {
		t.Fatalf("a spec without a browser adapter: %+v %v", none.BrowserAdapter, err)
	}
}
