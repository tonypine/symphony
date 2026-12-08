defmodule SymphonyElixir.Dispatch.HostHold do
  @moduledoc """
  The dispatch gate of a run that goes to a host's sandbox (`SymphonyElixir.RemoteRuns.Dispatcher`):
  a ticket whose next run is of a kind Symphony sends to a host (`SymphonyElixir.RunKind.host_kinds/0`)
  is held while its repository has no manifest (`:no_manifest`), while no enrolled host takes the
  manifest's kind (`:no_linux_host`, `:no_macos_host`), while no host has a capability the run
  needs (`:no_capable_host`, such as the Android emulator of a QA pass), while every such host is
  full (`:no_free_slot`), while Symphony does not hold the runner tarball of its build for the
  host's platform, or the host reports none (`:no_runner`), which the host would fetch, while the
  host could not fetch the pinned Claude Code (`:no_claude_code`, until its agent restarts), and while
  the host does not hold the private run image and no image pull credential is set
  (`:no_pull_credential`). The status reads the gate (`SymphonyElixir.Situation`): "No manifest",
  "No host for linux", "No host with android-emulator", "Host full", "No runner build", "No Claude
  Code", "No image pull credential". A run of any other kind starts
  on the Mac and is never held here, and so does a QA pass that does not go to a host
  (`SymphonyElixir.RemoteRuns.Dispatcher.qa_on_host?/2`).
  """

  alias SymphonyElixir.ClaudeCode.Release
  alias SymphonyElixir.{Config, RunKind}
  alias SymphonyElixir.Linear.Issue
  alias SymphonyElixir.RemoteRuns.{HostRun, Placement}

  @type gate ::
          :no_manifest
          | :no_linux_host
          | :no_macos_host
          | :no_capable_host
          | :no_free_slot
          | :no_runner
          | :no_claude_code
          | :no_pull_credential

  @doc """
  Why `issue` of `repo_key` cannot go to a host now, as the reason line and the gate; nil when it
  can, or when its next run does not go to one. Options: `host_kinds` (default
  `RunKind.host_kinds/0`), `settings` (default the workflow's) and `terminal_states` (default
  theirs), which classify the next run (`RunKind.classify/2`), and `base_commit`, the repository's
  base commit the orchestrator read for this poll (`SymphonyElixir.RemoteRuns.Dispatcher.hold/2`).
  """
  @spec reason(Issue.t(), String.t() | nil, keyword()) :: {String.t(), gate()} | nil
  def reason(%Issue{} = issue, repo_key, opts \\ []) do
    host_kinds = Keyword.get(opts, :host_kinds, RunKind.host_kinds())

    with [_ | _] <- host_kinds,
         true <- is_binary(repo_key),
         settings = Keyword.get_lazy(opts, :settings, &Config.settings!/0),
         kind = RunKind.classify(issue, terminal_states: Keyword.get(opts, :terminal_states, settings.tracker.terminal_states), settings: settings),
         true <- kind in host_kinds,
         hold when not is_nil(hold) <- HostRun.dispatcher().hold(%{repo_key: repo_key, issue_id: issue.id, identifier: issue.identifier}, [kind: kind] ++ Keyword.take(opts, [:base_commit])) do
      line(hold)
    else
      _goes -> nil
    end
  end

  defp line(:no_manifest), do: {"its repository has no .symphony/manifest.yml", :no_manifest}
  defp line({:no_host, :linux}), do: {"no enrolled host takes linux runs", :no_linux_host}
  defp line({:no_host, :macos}), do: {"no enrolled host takes macos runs", :no_macos_host}
  defp line({:missing, capabilities}), do: {Placement.missing_status(capabilities), :no_capable_host}
  defp line(:no_free_slot), do: {"every host that takes its runs is full", :no_free_slot}
  defp line(:no_platform), do: {"its host reports no platform to fetch the runner for", :no_runner}
  defp line({:no_runner, platforms}), do: {"Symphony holds no runner of its build for #{Enum.join(platforms, ", ")}", :no_runner}
  defp line(:no_claude_code), do: {"its host could not fetch Claude Code #{Release.version()}", :no_claude_code}
  defp line(:no_pull_credential), do: {"its host does not hold the run image, and no image pull credential is set", :no_pull_credential}
end
