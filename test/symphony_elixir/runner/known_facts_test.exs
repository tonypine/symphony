defmodule SymphonyElixir.Runner.KnownFactsTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.RepoManifest.Toolchain
  alias SymphonyElixir.Runner.KnownFacts

  test "the branch, the pull request, the runtimes and the tests' tool, one line each" do
    spec = %{"repo" => %{"branch" => "auto/SY-11", "base_branch" => "main"}}
    toolchain = %Toolchain{host: "linux", runtimes: %{"erlang" => "28.1", "elixir" => "1.19.5"}}

    assert KnownFacts.section(spec, toolchain, nil, false, nil, :linux) ==
             """
             ## What Symphony already knows
             - Branch: `auto/SY-11`, from `main`.
             - Pull request: none yet. Open it with `github_create_pull_request` at the `handoff` step; Symphony pushes the branch and does not open it.
             - Runtimes on every command's PATH: elixir 1.19.5, erlang 28.1. The repository's code runs on these, and another is added with `runtime_add`. \
             `python3`, with Pillow, is there for your own scripts, and ImageMagick (`montage`, `convert`, `identify`) for pictures.
             - Tests run through the `run_tests` tool and checks through `run_checks`; their results are recorded on the ticket.\
             """

    # The run's harness spells the tools: Claude Code through Symphony's MCP server.
    for {harness, prefix} <- [{"claude", "mcp__symphony__"}, {"codex", ""}] do
      for pull_request_owed? <- [false, true], toolchain <- [toolchain, nil] do
        facts = KnownFacts.section(spec, toolchain, nil, pull_request_owed?, harness, :linux)
        assert facts =~ "with `#{prefix}github_create_pull_request` at the `handoff` step"
        assert facts =~ "with `#{prefix}runtime_add`."
        assert facts =~ "- Tests run through the `#{prefix}run_tests` tool and checks through `#{prefix}run_checks`;"
        assert length(String.split(facts, "mcp__symphony__")) == if(harness == "claude", do: 5, else: 1)
      end
    end

    with_pr = KnownFacts.section(spec, toolchain, %{url: "https://github.com/a/b/pull/1204", state: "open"}, false, nil, :linux)
    assert with_pr =~ "- Pull request: #1204, open."

    # An earlier run pushed the branch and opened none, or its pull request was closed since.
    for pull_request <- [nil, %{url: "https://github.com/a/b/pull/1204", state: "closed"}] do
      owed = KnownFacts.section(spec, toolchain, pull_request, true, nil, :linux)
      assert owed =~ "- Pull request: none open. An earlier run pushed the branch and ended without opening one"
      assert owed =~ "open it with `github_create_pull_request` at the `handoff` step"
      refute owed =~ "none yet"
    end

    assert KnownFacts.section(spec, toolchain, %{url: "https://github.com/a/b/pull/1204", state: "open"}, true, nil, :linux) == with_pr
  end

  test "a run on a Mac, whose sandbox has no picture tools, is told of its python3 alone" do
    for toolchain <- [nil, %Toolchain{host: "macos", runtimes: %{"node" => "24"}}] do
      facts = KnownFacts.section(%{}, toolchain, nil, false, nil, :macos)
      assert facts =~ "with `runtime_add`. `python3` is there for your own scripts.\n"
      refute facts =~ "Pillow"
    end
  end

  test "what the spec does not say is left out or said plainly" do
    section = KnownFacts.section(%{}, nil, %{url: "https://example.com/odd", state: nil}, false, nil, :linux)
    refute section =~ "Branch:"
    assert section =~ "- Pull request: https://example.com/odd, open."

    assert section =~
             "- The manifest names no runtimes: one the repository's code needs is added with `runtime_add`. `python3`, with Pillow, is there for your own scripts, and ImageMagick (`montage`, `convert`, `identify`) for pictures."

    assert KnownFacts.section(%{"repo" => %{"branch" => "b"}}, %Toolchain{host: "linux", runtimes: %{}}, nil, false, nil, :linux) =~ "- Branch: `b`, from `main`."
  end
end
