defmodule SymphonyElixir.RemoteRuns.ReachableHostsTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.RemoteRuns.ReachableHosts
  alias SymphonyElixir.RepoManifest

  @manifest %RepoManifest{version: 7, raw: %{"toolchain" => %{"network" => [" data.example.gov", "cdn.example.com"]}}}

  test "the hosts a repository names are the ones Symphony sends and its manifest's, each once" do
    assert ReachableHosts.named(["cdn.example.com", "*.example.org"], @manifest) == ["cdn.example.com", "*.example.org", "data.example.gov"]
    assert ReachableHosts.named(["cdn.example.com"], nil) == ["cdn.example.com"]
    assert ReachableHosts.named([], %{@manifest | raw: %{}}) == []
  end

  test "a coding run is told the hosts it reaches and to ask for another; a QA run blocks the step on it" do
    strict = %{hosts: ["*.example.org", "data.example.gov"], internet_access: "strict"}

    for kind <- [:implementation, :rework, :ci_fix, :review_feedback] do
      section = ReachableHosts.prompt_section(kind, strict, "claude")
      assert section =~ "## What this sandbox reaches"
      assert section =~ "the model's API, Symphony, GitHub and the package registries of the repository's runtimes, and the ones this repository names: `*.example.org`, `data.example.gov`."
      assert section =~ "Any other host is refused with a 403"
      assert section =~ ~r/ask for it with `\S*linear_request_human_action`, naming the host/
      refute section =~ "{{"
    end

    qa = ReachableHosts.prompt_section(:qa, strict, "claude")
    assert qa =~ "name the host as what blocks the step"
    refute qa =~ "linear_request_human_action"
  end

  test "a repository that names no host lists none, and one with open internet access is told nothing" do
    assert ReachableHosts.prompt_section(:implementation, %{hosts: [], internet_access: "strict"}, "codex") =~ "the repository's runtimes. Any other host is refused"
    assert ReachableHosts.prompt_section(:implementation, %{hosts: ["a.example"], internet_access: "open"}, "claude") == ""
  end

  test "the Conductor's facts name them for a repository Symphony cannot read too" do
    assert ReachableHosts.facts("no-such-repo", @manifest) == %{
             internet_access: "strict",
             hosts: ["data.example.gov", "cdn.example.com"],
             always: "the model's API, Symphony, GitHub and the package registries of the repository's runtimes"
           }
  end
end
