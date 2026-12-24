defmodule SymphonyElixir.Runner.KnownFacts do
  @moduledoc """
  What Symphony already knows about a remote run's workspace, told to its agent up front so it
  never probes for it: the branch and its base, the ticket's pull request (none yet, or its number
  and state), the runtimes on its commands' PATH (and that no other is installed, so it never tries one), the
  one way to run the tests and checks and the one way to write a file.

  Read from the run spec alone (`repo`, `manifest`) and its ticket context
  (`SymphonyElixir.RemoteRuns.TicketContext`, `pull_request`, `pull_request_owed`). A few lines of facts, no advice.
  """

  alias SymphonyElixir.RepoManifest.Toolchain
  alias SymphonyElixir.ToolNames

  @doc """
  The prompt section: facts only, one line each. `pull_request_owed?` says an earlier run pushed the
  ticket's work and opened no pull request, so this one opens it. Each tool is named as `harness`'s
  agent calls it (`SymphonyElixir.ToolNames`).
  """
  @spec section(map(), Toolchain.t() | nil, map() | nil, boolean(), ToolNames.harness()) :: String.t()
  def section(spec, toolchain, pull_request, pull_request_owed?, harness) do
    tool = &ToolNames.call_name(harness, &1)

    lines =
      [
        branch(get_in(spec, ["repo", "branch"]), get_in(spec, ["repo", "base_branch"]) || "main"),
        if(pull_request_owed? and Map.get(pull_request || %{}, :state) != "open", do: owed_pull_request(tool), else: pull_request(pull_request, tool)),
        runtimes(toolchain, tool),
        files(harness),
        "- Tests run through the `#{tool.("run_tests")}` tool and checks through `#{tool.("run_checks")}`; their results are recorded on the ticket."
      ]
      |> Enum.reject(&is_nil/1)

    Enum.join(["## What Symphony already knows" | lines], "\n")
  end

  defp branch(branch, base) when is_binary(branch), do: "- Branch: `#{branch}`, from `#{base}`."
  defp branch(_branch, _base), do: nil

  defp owed_pull_request(tool) do
    "- Pull request: none open. An earlier run pushed the branch and ended without opening one, and Symphony does not open it: " <>
      "open it with `#{tool.("github_create_pull_request")}` at the `handoff` step, before you end that step."
  end

  defp pull_request(%{url: url} = pull_request, _tool) when is_binary(url) do
    number = with [_whole, number] <- Regex.run(~r{/pull/(\d+)}, url), do: "##{number}"
    "- Pull request: #{number || url}, #{Map.get(pull_request, :state) || "open"}."
  end

  defp pull_request(_none, tool), do: "- Pull request: none yet. Open it with `#{tool.("github_create_pull_request")}` at the `handoff` step; Symphony pushes the branch and does not open it."

  defp runtimes(%Toolchain{runtimes: runtimes}, tool) when map_size(runtimes) > 0 do
    listed = runtimes |> Enum.sort() |> Enum.map_join(", ", fn {name, version} -> "#{name} #{version}" end)

    "- Runtimes on every command's PATH: #{listed}. No other is installed (no Python, unless it is listed): " <>
      "a script runs on one of these, and another is added with `#{tool.("runtime_add")}`."
  end

  defp runtimes(_toolchain, tool), do: "- The manifest names no runtimes, and none is installed (no Python, no Node). Add one with `#{tool.("runtime_add")}`."

  # A file edited by a script (`python3 - <<EOF`, `cat > f <<EOF`, `sed -i`) is the agent going around
  # its own tools, and the script's runtime is often not there.
  defp files("claude"), do: "- A file is written with the `Write` tool and changed with `Edit`, one call per file, never by a shell script, a heredoc or `sed -i`."
  defp files(_harness), do: "- A file is written and changed with your own file tools, one call per file, never by a shell script, a heredoc or `sed -i`."
end
