defmodule SymphonyElixir.RemoteRuns.SandboxRemoval do
  @moduledoc """
  The one place that decides a sandbox on a host is garbage, and removes it.

  A ticket's runs on a host work in the ticket's sandbox there, a folder its host keeps between runs. A ticket leaves one
  on every host it ran on (its next run goes elsewhere when its last host has no free place and its work is saved), and
  a pull request's run has one of its own. A sandbox holds no place (`SymphonyElixir.RemoteRuns.Places`), only disk, so a
  ticket's sandboxes stay, on every host, for as long as the ticket is open: one of them may hold the only copy of work
  that was never saved or pushed. `decide/2` says which sandbox is garbage, from the ticket's state, its `run.dispatched`,
  `work.save_asked`, `run.finished` and `run.removed` events, the run specs Symphony keeps, and how each removal's
  command stands with its host:

  | The sandbox of a ticket on host H | It is | From when |
  | --- | --- | --- |
  | Symphony keeps a run spec of the ticket on H | kept | a run is going there, or waits on a person's answer |
  | its removal was decided (a `run.removed` on H with no run sent to H since), for the ticket's end, and the ticket is open again | kept | the ticket was reopened: the sandbox may hold the only copy of its work |
  | its removal was decided, in any other case | garbage | see below |
  | the ticket is in a terminal state and Symphony keeps no run spec of it | garbage | the ticket's end, or the end of its last kept run; with an agent session Symphony was never sent, the end of a run that saves it |
  | anything else: the ticket is open | kept | |

  A sandbox may hold the only copy of an agent's session: its run was lost, or stopped while its host was silent. Such a
  sandbox of an ended ticket that its host lists is first sent a run that saves the ticket's work and the sessions
  (`SymphonyElixir.RemoteRuns.Dispatcher.save_work/3`), whose end removes it. What is removed with a session in it all the
  same (that run found none, Start over, a VM a person deleted) is told on the ticket
  (`SymphonyElixir.RemoteRuns.SessionTranscripts.tell_lost/2`).

  A pull request's own sandbox (`run-<run id>`) is garbage once its run finished and its spec is gone. A sandbox whose
  name Symphony does not know (another Symphony's, a repository it does not have, a ticket it has no record of) is left
  alone, and so is every sandbox of a ticket whose record, events or run specs can't be read: nothing is done, and the
  log says why.

  A ticket has ended when its record holds a terminal state of its repository and is settled in it
  (`SymphonyElixir.TicketState.settled?/1`). A mover that writes its target on the record before the tracker is asked,
  and puts the phase back when the move is not made (`SymphonyElixir.TransitionGuard`,
  `SymphonyElixir.AgentTools.Linear`), marks the record as not settled in the same write, and drops the mark in the write
  that confirms the move or puts the phase back. A ticket not settled in a terminal state is open to every reader here:
  nothing of it is removed or forgotten, whichever trigger asks.

  A removal sends `run.stop` then `run.remove` and records `run.removed` on the ticket, with why (`reason`:
  `ticket_ended`, `start_over`, `run_ended` or `vm_deleted`; `SymphonyElixir.RemoteRuns.Dispatcher.remove_run_sandbox/3`). A host's
  agent removes a sandbox only for the latest run it holds in it, and acks a removal that names any other run without
  doing anything, so the removal names the run the host reports for that sandbox (its `runs` entry), else the latest
  run the ticket's events sent there (`SymphonyElixir.RemoteRuns.Placement.runs_on/2`). Start over, which may come
  between a run's dispatch or its end and the host's next report, names the runs Symphony keeps there and the last run
  the ticket's events sent there as well. Once a removal was decided, a host that lists the sandbox in a later report
  is answered by how the removal's command stands (`SymphonyElixir.Infrastructure.CommandStream.removal/3`):

    * it still waits for the host's agent: nothing more is sent;
    * the command stream no longer holds it and the agent never acked it (Symphony restarted): it is sent again;
    * the agent acked it and lists the sandbox with another run: that run's removal is sent, once, since it is then a
      removal the ticket holds too. With no run reported, the ticket's earlier runs there are named one by one, newest
      first;
    * the agent acked it and lists the sandbox with the same run, or with no run left to name, in two reports since
      the ack: the host did not do what it acked. That is recorded once on the infrastructure stream
      (`infrastructure.sandbox_not_removed`); nothing is sent again and no person is asked. The first report that
      lists it after the ack proves nothing, since the agent may have read its sandboxes before it removed this one:
      it is only noted on the command (`SymphonyElixir.Infrastructure.CommandStream.removal_listed/4`).

  A `run.removed` recorded for a run a full host declined (`SymphonyElixir.RemoteRuns.RunnerLoss.start_declined/4`) says
  no sandbox was made for that run: it is no removal of the ticket's sandbox, and the run is none that went into it.

  It acts when Symphony comes to know, and on nothing else:

    * a ticket's end: each mover calls `after_phase_entered/3` once its move into a terminal state was made (after the
      tracker's answer, never on the record's phase written ahead of it: `SymphonyElixir.TransitionGuard`, which
      every move of Symphony's and of a person goes through, `SymphonyElixir.AgentTools.Linear` for an agent's own
      move, and `SymphonyElixir.QaSeed`, which asks no tracker), and the
      orchestrator hands over a terminal ticket it stops (`after_ticket_ended/2`, from
      `SymphonyElixir.WorkspaceRemoval`). The ticket's record is read again: only a ticket whose record holds a
      terminal state has ended. Its sandbox is removed from every host its events or the hosts' last reports place it
      on, and the work saved for it is forgotten once every removal was sent;
    * the end of a run (`SymphonyElixir.RemoteRuns.Dispatcher.finish/1`): a ticket that ended while Symphony kept a
      run spec of it is handled then, as above;
    * a host's report (`after_host_report/2`, from `SymphonyElixir.Infrastructure.report_host/3`): each sandbox the
      report lists is decided again. This is what ends a sandbox whose command was lost, one on a host that was away,
      one a trigger above missed, and one left by an older build;
    * Symphony's start (`start_reconcile/0`): the same check as a report's, from each host's stored last report. The
      command stream is empty then, so a removal the ticket holds for a sandbox that report lists is sent again
      whatever the report's time; and each ticket Symphony keeps saved work of is asked whether it ended, so the work
      of one whose trigger was missed, and that no host lists any more, is forgotten.

  Start over removes the ticket's sandbox from every host whatever its state (`remove_from_every_host/1`), and a person
  who deletes a ticket's VM on a Mac removes it from that one (`remove_from_host/2`).

  A removal that fails never fails what called it: a move that was made stays made, a report is taken, a run's end
  goes on. What it raised is logged with its cause, and the next report of a host that lists the sandbox decides again.
  """

  require Logger

  alias SymphonyElixir.{Config, Infrastructure, PrRun, RunStore, TicketEvents, TicketState, WorkspaceRemoval}
  alias SymphonyElixir.FailureCause
  alias SymphonyElixir.Infrastructure.CommandStream
  alias SymphonyElixir.RemoteRuns.{Dispatcher, HostRun, Placement, Places, SavedWork, SessionTranscripts}

  # A pull request's run: its repository and the pull request's number.
  @pull_request_run ~r/\Apr-(.+)-(\d+)-\d+-\d+\z/
  @event_types ~w(run.dispatched work.save_asked work.saved work.save_failed run.finished run.removed)

  @type ticket :: %{repo_key: String.t(), issue_id: String.t()}

  @typedoc """
  A sandbox on a host: the latest run in it as the host reported it (nil when no report says, and the ticket's events
  do), when a report of the host last listed it (nil when none did), and whether it was made for that run alone.
  """
  @type sandbox :: %{host_id: String.t(), run_id: String.t() | nil, listed_at: DateTime.t() | nil, own?: boolean()}

  @typedoc """
  What a decision reads of the sandbox's ticket: whether it is in a terminal state, its events of `@event_types` in the
  order they were recorded, the runs of it Symphony keeps a spec for, and how the `run.remove` of each removal it holds
  stands with its host (`SymphonyElixir.Infrastructure.CommandStream.removal/3`; one not named is `:lost`). `at_start?`
  says the facts are read at Symphony's start, from a stored report: a removal whose command is lost is then sent again
  whenever that report came.
  """
  @type facts :: %{
          required(:ended?) => boolean(),
          required(:events) => [map()],
          required(:kept) => [%{run_id: String.t(), host_id: String.t() | nil}],
          required(:commands) => %{{String.t(), String.t()} => CommandStream.removal()},
          optional(:at_start?) => boolean()
        }

  @type reason :: :ticket_ended | :run_ended | :remove_lost | :another_run
  @typedoc """
  What to do with a sandbox: nothing, remove it by the run named, note that its host listed it in the first report since
  it acked that run's removal, or record that its host did not remove it for that run.
  """
  @type decision ::
          :keep | {:remove, String.t(), reason()} | {:listed_after_ack, String.t()} | {:not_removed, String.t()}

  @doc """
  Whether `sandbox` is garbage, from `facts` (see the moduledoc): `{:remove, run_id, reason}` with the run its removal
  names, `{:listed_after_ack, run_id}` when its host acked that run's removal and lists it in the first report since,
  `{:not_removed, run_id}` when it lists it in a later one, else `:keep`. It reads nothing else.
  """
  @spec decide(sandbox(), facts()) :: decision()
  def decide(%{own?: true, run_id: run_id, host_id: host_id} = sandbox, facts) do
    cond do
      Enum.any?(facts.kept, &(&1.run_id == run_id)) -> :keep
      removal = Enum.find(facts.events, &(removal_on?(&1, host_id) and run_of(&1) == run_id)) -> after_removal(sandbox, removal, facts, [])
      Enum.any?(facts.events, &(&1.type == "run.finished" and run_of(&1) == run_id)) -> {:remove, run_id, :run_ended}
      true -> :keep
    end
  end

  def decide(%{host_id: host_id} = sandbox, facts) do
    runs = Placement.runs_on(facts.events, host_id)
    run_id = sandbox.run_id || List.first(runs)

    cond do
      run_id == nil -> :keep
      Enum.any?(facts.kept, &(&1.host_id == host_id)) -> :keep
      removal = decided_removal(facts, sandbox, runs) -> follow_up(sandbox, removal, facts, runs)
      facts.ended? and facts.kept == [] -> {:remove, run_id, :ticket_ended}
      true -> :keep
    end
  end

  # A removal decided for the ticket's end is carried no further once the ticket is open again: the saved work was
  # forgotten at that end, so a sandbox a host still lists may hold the only copy of what the ticket goes on from.
  defp follow_up(sandbox, removal, facts, runs) do
    reopened? = not facts.ended? and field(removal.payload, :reason) == "ticket_ended"
    if reopened?, do: :keep, else: after_removal(sandbox, removal, facts, runs)
  end

  # The removal of the ticket's sandbox on the host that still stands: one recorded since the last run sent there (a run
  # sent since made the sandbox anew), the one that names the run the host reports when there is one, else the last.
  # What a full host's decline recorded is none: no sandbox was made for that run.
  defp decided_removal(facts, %{host_id: host_id, run_id: reported}, runs) do
    declined = for %{type: "run.finished", payload: payload} = event <- facts.events, field(payload, :ended_because) == "host_full", do: run_of(event)
    since_last_run = facts.events |> Enum.reverse() |> Enum.take_while(&(not (start?(&1) and host_of(&1) == host_id and run_of(&1) in runs)))
    removals = Enum.filter(since_last_run, &(removal_on?(&1, host_id) and run_of(&1) not in declined))
    Enum.find(removals, &(run_of(&1) == reported)) || List.first(removals)
  end

  # A removal decided is over unless its host listed the sandbox again since. Then its command says what is left to do.
  # At Symphony's start the stored report is all there is, and a command the restart lost is sent again.
  defp after_removal(%{listed_at: %DateTime{} = listed_at, host_id: host_id} = sandbox, %{at: %DateTime{} = removed_at} = removal, facts, runs) do
    run_id = run_of(removal)
    command = Map.get(facts.commands, {host_id, run_id}, :lost)
    listed_since? = DateTime.compare(listed_at, removed_at) == :gt

    case command do
      :lost when listed_since? -> {:remove, run_id, :remove_lost}
      :lost -> if Map.get(facts, :at_start?, false), do: {:remove, run_id, :remove_lost}, else: :keep
      {:acked, first_listed_at} when listed_since? -> after_ack(sandbox, run_id, first_listed_at, facts, runs)
      _pending_or_not_listed_since -> :keep
    end
  end

  defp after_removal(_sandbox_not_listed, _removal, _facts, _runs), do: :keep

  # The agent acked the removal and lists the sandbox still: it holds another run in it, whose removal goes once, or
  # it did not remove what it acked, which only a report later than the first one since the ack says.
  defp after_ack(%{host_id: host_id, run_id: reported, listed_at: listed_at}, run_id, first_listed_at, facts, runs) do
    removed = for event <- facts.events, removal_on?(event, host_id), into: MapSet.new(), do: run_of(event)
    another = if reported, do: [reported], else: runs

    case Enum.find(another, &(not MapSet.member?(removed, &1))) do
      nil -> if later_report?(listed_at, first_listed_at), do: {:not_removed, run_id}, else: {:listed_after_ack, run_id}
      other -> {:remove, other, :another_run}
    end
  end

  defp later_report?(listed_at, %DateTime{} = first_listed_at), do: DateTime.compare(listed_at, first_listed_at) == :gt
  defp later_report?(_listed_at, nil), do: false

  defp removal_on?(event, host_id), do: event.type == "run.removed" and host_of(event) == host_id
  defp start?(event), do: event.type in ["run.dispatched", "work.save_asked"]
  defp run_of(event), do: field(event.payload, :run_id) || Map.get(event, :run_id)
  defp host_of(event), do: field(event.payload, :host_id)
  defp field(payload, key), do: Map.get(payload, key) || Map.get(payload, Atom.to_string(key))

  @doc """
  Decides each sandbox `host`'s report at `reported_at` lists (see the moduledoc): one that is garbage is removed, and
  the sandboxes of a ticket that ended go from every host, with its saved work. A host that lists none has none
  removed.
  """
  @spec after_host_report(map(), DateTime.t()) :: :ok
  def after_host_report(%{id: host_id} = host, %DateTime{} = reported_at) when is_binary(host_id) do
    decide_each_listed(host, reported_at, false)
  end

  defp decide_each_listed(%{id: host_id} = host, reported_at, at_start?) do
    for name <- listed(host) do
      safely("Sandbox #{name} on host #{host_id} was left as it is", fn ->
        name |> identify(host, reported_at) |> decide_listed(name, at_start?)
      end)
    end

    :ok
  end

  # A removal never fails what called it (a move that was made, a host's report, a run's end): what it raised is
  # logged with its cause, and the next report of a host that lists the sandbox decides again.
  defp safely(what, removal) do
    removal.()
    :ok
  catch
    kind, reason ->
      Logger.error("#{what}: the removal failed: #{Exception.format(kind, reason, __STACKTRACE__)}")
      :ok
  end

  # A pull request's own sandbox is never an ended ticket's: `identify/3` says so.
  defp decide_listed(nil = _unknown_name, _name, _at_start?), do: :ok

  defp decide_listed({ticket, sandbox, ended?}, name, at_start?) do
    case read_facts(ticket, ended?, at_start?) do
      {:ok, %{ended?: true} = facts, hosts} -> end_ticket(ticket, facts, hosts)
      {:ok, facts, _hosts} -> remove_if_garbage(ticket, sandbox, facts)
      {:error, reason} -> Logger.warning("Sandbox #{name} on host #{sandbox.host_id} was left as it is: ticket #{ticket.issue_id}: #{sentence(reason)}")
    end
  end

  @doc """
  `after_ticket_ended/2` when `phase`, which the ticket `issue_id` of `repo_key` was moved into, is a terminal state of
  its repository; nothing for any other phase. A mover calls it once its move was made, never for a phase it wrote on the
  record ahead of the tracker's answer.
  """
  @spec after_phase_entered(String.t() | nil, String.t() | nil, String.t() | nil) :: :ok
  def after_phase_entered(repo_key, issue_id, phase) when is_binary(repo_key) and is_binary(issue_id) do
    safely("The sandboxes of ticket #{issue_id} were left as they are", fn ->
      if ended?(repo_key, phase), do: after_ticket_ended(repo_key, issue_id), else: :ok
    end)
  end

  def after_phase_entered(_repo_key, _issue_id, _phase), do: :ok

  @doc """
  Removes the sandbox of the ticket `issue_id` of `repo_key` from every host its events or the hosts' last reports place
  it on, and forgets the work saved for it once every removal was sent, when the ticket has ended: its record holds a
  terminal state of its repository. A ticket whose record holds any other state, or none, is open, and nothing of it
  is touched. A run spec Symphony still keeps of an ended ticket keeps its sandboxes and its saved work until that run
  ends (`SymphonyElixir.RemoteRuns.Dispatcher.finish/1` calls this again). What could not be read or sent is logged, and
  the next report of each host decides again.
  """
  @spec after_ticket_ended(String.t(), String.t()) :: :ok
  def after_ticket_ended(repo_key, issue_id) when is_binary(repo_key) and is_binary(issue_id) do
    ticket = %{repo_key: repo_key, issue_id: issue_id}

    safely("The sandboxes of ended ticket #{issue_id} were left as they are", fn ->
      with {:ok, true} <- recorded_end(ticket),
           {:error, reason} <- end_recorded(ticket) do
        Logger.warning("The sandboxes of ended ticket #{issue_id} were left as they are: #{sentence(reason)}")
      end
    end)
  end

  defp end_recorded(ticket), do: with({:ok, facts, hosts} <- read_facts(ticket, true), do: end_ticket(ticket, facts, hosts))

  # Whether the ticket has ended, the one reading of it for every trigger: its record holds a terminal state of its
  # repository and is settled in it. A phase a mover wrote ahead of the tracker's answer may still be put back, so a
  # ticket not settled in it is open. `:unknown` for a ticket with no record here, `:unread` when it can't be read.
  defp recorded_end(%{repo_key: repo_key, issue_id: issue_id}) do
    case RunStore.get_ticket_state(issue_id) do
      %{repo_key: ^repo_key} = record ->
        {:ok, TicketState.settled?(record) and ended?(repo_key, Map.get(record, :phase))}

      {:error, reason} ->
        Logger.warning("The sandboxes of ticket #{issue_id} were left as they are: its record could not be read (#{inspect(reason)})")
        :unread

      _no_record_or_another_repository ->
        :unknown
    end
  end

  # The ticket ended: its sandbox goes from every host, and its saved work once every removal was sent and no run of
  # it is kept. A sandbox whose agent session Symphony was never sent goes once a run saved it.
  defp end_ticket(ticket, facts, hosts) do
    :ok = file_saved_sessions(ticket)
    results = for sandbox <- sandboxes_of(ticket, facts, hosts), do: end_sandbox(ticket, sandbox, facts)

    case Enum.find(results, &match?({:error, _reason}, &1)) do
      nil -> if facts.kept == [] and :saving not in results, do: forget_saved_work(ticket), else: :ok
      error -> error
    end
  end

  defp end_sandbox(ticket, sandbox, facts) do
    with {:remove, _run_id, :ticket_ended} <- decide(sandbox, facts),
         true <- holds_unsent_session?(ticket, sandbox, facts) do
      save_sessions(ticket, sandbox.host_id)
    else
      _nothing_to_save -> remove_if_garbage(ticket, sandbox, facts)
    end
  end

  # Whether the sandbox may hold the only copy of a session (its run was lost, or stopped while its host was
  # silent), and no run was sent there for it since. A sandbox its host does not list holds nothing.
  defp holds_unsent_session?(_ticket, %{listed_at: nil}, _facts), do: false

  defp holds_unsent_session?(%{issue_id: issue_id}, %{host_id: host_id}, facts),
    do: not saved_since_last_run?(facts.events, host_id) and SessionTranscripts.unsent_on_host(issue_id, host_id) != []

  # A save a full host declined says neither, and is asked again.
  defp saved_since_last_run?(events, host_id) do
    since = events |> Enum.reverse() |> Enum.take_while(&(not (&1.type == "run.dispatched" and host_of(&1) == host_id)))
    asked = for %{type: "work.save_asked"} = event <- since, host_of(event) == host_id, do: run_of(event)
    Enum.any?(since, &(&1.type in ["work.saved", "work.save_failed"] and run_of(&1) in asked))
  end

  # The run that saves the ticket's work sends the sessions too (`Dispatcher.save_work/3`), and its end removes the
  # sandbox (`Dispatcher.finish/1`). While its host has no place for it, each report of the host asks again.
  defp save_sessions(%{issue_id: issue_id} = ticket, host_id) do
    run_id = "#{issue_id}-save-#{System.system_time(:microsecond)}"

    case HostRun.dispatcher().save_work(Map.put(ticket, :identifier, identifier(issue_id)), host_id, run_id: run_id) do
      {:ok, ^run_id} -> Logger.info("The sandbox of ended ticket #{issue_id} on host #{host_id} goes once its agent's session is kept run_id=#{run_id}")
      {_held_or_error, reason} -> Logger.warning("The sandbox of ended ticket #{issue_id} on host #{host_id} stays until its agent's session is kept: #{FailureCause.describe(reason)}")
    end

    :saving
  end

  defp identifier(issue_id) do
    case RunStore.get_ticket_state(issue_id) do
      %{issue_identifier: identifier} when is_binary(identifier) -> identifier
      _unnamed_or_unread -> issue_id
    end
  end

  defp file_saved_sessions(%{repo_key: repo_key, issue_id: issue_id}) do
    with {:error, why} <- SavedWork.file_sessions(repo_key, issue_id) do
      Logger.warning("A session in the saved work of ticket #{issue_id} is not on it yet: #{why}")
      :ok
    end
  end

  @doc """
  Removes the sandbox of `ticket` from every host its events or the hosts' last reports place it on, whatever the
  ticket's state and whatever run of it Symphony keeps: it starts over. On each host the removal names the run decided
  for the sandbox and every run Symphony keeps there, which ends them: the host's agent removes the sandbox for the
  latest of them. `:ok` once every removal was sent (none is `:ok` too); else why the first one was not, or why the
  ticket's sandboxes could not be read.
  """
  @spec remove_from_every_host(ticket()) :: :ok | {:error, term()}
  def remove_from_every_host(%{repo_key: repo_key, issue_id: issue_id}) when is_binary(repo_key) and is_binary(issue_id) do
    ticket = %{repo_key: repo_key, issue_id: issue_id}

    :ok = file_saved_sessions(ticket)

    with {:ok, %{kept: kept} = facts, hosts} <- read_facts(ticket, true) do
      facts = %{facts | kept: []}
      results = for sandbox <- sandboxes_of(ticket, facts, hosts), do: start_over(ticket, sandbox, facts, kept)
      Enum.find(results, :ok, &match?({:error, _reason}, &1))
    end
  end

  # The removal decided for the sandbox, then one for each run it did not name that the host's agent may hold as the
  # sandbox's latest: the runs Symphony keeps there, and the last run the ticket's events sent there, which may have
  # finished since the host's last report, unless its removal already stands.
  defp start_over(ticket, %{host_id: host_id} = sandbox, facts, kept) do
    decision = decide(sandbox, facts)
    decided = carry_out(decision, ticket, sandbox, :start_over)
    named = with {:remove, run_id, _reason} <- decision, do: run_id
    runs = Placement.runs_on(facts.events, host_id)
    standing = decided_removal(facts, sandbox, runs)
    sent = runs |> Enum.take(1) |> Enum.reject(&(standing != nil and run_of(standing) == &1))
    going = for %{host_id: ^host_id, run_id: run_id} <- kept, do: run_id
    removed = for run_id <- Enum.uniq(going ++ sent), run_id != named, do: remove(ticket, host_id, run_id, :start_over)
    Enum.find([decided | removed], :ok, &match?({:error, _reason}, &1))
  end

  @doc """
  Removes the sandbox `name` from `host`, whatever the ticket's state, as a person asks who deletes the ticket's VM there:
  the ticket's other sandboxes and its saved work stay. The removal names the run the host reports in it and the last one
  the ticket's events sent there, and is sent again when one of them was asked before. `:unknown_ticket` for a name
  Symphony does not know, `:no_run_known` when nothing says which run it is of; else why it could not be read or sent.
  """
  @spec remove_from_host(String.t(), map()) :: :ok | {:error, term()}
  def remove_from_host(name, %{id: host_id} = host) when is_binary(name) do
    with {ticket, sandbox, ended?} <- identify(name, host, reported_at(host)) || {:error, :unknown_ticket},
         {:ok, facts, _hosts} <- read_facts(ticket, ended?) do
      asked = for event <- facts.events, removal_on?(event, host_id), do: run_of(event)
      latest = if sandbox.own?, do: [], else: facts.events |> Placement.runs_on(host_id) |> Enum.take(1)

      case Enum.uniq(List.wrap(sandbox.run_id) ++ latest) do
        [] -> {:error, :no_run_known}
        run_ids -> remove_each(ticket, host_id, run_ids, asked)
      end
    end
  end

  defp remove_each(ticket, host_id, run_ids, asked) do
    removals = for run_id <- run_ids, do: {run_id, if(run_id in asked, do: :remove_lost, else: :vm_deleted)}
    removed = for {run_id, reason} <- removals, do: remove(ticket, host_id, run_id, reason)
    Enum.find(removed, :ok, &match?({:error, _reason}, &1))
  end

  @typedoc "The ticket a sandbox was made for: its `identifier` and `title` as Symphony's record has them, nil where it has none."
  @type named_ticket :: %{
          repo_key: String.t(),
          issue_id: String.t(),
          identifier: String.t() | nil,
          title: String.t() | nil
        }

  @doc "The ticket, or the pull request, the sandbox `name` was made for; nil for a name Symphony does not know."
  @spec find_ticket(String.t()) :: named_ticket() | nil
  def find_ticket("run-" <> run_id) do
    with [_run_id, repo_key, number] <- Regex.run(@pull_request_run, run_id) do
      issue_id = PrRun.issue_id(repo_key, String.to_integer(number))
      %{repo_key: repo_key, issue_id: issue_id, identifier: "#{repo_key} ##{number}", title: nil}
    end
  end

  def find_ticket(name) when is_binary(name) do
    Enum.find_value(repo_keys(), fn repo_key ->
      with true <- String.starts_with?(name, repo_key <> "-"),
           issue_id = String.replace_prefix(name, repo_key <> "-", ""),
           %{repo_key: ^repo_key} = record <- RunStore.get_ticket_state(issue_id) do
        %{repo_key: repo_key, issue_id: issue_id, identifier: Map.get(record, :issue_identifier), title: Map.get(record, :title)}
      else
        _another_repository_or_unknown -> nil
      end
    end)
  end

  @doc """
  Runs `reconcile/0` in a task of `SymphonyElixir.TaskSupervisor` (started before the orchestrator, which calls this at
  its start), so startup does not wait on it.
  """
  @spec start_reconcile() :: :ok
  def start_reconcile do
    {:ok, _task} = Task.Supervisor.start_child(SymphonyElixir.TaskSupervisor, &reconcile/0)
    :ok
  end

  @doc """
  What Symphony's start decides, from what it holds then: `after_host_report/2` for every host, from its last stored
  report and when it came, with a removal whose command the restart lost sent again; then `after_ticket_ended/2` for each
  ticket it keeps saved work of, so the work of an ended ticket no host lists is forgotten.
  """
  @spec reconcile() :: :ok
  def reconcile do
    for %{last_report: %{}} = host <- List.wrap(with({:error, _unread} <- Infrastructure.list_hosts(), do: [])) do
      decide_each_listed(host, reported_at(host), true)
    end

    for ticket <- SavedWork.list_tickets(), do: after_ticket_ended(ticket.repo_key, ticket.issue_id)
    :ok
  end

  defp remove_if_garbage(ticket, sandbox, facts), do: sandbox |> decide(facts) |> carry_out(ticket, sandbox, if(facts.ended?, do: :ticket_ended, else: :start_over))

  # `cause` is why the ticket's sandbox goes when the decision follows up an earlier removal: the ticket's end, or
  # its Start over.
  defp carry_out({:remove, run_id, :remove_lost}, ticket, sandbox, _cause), do: remove(ticket, sandbox.host_id, run_id, :remove_lost)
  defp carry_out({:remove, run_id, :another_run}, ticket, sandbox, cause), do: remove(ticket, sandbox.host_id, run_id, cause)
  defp carry_out({:remove, run_id, :run_ended}, ticket, sandbox, _cause), do: remove(ticket, sandbox.host_id, run_id, :run_ended)
  defp carry_out({:remove, run_id, _reason}, ticket, sandbox, :start_over), do: remove(ticket, sandbox.host_id, run_id, :start_over)
  defp carry_out({:remove, run_id, reason}, ticket, sandbox, _cause), do: remove(ticket, sandbox.host_id, run_id, reason)
  defp carry_out({:listed_after_ack, run_id}, _ticket, sandbox, _cause), do: CommandStream.removal_listed(sandbox.host_id, run_id, sandbox.listed_at)
  defp carry_out({:not_removed, run_id}, ticket, sandbox, _cause), do: record_not_removed(ticket, sandbox, run_id)
  defp carry_out(:keep, _ticket, _sandbox, _cause), do: :ok

  # A removal the ticket holds is sent again and records nothing; one recorded says why (`reason`).
  defp remove(ticket, host_id, run_id, reason) do
    opts = [record: reason != :remove_lost, reason: reason]

    case Dispatcher.remove_run_sandbox(ticket, %{run_id: run_id, host_id: host_id}, opts) do
      :ok ->
        Logger.info("Removed the sandbox of #{ticket.issue_id} from host #{host_id} run_id=#{run_id} reason=#{reason}")
        SessionTranscripts.tell_lost(ticket, host_id)

      {:error, why} = error ->
        Logger.warning("The sandbox of #{ticket.issue_id} on host #{host_id} was not removed run_id=#{run_id}: #{inspect(why)}")
        error
    end
  end

  # Once per host and run (the event's own key): a fault of the host, which no person is asked about.
  defp record_not_removed(ticket, %{host_id: host_id} = sandbox, run_id) do
    name = if sandbox.own?, do: Places.own_sandbox(run_id), else: Places.ticket_sandbox(ticket.repo_key, ticket.issue_id)

    payload = %{host_id: host_id, sandbox: name, run_id: run_id}

    with {:ok, event} <- TicketEvents.build_subject(:infrastructure, "infrastructure.sandbox_not_removed", payload, []),
         {:ok, :ok, [%{id: id} = stored]} when id == event.id <- RunStore.infrastructure_transaction(fn -> {:ok, :ok, [event]} end) do
      TicketEvents.notify(stored)
      Logger.warning("Host #{host_id} took the removal of sandbox #{name} and still lists it run_id=#{run_id} outcome=failed")
    end

    :ok
  end

  defp forget_saved_work(%{repo_key: repo_key, issue_id: issue_id}) do
    with {:error, why} <- SavedWork.forget(repo_key, issue_id), do: Logger.warning("The saved work of ended ticket #{issue_id} was not removed: #{why}")
    :ok
  end

  # Where the ticket's sandbox is: on each host whose last report lists it, and on each host its events started a run
  # on that no report speaks for.
  defp sandboxes_of(%{repo_key: repo_key, issue_id: issue_id}, facts, hosts) do
    name = Places.ticket_sandbox(repo_key, issue_id)

    listed =
      for %{id: host_id} = host <- hosts, name in listed(host) do
        %{host_id: host_id, run_id: reported_run(host, issue_id), listed_at: reported_at(host), own?: false}
      end

    started_on = for event <- facts.events, start?(event), host_id = host_of(event), uniq: true, do: host_id
    listing = MapSet.new(listed, & &1.host_id)
    listed ++ for(host_id <- started_on, not MapSet.member?(listing, host_id), do: %{host_id: host_id, run_id: nil, listed_at: nil, own?: false})
  end

  # The ticket and the sandbox a listed name stands for, and whether the ticket ended; nil for a name Symphony does not
  # know, which is left alone.
  defp identify("run-" <> run_id, host, reported_at) do
    with [_run_id, repo_key, number] <- Regex.run(@pull_request_run, run_id) do
      ticket = %{repo_key: repo_key, issue_id: PrRun.issue_id(repo_key, String.to_integer(number))}
      {ticket, %{host_id: host.id, run_id: run_id, listed_at: reported_at, own?: true}, false}
    end
  end

  defp identify(name, host, reported_at) do
    Enum.find_value(repo_keys(), fn repo_key ->
      with true <- String.starts_with?(name, repo_key <> "-"),
           issue_id = String.replace_prefix(name, repo_key <> "-", ""),
           {:ok, ended?} <- recorded_end(%{repo_key: repo_key, issue_id: issue_id}) do
        sandbox = %{host_id: host.id, run_id: reported_run(host, issue_id), listed_at: reported_at, own?: false}
        {%{repo_key: repo_key, issue_id: issue_id}, sandbox, ended?}
      else
        _another_repository_or_unknown -> nil
      end
    end)
  end

  # With the repositories unread no name is known, and every sandbox is left alone.
  defp repo_keys, do: for({:ok, repos} <- [Config.repos()], %{name: repo_key} when is_binary(repo_key) <- repos, do: repo_key)

  # The repository's own terminal states say whether its ticket ended. A ticket of a repository Symphony does not
  # have, or whose settings can't be read now, has not: the next report of a host that lists its sandbox asks again.
  defp ended?(repo_key, phase) do
    case Config.settings_for_repo(repo_key) do
      {:ok, settings} -> WorkspaceRemoval.ended_state?(phase, settings.tracker.terminal_states)
      {:error, _unknown_or_unread} -> false
    end
  end

  defp read_facts(%{issue_id: issue_id}, ended?, at_start? \\ false) do
    with {:events, events} when is_list(events) <- {:events, TicketEvents.query(issue_id, types: @event_types, limit: :all)},
         {:run_specs, specs} when is_list(specs) <- {:run_specs, RunStore.list_run_specs()},
         {:hosts, hosts} when is_list(hosts) <- {:hosts, Infrastructure.list_hosts()} do
      kept = for %{run_id: run_id, ticket: %{issue_id: ^issue_id}} = spec <- specs, do: %{run_id: run_id, host_id: Map.get(spec, :host_id)}

      commands =
        for %{type: "run.removed"} = event <- events, host_id = host_of(event), run_id = run_of(event), into: %{} do
          {{host_id, run_id}, CommandStream.removal(host_id, run_id)}
        end

      {:ok, %{ended?: ended?, events: events, kept: kept, commands: commands, at_start?: at_start?}, hosts}
    else
      {what, {:error, reason}} -> {:error, {what, reason}}
    end
  end

  defp sentence({:events, reason}), do: "its events could not be read (#{FailureCause.describe(reason)})."
  defp sentence({:run_specs, reason}), do: "the runs Symphony keeps could not be read (#{FailureCause.describe(reason)})."
  defp sentence({:hosts, reason}), do: "the hosts could not be read (#{FailureCause.describe(reason)})."
  defp sentence(reason), do: "a removal was not sent (#{FailureCause.describe(reason)})."

  defp listed(host), do: get_in(host, [:last_report, "capacity", "sandboxes"]) || []

  # The latest run the host reported in the ticket's sandbox.
  defp reported_run(host, issue_id) do
    Enum.find_value(get_in(host, [:last_report, "runs"]) || [], fn run ->
      run_id = run["run_id"]
      if is_binary(run_id) and Places.issue_of_run(run_id) == issue_id, do: run_id
    end)
  end

  # A host that reported holds when, as Symphony itself wrote it (`SymphonyElixir.Infrastructure.report_host/3`).
  defp reported_at(%{last_reported_at: iso}) do
    {:ok, at, _offset} = DateTime.from_iso8601(iso)
    at
  end
end
