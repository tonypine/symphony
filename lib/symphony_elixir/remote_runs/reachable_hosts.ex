defmodule SymphonyElixir.RemoteRuns.ReachableHosts do
  @moduledoc """
  Which hosts a run's sandbox reaches, in words: what a run is told before it starts
  (`prompt_section/3`) and what the Conductor plans on (`facts/2`). The host agent's egress proxy
  decides it (`Allowlist` in `host_agent/internal/sandbox/driver.go`): the hosts every sandbox
  reaches, the ones the repository names (`named/2`), and, with `internet_access: open`, any public
  host. It refuses every other one, naming it.
  """

  alias SymphonyElixir.{Config, RepoManifest, RunKind, ToolNames}

  @always "the model's API, Symphony, GitHub and the package registries of the repository's runtimes"
  @needs_a_person "If the work needs another host, look for no other way to it: ask for it with `{{tool:linear_request_human_action}}`, " <>
                    "naming the host and what the work takes from it."
  @blocks_a_step "If a step needs another host, look for no other way to it: name the host as what blocks the step."

  @typedoc "What a run's sandbox reaches: the hosts its repository names (`named/2`) and its `internet_access`."
  @type reaches :: %{hosts: [String.t()], internet_access: String.t()}

  @typedoc "What the Conductor reads: the repository's `internet_access`, the hosts it names itself, and what every run reaches besides."
  @type facts :: %{internet_access: String.t(), hosts: [String.t()], always: String.t()}

  @doc "The hosts a run's sandbox reaches for its repository: the ones Symphony sends (`egress`) and its manifest's `toolchain.network`."
  @spec named([String.t()], RepoManifest.t() | nil) :: [String.t()]
  def named(egress, manifest), do: Enum.uniq(egress ++ network(manifest))

  defp network(%RepoManifest{raw: %{"toolchain" => %{"network" => hosts}}}) when is_list(hosts), do: Enum.map(hosts, &String.trim/1)
  defp network(_none), do: []

  @doc """
  The section of a run's prompt that says what its sandbox reaches and what to do when the work
  needs more, its tool named as `harness`'s agent calls it. Empty when the repository's internet
  access is open: no public host is refused then.
  """
  @spec prompt_section(RunKind.t(), reaches(), ToolNames.harness()) :: String.t()
  def prompt_section(_kind, %{internet_access: "open"}, _harness), do: ""

  def prompt_section(kind, %{hosts: hosts}, harness) do
    own = if hosts == [], do: "", else: ", and the ones this repository names: #{Enum.map_join(hosts, ", ", &"`#{&1}`")}"
    needs = if kind in RunKind.coding_kinds(), do: @needs_a_person, else: @blocks_a_step

    ToolNames.fill_markers!(
      """
      ## What this sandbox reaches

      Every command and tool of this run reaches only these hosts: #{@always}#{own}. Any other host is refused with a 403, \
      which curl and git show without its reason. #{needs}
      """,
      harness
    )
  end

  @doc "What the runs of repository `repo_key` reach, as the Conductor's facts hold it, with the repository's `manifest` (nil: none)."
  @spec facts(String.t() | nil, RepoManifest.t() | nil) :: facts()
  def facts(repo_key, manifest) do
    hosts = repo_key |> Config.host_run_allowed_domains() |> named(manifest)
    %{internet_access: Config.internet_access(repo_key), hosts: hosts, always: @always}
  end
end
