package sandbox

import (
	"reflect"
	"testing"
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
	if spec.TicketKey() != "formbricks-SY-1" {
		t.Fatalf("ticket %s", spec.TicketKey())
	}
	if got := spec.SecretNames(); !reflect.DeepEqual(got, []string{"CLAUDE_CODE_OAUTH_TOKEN", "DATABASE_URL"}) {
		t.Fatalf("secrets %v", got)
	}
	want := []string{
		"api.anthropic.com", "statsig.anthropic.com", "github.com", "objects.githubusercontent.com",
		"symphony.tail.ts.net:443", "hex.pm", "repo.hex.pm", "registry.npmjs.org",
		"cdn.example.com", "registry.example.com",
	}
	if got := spec.Allowlist(); !reflect.DeepEqual(got, want) {
		t.Fatalf("allowlist %v", got)
	}
}

func TestASpecThatCannotMakeASandboxIsRefused(t *testing.T) {
	for name, data := range map[string]string{
		"not json":      `{`,
		"no run":        `{"ticket": {"repo_key": "r", "issue_id": "1"}, "image": "i", "limits": {"cpus": 1, "memory_mb": 1}}`,
		"unsafe ticket": `{"run_id": "r", "ticket": {"repo_key": "../r", "issue_id": "1"}, "image": "i", "limits": {"cpus": 1, "memory_mb": 1}}`,
		"no limits":     `{"run_id": "r", "ticket": {"repo_key": "r", "issue_id": "1"}, "image": "i"}`,
		"unsafe cache":  `{"run_id": "r", "ticket": {"repo_key": "r", "issue_id": "1"}, "image": "i", "limits": {"cpus": 1, "memory_mb": 1}, "caches": [{"path": "a.lock", "sha256": "../x"}]}`,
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
	spec, err := ParseSpec([]byte(`{"run_id": "r", "ticket": {"repo_key": "r", "issue_id": "1"}, "limits": {"cpus": 1, "memory_mb": 1}, "caches": [{"path": "mix.lock", "sha256": "ab12"}]}`))
	if err != nil {
		t.Fatal(err)
	}
	if spec.Image != "" || len(spec.Caches) != 1 || spec.Caches[0].Path != "mix.lock" || spec.Caches[0].SHA256 != "ab12" {
		t.Fatalf("spec %+v", spec)
	}
}
