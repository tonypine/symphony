defmodule SymphonyElixir.Runner.KnownFacts do
  @moduledoc """
  What Symphony already knows about a remote run's workspace, told to its agent up front so it
  never probes for it: the branch and its base, the ticket's pull request (none yet, or its number
  and state), the runtimes the repository's code runs on, the `python3` its own scripts have
  (`SymphonyElixir.Runner.Runtimes`), the picture tools the run image has beside it and the one way to run the tests and checks.

  Read from the run spec alone (`repo`, `manifest`) and its ticket context
  (`SymphonyElixir.RemoteRuns.TicketContext`, `pull_request`, `pull_request_owed`). A few lines of facts, no advice.
  """

  alias SymphonyElixir.MachinePlatform
  alias SymphonyElixir.RepoManifest.Toolchain
  alias SymphonyElixir.ToolNames

  @doc """
  The prompt section: facts only, one line each. `pull_request_owed?` says an earlier run pushed the
  ticket's work and opened no pull request, so this one opens it. Each tool is named as `harness`'s
  agent calls it (`SymphonyElixir.ToolNames`). `host` is the platform the run is on
  (`SymphonyElixir.MachinePlatform`): a run on Linux is always in the run image, which alone has the picture tools.
  """
  @spec section(map(), Toolchain.t() | nil, map() | nil, boolean(), ToolNames.harness(), MachinePlatform.t()) ::
          String.t()
  def section(spec, toolchain, pull_request, pull_request_owed?, harness, host) do
    tool = &ToolNames.call_name(harness, &1)

    lines =
      [
        branch(get_in(spec, ["repo", "branch"]), get_in(spec, ["repo", "base_branch"]) || "main"),
        if(pull_request_owed? and Map.get(pull_request || %{}, :state) != "open", do: owed_pull_request(tool), else: pull_request(pull_request, tool)),
        runtimes(toolchain, tool) <> own_tools(host),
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

    "- Runtimes on every command's PATH: #{listed}. The repository's code runs on these, and another is added with `#{tool.("runtime_add")}`."
  end

  defp runtimes(_toolchain, tool), do: "- The manifest names no runtimes: one the repository's code needs is added with `#{tool.("runtime_add")}`."

  defp own_tools(:linux), do: " `python3`, with Pillow, is there for your own scripts, and ImageMagick (`montage`, `convert`, `identify`) for pictures."
  defp own_tools(:macos), do: " `python3` is there for your own scripts."
end
