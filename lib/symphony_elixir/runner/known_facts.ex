defmodule SymphonyElixir.Runner.KnownFacts do
  @moduledoc """
  What Symphony already knows about a remote run's workspace, told to its agent up front so it
  never probes for it: the branch and its base, the ticket's pull request (none yet, or its number
  and state), the runtimes on its commands' PATH and the one way to run the tests and checks.

  Read from the run spec alone (`repo`, `manifest`) and its ticket context
  (`SymphonyElixir.RemoteRuns.TicketContext`, `pull_request`, `pull_request_owed`). A few lines of facts, no advice.
  """

  alias SymphonyElixir.RepoManifest.Toolchain

  @owed_pull_request "- Pull request: none open. An earlier run pushed the branch and ended without opening one, and Symphony does not open it: " <>
                       "open it with `github_create_pull_request` at the `handoff` step, before you end that step."

  @doc """
  The prompt section: facts only, one line each. `pull_request_owed?` says an earlier run pushed the
  ticket's work and opened no pull request, so this one opens it.
  """
  @spec section(map(), Toolchain.t() | nil, map() | nil, boolean()) :: String.t()
  def section(spec, toolchain, pull_request, pull_request_owed? \\ false) do
    lines =
      [
        branch(get_in(spec, ["repo", "branch"]), get_in(spec, ["repo", "base_branch"]) || "main"),
        if(pull_request_owed? and Map.get(pull_request || %{}, :state) != "open", do: @owed_pull_request, else: pull_request(pull_request)),
        runtimes(toolchain),
        "- Tests run through the `run_tests` tool and checks through `run_checks`; their results are recorded on the ticket."
      ]
      |> Enum.reject(&is_nil/1)

    Enum.join(["## What Symphony already knows" | lines], "\n")
  end

  defp branch(branch, base) when is_binary(branch), do: "- Branch: `#{branch}`, from `#{base}`."
  defp branch(_branch, _base), do: nil

  defp pull_request(%{url: url} = pull_request) when is_binary(url) do
    number = with [_whole, number] <- Regex.run(~r{/pull/(\d+)}, url), do: "##{number}"
    "- Pull request: #{number || url}, #{Map.get(pull_request, :state) || "open"}."
  end

  defp pull_request(_none), do: "- Pull request: none yet. Open it with `github_create_pull_request` at the `handoff` step; Symphony pushes the branch and does not open it."

  defp runtimes(%Toolchain{runtimes: runtimes}) when map_size(runtimes) > 0 do
    listed = runtimes |> Enum.sort() |> Enum.map_join(", ", fn {name, version} -> "#{name} #{version}" end)
    "- Runtimes on every command's PATH: #{listed}. Add another with `runtime_add`."
  end

  defp runtimes(_toolchain), do: "- The manifest names no runtimes. Add one with `runtime_add`."
end
