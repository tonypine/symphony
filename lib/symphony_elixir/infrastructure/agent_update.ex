defmodule SymphonyElixir.Infrastructure.AgentUpdate do
  @moduledoc """
  Keeps every host's agent on the build Symphony serves (`SymphonyElixir.Infrastructure.AgentBinary`).
  Symphony decides; the agent carries it out.

  Each report carries the SHA-256 of the agent's own program (`agent_digest`) and the architecture
  it was built for, in the names Symphony serves binaries by (`agent_arch`: `amd64`, `arm64`,
  `windows-amd64`). When the digest differs from the one of the binary Symphony serves for that
  architecture and the host has no run going, `agent.update` goes on the host's command stream
  (`SymphonyElixir.Infrastructure.CommandStream`) with the architecture and the SHA-256 the agent
  must find in what it downloads. The agent downloads it from `GET /agent/binary/:arch`, checks the
  SHA-256, swaps its own program for it (keeping the old one to put back should the new one not
  start) and exits; systemd (a Linux host) or the Windows service manager (a machine) starts it
  again on the new build. On a Mac (`darwin-arm64`) only the agents launchd keeps alive under a job
  Symphony wrote are updated: the Mac's own machine (`SymphonyElixir.Infrastructure.ThisMac`) and
  any machine's host VM (its provisioning script's daemon,
  `SymphonyElixir.Infrastructure.macos_enrolment_script/2`). Any other macOS host is never sent one:
  its agent is not kept running by a supervisor Symphony installs.

  "No run going": no run spec Symphony keeps is placed on the host (a machine: on its host VM
  either), and its last report lists no run whose runner is alive or starting. A run whose runner
  waits on a person's answer (an open question it asked, `SymphonyElixir.RemoteRuns.HostRun.waiting_step/3`)
  is paused, not going: it keeps its slot, holds no update, and the command names it
  (`waiting_runs`), so the agent lets its sandbox be too. The check runs in
  the same transaction that records the send, after every report and at the end of each run
  (`after_report/2`); the agent checks again and declines the update while it has a runner
  running or a run starting. While an update is in flight placement puts no new run on the host
  (`updating?/2`).

  Nor does it while the host's agent is behind the served build (`behind?/1`), from the moment Symphony serves a new
  one: no run lands on a host between Symphony starting to serve a build and the host taking it (a run
  going would keep the update from going until it ended). The host's runs end, it goes idle, and its next report (at
  most 30 seconds) or its last run's end sends the update. A run with no other host waits, "Host updating"
  (`SymphonyElixir.Dispatch.HostHold`). After a failed or refused try at the served build the host takes runs on its
  old build until the backoff ends (`on_old_build/2`): its status says so (`status/2`), and a ticket whose run goes
  there gets a `run.placed_on_old_agent` event. Once the backoff ends it is held again until the retry is sent and
  settled, so a host is never kept off runs for ever, nor on its old build for ever.

  GitHub jobs are short and a pull request waits on each, so they are held off fewer hosts (`closed_to_jobs/2`): the ones
  updating now, and of the others with no run going one at a time per architecture. A host whose update waits for a run
  to end anyway goes on taking jobs until it does, and the hosts behind take turns to go idle instead of all at once.

  One update is in flight per host, kept as the host's `agent_update` (`to` and `from`, the
  digests; `sent_at`; `attempts`; and after a failure `retry_at` and `error`). It ends:

  - `updated`, when the host reports the new digest;
  - `failed`, when the agent reports again with the old digest from a start after the send (the new
    program did not start, and the old one was put back), or after 10 minutes without
    the new digest;
  - `refused`, when the agent declines it (a run going, a download that failed or whose SHA-256
    did not match).

  After a failure or a refusal Symphony sends it again no sooner than a backoff that doubles from
  one minute to an hour; a newer build served starts the count again. Each send and each end is an
  `infrastructure.agent_update` event (`host_id`, `from`, `to`, `outcome`, and the `error` of a
  failure) and an `agent_update` log line (`docs/logging.md`).
  """

  require Logger

  alias SymphonyElixir.GitHubRunners.Runners
  alias SymphonyElixir.Infrastructure.{AgentBinary, CommandStream, Host, Store}
  alias SymphonyElixir.RemoteRuns.HostRun
  alias SymphonyElixir.{RunStore, TicketEvents}

  # The architectures whose agents a supervisor restarts once they exit: systemd's Linux host
  # agents, and the Windows service of a machine's. A Mac's (`darwin-arm64`) only where launchd
  # runs it under Symphony's job (`supervised_on_a_mac?/1`).
  @updated_arches ~w(amd64 arm64 windows-amd64)
  @mac_arch "darwin-arm64"
  # How long the agent has to come back on the new build once it was sent.
  @deadline_seconds 600
  @first_backoff_seconds 60
  @longest_backoff_seconds 3_600

  @typedoc "How an update ended."
  @type outcome :: :updated | :failed | :refused

  @doc "The architectures whose agents Symphony updates on any host (a Mac's on some: `updated?/1`)."
  @spec updated_arches() :: [String.t()]
  def updated_arches, do: @updated_arches

  @doc """
  After host `host_id` reported, or a run on it ended, at `now`: ends the update in flight when the
  report settles it, else sends `agent.update` when the host's agent is on another build than the
  one served and the host has no run going.
  """
  @spec after_report(String.t(), DateTime.t()) :: :ok
  def after_report(host_id, %DateTime{} = now \\ DateTime.utc_now()) when is_binary(host_id) do
    case Store.write(fn -> decide_and_record(host_id, now) end) do
      {:ok, nil, _events} ->
        :ok

      {:ok, %{command: command} = decided, _events} ->
        log(host_id, decided)
        {:ok, _id} = CommandStream.send(host_id, command)
        :ok

      {:ok, decided, _events} ->
        log(host_id, decided)
    end
  end

  @doc """
  Records that host `host_id`'s agent declined the update in flight, saying `why`: Symphony sends it
  again after the backoff.
  """
  @spec declined(String.t(), String.t(), DateTime.t()) :: :ok
  def declined(host_id, why, %DateTime{} = now \\ DateTime.utc_now()) when is_binary(host_id) and is_binary(why) do
    {:ok, decided, _events} =
      Store.write(fn ->
        case Store.get(Host, host_id) do
          %{agent_update: %{"sent_at" => sent_at} = update} = host when is_binary(sent_at) ->
            finish(host, update, :refused, why, now)

          _none ->
            {:ok, nil, []}
        end
      end)

    if decided, do: log(host_id, decided), else: :ok
  end

  @doc """
  Whether placement puts no new run on `host` at `now`: an update was sent to it and has not ended yet, or its agent is
  behind the served build (`behind?/1`) outside the backoff that follows a failed or refused try at that build
  (`on_old_build/2`). Held, the host's runs end, it goes idle, and its next report or its last run's end sends the update.
  """
  @spec updating?(map(), DateTime.t()) :: boolean()
  def updating?(host, now \\ DateTime.utc_now()) when is_map(host) do
    update = Map.get(host, :agent_update)

    in_flight?(update) or
      case behind_on(host) do
        nil -> false
        served -> not backing_off?(update, served, now)
      end
  end

  @doc """
  The ids of those of `hosts` that take no GitHub job at `now` for their agent's update: each with an update in flight,
  and, of each architecture's hosts that wait for one (`updating?/2`) with no run going, the first by id while none of
  them has one in flight. Its jobs end, it goes idle and it updates; then the next one's turn comes. `hosts` are the ones that could take the job
  and report: one that does not report gets no update, so it must not hold the turn.
  """
  @spec closed_to_jobs([map()], DateTime.t()) :: MapSet.t(String.t())
  def closed_to_jobs(hosts, now \\ DateTime.utc_now()) when is_list(hosts) do
    hosts
    |> Enum.filter(&updating?(&1, now))
    |> Enum.group_by(&Map.get(&1, :agent_arch))
    |> Enum.flat_map(fn {_arch, waiting} -> closed_of_architecture(waiting) end)
    |> MapSet.new(& &1.id)
  end

  defp closed_of_architecture(waiting) do
    case Enum.filter(waiting, &in_flight?(Map.get(&1, :agent_update))) do
      [] -> waiting |> Enum.sort_by(& &1.id) |> Enum.reject(&run_going?/1) |> Enum.take(1)
      in_flight -> in_flight
    end
  end

  @doc """
  Whether `host`'s agent runs another build than the one Symphony serves for its architecture: a host Symphony updates
  (`updated?/1`) that reports its build (`agent_digest`), while a binary is served for it. A host that reports no build is
  never behind.
  """
  @spec behind?(map()) :: boolean()
  def behind?(host) when is_map(host), do: behind_on(host) != nil

  @doc """
  The failed or refused try at the served build that `host`, still behind it, waits out at `now` before the next one: its
  `error` and `retry_at` (ISO 8601). Until then placement gives the host runs on its old build. Nil otherwise.
  """
  @spec on_old_build(map(), DateTime.t()) :: %{error: String.t() | nil, retry_at: String.t()} | nil
  def on_old_build(host, now \\ DateTime.utc_now()) when is_map(host) do
    with served when is_binary(served) <- behind_on(host),
         %{"retry_at" => retry_at} = update <- Map.get(host, :agent_update),
         true <- backing_off?(update, served, now) do
      %{error: update["error"], retry_at: retry_at}
    else
      _not_backing_off -> nil
    end
  end

  @doc """
  What a person reads of `host`'s agent at `now` while it takes runs on its old build (`on_old_build/2`): "Agent update
  failed: " and why, and until when; nil otherwise.
  """
  @spec status(map(), DateTime.t()) :: String.t() | nil
  def status(host, now \\ DateTime.utc_now()) when is_map(host) do
    case on_old_build(host, now) do
      nil -> nil
      %{error: error, retry_at: retry_at} -> "Agent update failed: #{sentence(error)} Takes runs on its old build until the next try at #{SymphonyElixir.Situation.clock(parse(retry_at))}."
    end
  end

  defp sentence(error) when is_binary(error) and error != "", do: String.trim_trailing(error, ".") <> "."
  defp sentence(_none), do: "no reason given."

  # The digest served for `host`'s architecture, when its agent reports another one.
  defp behind_on(host) do
    with digest when is_binary(digest) <- Map.get(host, :agent_digest),
         served when is_binary(served) and served != digest <- served_digest(host) do
      served
    else
      _same_or_unknown -> nil
    end
  end

  @doc """
  Whether Symphony keeps `host`'s agent on the build it serves: one built for an architecture of
  `updated_arches/0`, or a Mac's agent that launchd runs under Symphony's job: the Mac's own machine
  (enrolled by Symphony) or a machine's host VM.
  """
  @spec updated?(map()) :: boolean()
  def updated?(host) when is_map(host) do
    case Map.get(host, :agent_arch) do
      arch when arch in @updated_arches -> true
      @mac_arch -> supervised_on_a_mac?(host)
      _other -> false
    end
  end

  defp supervised_on_a_mac?(%{kind: "machine", created_by: "symphony"}), do: true
  defp supervised_on_a_mac?(%{machine_id: machine_id}) when is_binary(machine_id), do: true
  defp supervised_on_a_mac?(_host), do: false

  defp served_digest(host) do
    with true <- updated?(host),
         {:ok, digest} <- AgentBinary.sha256(host.agent_arch) do
      digest
    else
      _none -> nil
    end
  end

  defp decide_and_record(host_id, now) do
    case Store.get(Host, host_id) do
      nil -> {:ok, nil, []}
      host -> decide(host, Map.get(host, :agent_update), served_digest(host), now)
    end
  end

  # The agent runs the build the update was for: the update ended (or, one backing off, needs no retry).
  defp decide(%{agent_digest: digest} = host, %{"to" => digest} = update, _served, now) when is_binary(digest) do
    if in_flight?(update) do
      finish(host, update, :updated, nil, now)
    else
      {:ok, _host} = Store.update(Host, host.id, %{agent_update: nil}, now)
      {:ok, nil, []}
    end
  end

  defp decide(host, update, served, now) do
    cond do
      in_flight?(update) -> settle_in_flight(host, update, now)
      is_nil(served) or Map.get(host, :agent_digest) in [nil, served] -> {:ok, nil, []}
      backing_off?(update, served, now) -> {:ok, nil, []}
      busy?(host) -> {:ok, nil, []}
      true -> send_update(host, update, served, now, waiting_runs())
    end
  end

  # The update in flight fails when the agent started again since it was sent and still runs the
  # old build, or when the deadline passed; until then Symphony waits.
  defp settle_in_flight(host, %{"sent_at" => sent_at} = update, now) do
    cond do
      started_since?(host, sent_at) -> finish(host, update, :failed, "The agent started again on its old build.", now)
      seconds_since(sent_at, now) >= @deadline_seconds -> finish(host, update, :failed, "The agent did not come back on the new build in #{div(@deadline_seconds, 60)} minutes.", now)
      true -> {:ok, nil, []}
    end
  end

  defp send_update(host, update, served, now, waiting_runs) do
    attempts = if(match?(%{"to" => ^served}, update), do: Map.get(update, "attempts", 0), else: 0) + 1
    from = host.agent_digest
    record = %{"to" => served, "from" => from, "sent_at" => DateTime.to_iso8601(now), "attempts" => attempts}
    {:ok, _host} = Store.update(Host, host.id, %{agent_update: record}, now)
    command = %{type: "agent.update", host_id: host.id, arch: host.agent_arch, sha256: served, waiting_runs: waiting_runs}
    decided = %{outcome: :sent, from: from, to: served, error: nil, command: command}
    {:ok, decided, [event(host.id, decided, now)]}
  end

  defp finish(host, update, outcome, error, now) do
    record =
      case outcome do
        :updated -> nil
        _failed -> update |> Map.delete("sent_at") |> Map.merge(%{"error" => error, "retry_at" => retry_at(update, now)})
      end

    {:ok, _host} = Store.update(Host, host.id, %{agent_update: record}, now)
    decided = %{outcome: outcome, from: update["from"], to: update["to"], error: error}
    {:ok, decided, [event(host.id, decided, now)]}
  end

  defp retry_at(update, now) do
    backoff = min(@first_backoff_seconds * Integer.pow(2, max(Map.get(update, "attempts", 1) - 1, 0)), @longest_backoff_seconds)
    now |> DateTime.add(backoff) |> DateTime.to_iso8601()
  end

  defp in_flight?(%{"sent_at" => sent_at}) when is_binary(sent_at), do: true
  defp in_flight?(_update), do: false

  defp backing_off?(%{"to" => served, "retry_at" => retry_at}, served, now) when is_binary(retry_at), do: compare(now, retry_at) == :lt
  defp backing_off?(_update, _served, _now), do: false

  defp started_since?(host, sent_at) do
    case get_in(host, [:last_report, "agent_started_at"]) do
      started_at when is_binary(started_at) -> compare(started_at, sent_at) == :gt
      _unknown -> false
    end
  end

  # A run or a GitHub runner on the host (a machine: on its host VM either).
  defp busy?(host), do: run_going?(host) or runner_on?(MapSet.new([host | host_vms(host)], & &1.id))

  # A run going on the host: a run spec placed on it (a machine: on its host VM), or a run its last
  # report lists whose runner is alive or starting, never one that waits on a person's answer.
  defp run_going?(host) do
    hosts = [host | host_vms(host)]
    host_ids = MapSet.new(hosts, & &1.id)
    waiting = MapSet.new(waiting_runs())
    specs = for spec <- List.wrap(RunStore.list_run_specs()), is_map(spec), not MapSet.member?(waiting, Map.get(spec, :run_id)), do: spec
    placed = Enum.any?(specs, &MapSet.member?(host_ids, Map.get(&1, :host_id)))
    placed or Enum.any?(hosts, &running_reported?(&1, waiting))
  end

  # Runners that can't be read may be on it: it waits (the log has why).
  defp runner_on?(host_ids) do
    case Runners.fetch_unended() do
      {:ok, runners} -> Enum.any?(runners, &MapSet.member?(host_ids, &1.host_id))
      {:error, _reason} -> true
    end
  end

  # The runs whose runner waits on a person's answer to a question it asked on its ticket.
  defp waiting_runs do
    for %{run_id: run_id, ticket: %{repo_key: repo_key, issue_id: issue_id}} <- List.wrap(RunStore.list_run_specs()),
        HostRun.waiting_step(repo_key, issue_id, run_id) != nil,
        do: run_id
  end

  defp host_vms(%{kind: "machine", id: machine_id}), do: Enum.filter(Store.all(Host), &(Map.get(&1, :machine_id) == machine_id))
  defp host_vms(_host), do: []

  defp running_reported?(host, waiting) do
    case get_in(host, [:last_report, "runs"]) do
      runs when is_list(runs) -> Enum.any?(runs, &(not MapSet.member?(waiting, &1["run_id"]) and (&1["starting"] == true or &1["runner_gone"] != true)))
      _none -> false
    end
  end

  defp event(host_id, decided, now) do
    payload =
      %{host_id: host_id, from: decided.from, to: decided.to, outcome: Atom.to_string(decided.outcome)}
      |> then(&if(decided.error, do: Map.put(&1, :error, decided.error), else: &1))

    {repo_key, issue_id} = TicketEvents.stream(:infrastructure)
    {:ok, event} = TicketEvents.build(repo_key, issue_id, "infrastructure.agent_update", payload, at: now)
    event
  end

  defp log(host_id, %{outcome: outcome, from: from, to: to, error: error}) do
    line = "agent_update outcome=#{outcome} host_id=#{host_id} from=#{from} to=#{to}" <> if(error, do: " reason=#{inspect(error)}", else: "")
    if outcome in [:failed, :refused], do: Logger.warning(line), else: Logger.info(line)
  end

  defp seconds_since(iso, now), do: DateTime.diff(now, parse(iso))
  defp compare(%DateTime{} = left, right), do: DateTime.compare(left, parse(right))
  defp compare(left, right), do: DateTime.compare(parse(left), parse(right))

  defp parse(iso) do
    case DateTime.from_iso8601(iso) do
      {:ok, at, _offset} -> at
      _invalid -> ~U[1970-01-01 00:00:00Z]
    end
  end
end
