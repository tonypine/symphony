defmodule SymphonyElixir.Dispatch.HostHold do
  @moduledoc """
  The dispatch gate of a run that goes to a host's sandbox (`SymphonyElixir.RemoteRuns.Dispatcher`):
  a ticket whose next run is of a kind Symphony sends to a host (`SymphonyElixir.RunKind.host_kinds/0`)
  is held while its repository's settings name no clone for Symphony to serve it from (`:no_clone`,
  `SymphonyElixir.RemoteRuns.RepoClone`) or the clone they name is not on this Mac
  (`:clone_missing`), while it has no manifest (`:no_manifest`) or the manifest on its base branch
  is one Symphony's loader refuses (`:invalid_manifest`, with the loader's problems in the reason,
  until a push to the base branch changes it), while no enrolled host takes the
  manifest's kind (`:no_linux_host`, `:no_macos_host`), while no host has a capability the run
  needs (`:no_capable_host`, such as the Android emulator of a QA pass), while every such host is
  full, or the host that holds its sandbox is and the work in it is not saved (`:no_free_slot`, the reason naming that host), has only places kept for GitHub jobs free (`:place_kept_for_github`) or is low on
  memory (`:low_memory`), while the Mac runs as many VMs as it can (`:mac_full`) or its last place goes to GitHub jobs before the
  ticket in the queue (`:mac_place_for_github`, `SymphonyElixir.RemoteRuns.MacQueue`), while the only hosts that would take it refuse runs since their agent
  declined a start permanently (`:start_refused`, until the agent restarts or Symphony runs another
  build), while a person has the only host that would take it stopped (`:host_stopped`), while the hosts that would take it
  update their agent, or run another build than the one Symphony serves (`:host_updating`, never a failure: it starts
  once the host reports the served build), while the VM of the only hosts that would take it takes a new size
  (`:host_resizing`), while the host reports no platform (`:no_platform`), while Symphony does not hold the
  runner tarball of its build for the host's platform, which the host would fetch: Symphony is
  building it (`:runner_building`, from a source checkout,
  `SymphonyElixir.Infrastructure.RunnerBuild`), its build failed and is tried again later
  (`:runner_build_failed`), or this Symphony build carries none and builds none (`:no_runner`, a
  release: a defect of the install), while the
  host does not hold the pinned Claude Code yet (`:no_claude_code`: it is fetching it, or retrying
  a failed fetch, at the time it says) or what Anthropic serves is not the pinned checksum
  (`:claude_code_mismatch`, until another version is pinned), and while
  the host does not hold the private run image and no image pull credential is set
  (`:no_pull_credential`) or ghcr refused the one set (`:pull_credential_refused`, until a person
  replaces it), and while Symphony's configured address for hosts is not `https://` (`:symphony_not_https`:
  a sandbox reaches Symphony only through its egress proxy, which tunnels HTTPS), and while Symphony has
  no Claude token to hand to the run (`:claude_not_connected`) or only an expired one
  (`:claude_connection_expired`, `SymphonyElixir.Infrastructure.claude_connection/0`). The status reads the gate (`SymphonyElixir.Situation`): "No clone", "Clone missing", "No manifest", "Invalid manifest",
  "No host for linux", "No host with android-emulator", "Host full", "Room kept for GitHub jobs", "Host low on memory", "Mac full", "GitHub jobs first", "Host refuses runs", "Host stopped", "Host updating", "Host resizing", "No host platform", "Building the runner", "Runner build
  failed", "No runner in this build", "No Claude
  Code", "Claude Code checksum mismatch", "No image pull credential", "Image pull
  credential refused", "Symphony not on HTTPS", "Claude not connected", "Claude connection expired". A run of any other kind starts on the Mac and is never held here.
  """

  alias SymphonyElixir.ClaudeCode.Release
  alias SymphonyElixir.{Config, RunKind, Situation}
  alias SymphonyElixir.Infrastructure.{RunnerTarball, VmLimits}
  alias SymphonyElixir.Linear.Issue
  alias SymphonyElixir.RemoteRuns.{Dispatcher, HostRun, Placement}

  @gates ~w(no_clone clone_missing no_manifest invalid_manifest no_linux_host no_macos_host no_capable_host no_free_slot place_kept_for_github
             low_memory mac_full mac_place_for_github start_refused host_stopped host_updating host_resizing no_platform runner_building runner_build_failed no_runner no_claude_code
             claude_code_mismatch no_pull_credential pull_credential_refused pull_credential_unreadable symphony_not_https
             claude_not_connected claude_connection_expired)a

  @gates_ending_by_themselves ~w(no_free_slot place_kept_for_github low_memory mac_full mac_place_for_github
                                 host_updating host_resizing runner_building)a

  @doc "The gates of a run that waits for one of a Mac's places (`SymphonyElixir.RemoteRuns.MacQueue`)."
  @spec mac_place_gates() :: [gate()]
  def mac_place_gates, do: [:mac_full, :mac_place_for_github]

  @doc "Every gate of a run that goes to a host (`t:gate/0`)."
  @spec gates() :: [gate()]
  def gates, do: @gates

  @doc """
  Whether `gate` ends with no one's action: a host has room again, has its new size or its new agent, or
  Symphony has built the runner. A ticket it holds keeps its turn in the queue
  (`SymphonyElixir.Dispatch.Slots`).
  """
  @spec ends_by_itself?(term()) :: boolean()
  def ends_by_itself?(gate), do: gate in @gates_ending_by_themselves

  @type gate ::
          :no_clone
          | :clone_missing
          | :no_manifest
          | :invalid_manifest
          | :no_linux_host
          | :no_macos_host
          | :no_capable_host
          | :no_free_slot
          | :place_kept_for_github
          | :low_memory
          | :mac_full
          | :mac_place_for_github
          | :start_refused
          | :host_stopped
          | :host_updating
          | :host_resizing
          | :no_platform
          | :runner_building
          | :runner_build_failed
          | :no_runner
          | :no_claude_code
          | :claude_code_mismatch
          | :no_pull_credential
          | :pull_credential_refused
          | :pull_credential_unreadable
          | :symphony_not_https
          | :claude_not_connected
          | :claude_connection_expired

  @doc """
  Why `issue` of `repo_key` cannot go to a host now, as the reason line and the gate; nil when it
  can, or when its next run does not go to one. Options: `host_kinds` (default
  `RunKind.host_kinds/0`), `settings` (default the workflow's) and `terminal_states` (default
  theirs), which classify the next run (`RunKind.classify/2`), and `base_commit`, the repository's
  base commit the orchestrator read for this poll, and `symphony_url`, the address it read for this
  poll (`SymphonyElixir.RemoteRuns.Dispatcher.hold/2`).
  """
  @spec reason(Issue.t(), String.t() | nil, keyword()) :: {String.t(), gate()} | nil
  def reason(%Issue{} = issue, repo_key, opts \\ []) do
    host_kinds = Keyword.get(opts, :host_kinds, RunKind.host_kinds())

    with [_ | _] <- host_kinds,
         true <- is_binary(repo_key),
         settings = Keyword.get_lazy(opts, :settings, &Config.settings!/0),
         kind = RunKind.classify(issue, terminal_states: Keyword.get(opts, :terminal_states, settings.tracker.terminal_states), settings: settings),
         true <- kind in host_kinds,
         hold when not is_nil(hold) <-
           HostRun.dispatcher().hold(%{repo_key: repo_key, issue_id: issue.id, identifier: issue.identifier}, [kind: kind] ++ Keyword.take(opts, [:base_commit, :symphony_url])) do
      line(hold)
    else
      _goes -> nil
    end
  end

  @doc "What `hold` (a `SymphonyElixir.RemoteRuns.Dispatcher.hold/2` answer) holds a ticket's run for, as the reason line says it."
  @spec describe(Dispatcher.hold() | Dispatcher.held()) :: String.t()
  def describe(:no_host), do: "no enrolled host takes its runs"
  def describe(hold), do: hold |> line() |> elem(0)

  defp line(:no_clone),
    do: {"its repository names no clone on this Mac for runs on hosts (workspace.source or workspace.repo)", :no_clone}

  defp line({:clone_missing, folder, why}), do: {"its repository's clone #{folder} is not on this Mac: #{why}", :clone_missing}

  defp line(:no_manifest), do: {"its repository has no .symphony/manifest.yml", :no_manifest}

  defp line({:invalid_manifest, problems}),
    do: {"Symphony does not take the .symphony/manifest.yml on its repository's base branch: #{Enum.join(problems, "; ")}", :invalid_manifest}

  defp line({:no_host, :linux}), do: {"no enrolled host takes linux runs", :no_linux_host}
  defp line({:no_host, :macos}), do: {"no enrolled host takes macos runs", :no_macos_host}
  defp line({:missing, capabilities}), do: {Placement.missing_status(capabilities), :no_capable_host}
  defp line(:no_free_slot), do: {"every host that takes its runs is full", :no_free_slot}
  defp line({:last_host_full, host}), do: {"#{host} is full, and its sandbox there holds work Symphony has no save of: it waits for a place on #{host}", :no_free_slot}
  defp line({:kept_for_github, host}), do: {"#{host} keeps its free room for GitHub jobs", :place_kept_for_github}

  defp line({:low_memory, host, free, needed}),
    do: {"#{host} is low on memory (#{VmLimits.gigabytes(max(free, 0))} GB free, a run needs #{VmLimits.gigabytes(needed)})", :low_memory}

  defp line({:mac_full, host}), do: {"#{host} runs as many macOS VMs as macOS allows at once", :mac_full}
  defp line({:mac_place_for_github, host}), do: {"GitHub jobs before it in the queue take #{host}'s next place", :mac_place_for_github}
  defp line({:start_refused, host, reason}), do: {"host #{host} refuses its runs: #{reason}", :start_refused}
  defp line({:host_stopped, host, who}), do: {"host #{host} is stopped, by #{who}", :host_stopped}
  defp line({:host_updating, host}), do: {"host #{host} is updating its agent to the build Symphony serves", :host_updating}
  defp line({:host_resizing, host}), do: {"host #{host} takes no new run until it has its new size, once the runs on it end", :host_resizing}
  defp line(:no_platform), do: {"its host reports no platform to fetch the runner for", :no_platform}

  defp line({:no_runner, platform, {:building, nil}}), do: {"Symphony is building the #{RunnerTarball.platform_name(platform)} runner for this version", :runner_building}

  defp line({:no_runner, platform, {:building, since}}),
    do: {"Symphony is building the #{RunnerTarball.platform_name(platform)} runner for this version · since #{Situation.clock(since)}", :runner_building}

  defp line({:no_runner, platform, {:failed, why, nil}}),
    do: {"Symphony couldn't build the #{RunnerTarball.platform_name(platform)} runner: #{why}. It tries again once they're committed", :runner_build_failed}

  defp line({:no_runner, platform, {:failed, why, retry_at}}),
    do: {"Symphony couldn't build the #{RunnerTarball.platform_name(platform)} runner: #{why}. It tries again at #{Situation.clock(retry_at)}", :runner_build_failed}

  defp line({:no_runner, platform, :not_buildable}), do: {"This Symphony build has no runner for #{RunnerTarball.platform_name(platform)}. Update Symphony", :no_runner}
  defp line({:no_claude_code, status}), do: claude_code_line(status)
  defp line(:no_pull_credential), do: {"Symphony can't pull the run image", :no_pull_credential}

  defp line(:pull_credential_refused),
    do: {"ghcr.io refused the image pull credential; replace it in Settings › Infrastructure › Run image", :pull_credential_refused}

  defp line({:pull_credential_unreadable, why}), do: {"Symphony can't pull the run image: #{why}", :pull_credential_unreadable}

  defp line({:symphony_not_https, url}),
    do: {"Symphony's configured address for hosts, #{url}, is not https; a sandbox reaches Symphony only over HTTPS", :symphony_not_https}

  defp line(:claude_not_connected), do: {"Claude is not connected, so Symphony has no token to hand to runs on hosts", :claude_not_connected}
  defp line(:claude_connection_expired), do: {"Symphony's Claude connection has expired, so runs on hosts get no token", :claude_connection_expired}

  # What the host said of the pinned Claude Code, as the reason line and the gate.
  defp claude_code_line(%{"state" => "mismatch", "version" => version}),
    do: {"Claude Code #{version} from Anthropic does not match the checksum Symphony pins", :claude_code_mismatch}

  defp claude_code_line(%{"state" => "retrying", "version" => version} = status) do
    because = if is_binary(status["error"]), do: " (#{status["error"]})", else: ""

    again =
      case DateTime.from_iso8601(status["next_attempt_at"] || "") do
        {:ok, at, _offset} -> " and tries again at #{Situation.clock(at)}"
        _unreadable -> " and tries again"
      end

    {"its host could not fetch Claude Code #{version}#{because}#{again}", :no_claude_code}
  end

  defp claude_code_line(%{"state" => "fetching", "version" => version}), do: {"its host is fetching Claude Code #{version}", :no_claude_code}
  defp claude_code_line(_nothing), do: {"its host has not fetched Claude Code #{Release.version()} yet", :no_claude_code}
end
