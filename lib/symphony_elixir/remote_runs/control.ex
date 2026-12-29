defmodule SymphonyElixir.RemoteRuns.Control do
  @moduledoc """
  What Symphony sends down a host's command stream (`SymphonyElixir.Infrastructure.CommandStream`)
  to the runs placed on it, and what the host's agent acks.

  An answer to a run's question is an `answer` command naming the run (`run_id`), the question
  (`question_id`) and the `answer`: the Director's text, the option it picked (by number, nil for
  words of their own) and that option's label (`SymphonyElixir.RemoteRuns.RunQuestions.send_answer/1`
  sends it). The command stream keeps commands in memory, so an answer is also sent from what is
  stored: when a host's stream connects (`connect/2`), every answer to a question one of its runs
  asked that its agent never acked goes down it, whether it was given while no stream was
  connected, while the run's spec named no host, or before Symphony restarted. Once the agent acks
  it (`acknowledge/2`), it is recorded as delivered and not sent again.

  The Conductor's steer of a run on a host is a `run.steer` command naming the run, the steer
  (`steer_id`) and its `text` (`send_steer/2`); the host's agent hands it to the run's runner, which
  opens the agent's next turn with it (`SymphonyElixir.Runner.Steers`). The steer is stored as pending
  when it is sent (`RunStore.put_pending_steer/2`), so a restart does not lose it: the pending steers
  of a run still on a host go down its stream again at startup (`resend_pending_steers/0`) and when
  the host connects. It leaves the store once answered: acked, it is recorded on the ticket as
  delivered at the run's next turn (`SymphonyElixir.Conductor.Steer.record/3`); declined by the agent
  (`decline/4`: no runner of the run on the host will take it), or still pending when the run ends
  (`drop_pending_steers/2`), it is recorded as undelivered with the reason, which the Conductor reads
  (`SymphonyElixir.Conductor.Steer.record_undelivered/3`). A steer for a run that ended, or that no
  host holds yet, is refused, saying so.
  """

  require Logger

  alias SymphonyElixir.Conductor.Steer
  alias SymphonyElixir.FailureCause
  alias SymphonyElixir.GitHubRunners.Runners
  alias SymphonyElixir.Infrastructure
  alias SymphonyElixir.Infrastructure.{Address, AgentUpdate, CommandStream, DataCopy, HostCommand}
  alias SymphonyElixir.Infrastructure.{HostVm, MacosVms, VmSession}
  alias SymphonyElixir.{PathUnlock, Questions, RunKind, RunStore, TicketEvents}
  alias SymphonyElixir.RemoteRuns.{RunnerLoss, RunQuestions, SetupSteps}

  @typedoc """
  An answer as a run receives it: the person's words, the option they picked, the question it
  answers (its text and id), its delivery (`delivery_id/1`) and, for an answer given again after an
  Undo, the one taken back (`was`).
  """
  @type answer :: %{
          text: String.t(),
          option: pos_integer() | nil,
          label: String.t() | nil,
          question: String.t() | nil,
          question_id: String.t(),
          delivery_id: String.t(),
          was: String.t() | nil
        }

  @typedoc """
  The notice that a person took back an answer the run may have gone on from and gave none yet
  (`taken_back_of/1`): the question, the answer taken back (`was`) and `taken_back: true`. Its
  delivery (`back_delivery_id/1`) comes after the taken-back answer's and before the next one's.
  """
  @type taken_back :: %{
          question: String.t() | nil,
          question_id: String.t(),
          delivery_id: String.t(),
          was: String.t() | nil,
          taken_back: true
        }

  @typedoc "Whether a decline may succeed when sent again, once the host has a place, or not until a person acts (and the agent that said so started when)."
  @type permanence :: :transient | :full | {:permanent, agent_started_at :: String.t() | nil}

  @ended "the run ended before its runner took it"

  @doc """
  Sends the answer of run `run_id`'s answered `question` down `host_id`'s command stream
  (`answer_of/1`), named by its delivery (`delivery_id/1`): an answer the Director took back and
  gave again is delivered again. The answer carries the ticket's grants of protected paths as they
  stand now (`path_unlocks`, `SymphonyElixir.PathUnlock.for_run/2`), the pick's own among them.
  """
  @spec send_answer(String.t(), String.t(), map()) :: {:ok, pos_integer()} | {:error, :invalid_command}
  def send_answer(host_id, run_id, %{id: question_id} = question) when is_binary(host_id) and is_binary(question_id) do
    answer = Map.put(answer_of(question), :path_unlocks, path_unlocks(run_id))
    CommandStream.send(host_id, %{type: "answer", run_id: run_id, question_id: question_id, delivery_id: delivery_id(question), answer: answer})
  end

  # The ticket's grants as they stand once the answer is given, which the pick may have added to:
  # the runner's next turns may edit those paths.
  defp path_unlocks(run_id) do
    case RunStore.get_run_spec(run_id) do
      %{ticket: ticket} -> PathUnlock.for_run(ticket, run_id)
      _none -> []
    end
  end

  @doc """
  Sends run `run_id`'s runner on `host_id` the notice that the answer to its reopened `question` was
  taken back (`taken_back_of/1`), as an `answer` named by its delivery (`back_delivery_id/1`), with
  the ticket's grants as they stand now: the one the answer gave is gone until a new answer gives it.
  """
  @spec send_taken_back(String.t(), String.t(), map()) :: {:ok, pos_integer()} | {:error, :invalid_command}
  def send_taken_back(host_id, run_id, %{id: question_id} = question) when is_binary(host_id) and is_binary(question_id) do
    notice = Map.put(taken_back_of(question), :path_unlocks, path_unlocks(run_id))
    CommandStream.send(host_id, %{type: "answer", run_id: run_id, question_id: question_id, delivery_id: back_delivery_id(question), answer: notice})
  end

  @doc "The notice a run gets that the answer to `question`, reopened (Undo), was taken back."
  @spec taken_back_of(map()) :: taken_back()
  def taken_back_of(question) do
    %{
      question: Map.get(question, :question),
      question_id: question.id,
      delivery_id: back_delivery_id(question),
      was: question |> Map.get(:taken_back) |> List.wrap() |> List.last(),
      taken_back: true
    }
  end

  @doc """
  The delivery of the notice that `question`'s answer was taken back: `<id>:<N>:back`, N the answers
  taken back so far. It sorts after the answer it takes back (`<id>`, or `<id>:<N-1>`) and before the
  next one (`<id>:<N>`), so a runner that gets them out of order keeps the newest.
  """
  @spec back_delivery_id(map()) :: String.t()
  def back_delivery_id(%{id: id} = question), do: "#{id}:#{length(Map.get(question, :taken_back) || [])}:back"

  @doc """
  The delivery of `question`'s answer: its id for its first answer, and the id with the number of
  answers taken back (Undo) for each answer after, so the host's agent, which takes each delivery
  once, takes the new answer.
  """
  @spec delivery_id(map()) :: String.t()
  def delivery_id(%{id: id} = question) do
    case length(Map.get(question, :taken_back) || []) do
      0 -> id
      taken_back -> "#{id}:#{taken_back}"
    end
  end

  @doc """
  Tells run `run_id`'s runner on `host_id` that its question `question_id` ended for `reason`
  (withdrawn: nobody answers it now), so it stops waiting on it. Like an answer, it is sent again
  from what is stored whenever the host's stream connects (`connect/3`: after Symphony's restart, or
  the host's) until the host's agent acks it.
  """
  @spec send_question_ended(String.t(), String.t(), String.t(), String.t()) ::
          {:ok, pos_integer()} | {:error, :invalid_command}
  def send_question_ended(host_id, run_id, question_id, reason) when is_binary(host_id) and is_binary(question_id) and is_binary(reason) do
    CommandStream.send(host_id, %{type: "question.ended", run_id: run_id, question_id: question_id, reason: reason})
  end

  # How an ended question's delivery is kept among the run's delivered answers, so it goes once.
  defp ended_delivery(question_id), do: "ended:" <> question_id

  @doc """
  Sends the Conductor's `steer` to run `run_id` down its host's command stream, stored as pending
  until the host's agent answers it: `:ok`, or `{:refused, why}` when Symphony keeps no spec of the run
  (it has ended, or was not sent to a host yet) or no host holds it yet.
  """
  @spec send_steer(String.t(), Steer.steer()) :: :ok | {:refused, String.t()}
  def send_steer(run_id, %{text: _text} = steer) when is_binary(run_id) do
    pending = %{steer_id: "steer-" <> Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false), steer: steer}

    with %{host_id: host_id} when is_binary(host_id) <- RunStore.get_run_spec(run_id),
         :ok <- RunStore.put_pending_steer(run_id, pending) do
      send_pending_steer(host_id, run_id, pending)
    else
      %{} -> {:refused, "run #{run_id} is on no host yet"}
      nil -> {:refused, "run #{run_id} is on no host now: it has ended there, or was not sent to one yet"}
      {:error, reason} -> {:refused, "Symphony could not keep it: #{FailureCause.describe(reason)}"}
    end
  end

  # The host gets the steer's id, its text and the failed step it answers, if any: what is recorded
  # of it stays here.
  defp send_pending_steer(host_id, run_id, %{steer_id: steer_id, steer: steer}) do
    {:ok, _id} = CommandStream.send(host_id, Map.merge(%{type: "run.steer", run_id: run_id, steer_id: steer_id, text: steer.text}, Map.take(steer, [:failed_step])))
    :ok
  end

  @doc """
  Once, at startup: each pending steer (`send_steer/2`) goes down its run's host's stream again, as
  the commands Symphony kept in memory are gone; one whose run no host holds any more has ended, and
  is recorded as undelivered.
  """
  @spec resend_pending_steers() :: :ok
  def resend_pending_steers do
    with %{} = pending_by_run <- read("the pending steers", &RunStore.list_pending_steers/0),
         specs when is_list(specs) <- read("the runs on hosts", &RunStore.list_run_specs/0) do
      hosts = for %{run_id: run_id, host_id: host_id} when is_binary(host_id) <- specs, into: %{}, do: {run_id, host_id}

      Enum.each(pending_by_run, fn {run_id, pending} -> resend_pending_steers(Map.get(hosts, run_id), run_id, pending) end)
    end

    :ok
  end

  defp resend_pending_steers(nil, run_id, _pending), do: drop_pending_steers(run_id)
  defp resend_pending_steers(host_id, run_id, pending), do: Enum.each(pending, &send_pending_steer(host_id, run_id, &1))

  @doc "Records each steer still pending for run `run_id` (`send_steer/2`) as undelivered, saying `why`: the run ended."
  @spec drop_pending_steers(String.t(), String.t()) :: :ok
  def drop_pending_steers(run_id, why \\ @ended) when is_binary(run_id) and is_binary(why) do
    pending = read("the pending steers of run #{run_id}", fn -> RunStore.take_pending_steers(run_id) end) || []
    Enum.each(pending, &Steer.record_undelivered(&1.steer, run_id, why))
  end

  # What the store answers, or nil, said in the log, when it cannot be read.
  defp read(what, read) do
    case read.() do
      {:error, reason} ->
        Logger.warning("Symphony could not read #{what} reason=#{inspect(reason)}")
        nil

      value ->
        value
    end
  end

  @doc "The answer to `question` as a run receives it."
  @spec answer_of(map()) :: answer()
  def answer_of(%{answer: answer} = question) do
    %{
      text: answer.text,
      option: Map.get(answer, :option),
      label: Questions.option_label(question),
      question: Map.get(question, :question),
      question_id: question.id,
      delivery_id: delivery_id(question),
      was: question |> Map.get(:taken_back) |> List.wrap() |> List.last()
    }
  end

  @doc """
  The changed answers `ticket` (a run spec's ticket) owes a run of `kind` (a run kind's name): each
  question a run asked at a step whose earlier answer a run of the same kind's family took
  (`question.answer_delivered`: its walk went on from it; the coding kinds,
  `SymphonyElixir.RunKind.coding_kinds/0`, are one family, so a coding question's correction never
  goes to a Code Review, QA or landing run), taken back and given again since (`delivery_id/1`), that
  no run took as it stands now, as a correction (`question.answer_corrected`) or as its answer. A
  run's agent opens its next turn with them (`SymphonyElixir.PhaseSteps.owed_corrections/1` on this
  Mac, the run spec's `corrections` on a host) and redoes what depended on the earlier answers.
  """
  @spec corrections(map(), String.t() | nil) :: [answer()]
  def corrections(%{repo_key: repo_key, issue_id: issue_id}, kind) when is_binary(repo_key) and is_binary(issue_id) do
    events = with {:error, _reason} <- TicketEvents.query(issue_id, types: ["question.answer_delivered", "question.answer_corrected"], limit: :all), do: []
    corrected = for %{type: "question.answer_corrected", payload: %{delivery_id: id}} <- events, do: id
    taken = for %{type: "question.answer_delivered", payload: payload} <- events, do: {payload.question_id, Map.get(payload, :delivery_id) || payload.question_id, Map.get(payload, :kind)}

    ticket = {:ticket, repo_key, issue_id}

    # An answer taken back and given again is owed as it stands; one taken back with none given yet,
    # as the notice that it was (`taken_back_of/1`).
    owed = Enum.map(Questions.answered(ticket), &{&1, delivery_id(&1)}) ++ Enum.map(Questions.open(ticket), &{&1, back_delivery_id(&1)})

    for {%{step: step, asked_by: %{run_id: run_id}, taken_back: [_ | _]} = question, current} <- owed,
        is_binary(step) and is_binary(run_id),
        current not in corrected,
        not Enum.any?(taken, &match?({_question_id, ^current, _kind}, &1)),
        Enum.any?(taken, fn {question_id, delivery, taker} -> question_id == question.id and delivery != current and family(taker) == family(kind) end),
        do: owed_of(question)
  end

  def corrections(_ticket, _kind), do: []

  defp owed_of(%{state: :open} = question), do: taken_back_of(question)
  defp owed_of(question), do: answer_of(question)

  # The coding kinds are one family; a taker no kind was recorded for is a run on a host, a coding run.
  @coding_kinds Enum.map(RunKind.coding_kinds(), &Atom.to_string/1)
  defp family(kind) when kind in [nil | @coding_kinds], do: :coding
  defp family(kind), do: kind

  @doc """
  Connects the calling process as `host_id`'s stream (`CommandStream.connect/3`): the commands not
  yet acked after `last_event_id`. The answers its runs' questions got that its agent never acked,
  and its runs' pending steers, are then sent down it, and what a machine was sent for its VMs and has not
  settled (`HostVm.resend_unsettled/1`), the deletes of a Mac's job VMs too (`MacosVms.resend_deletes/1`). A store that cannot be read sends none of them and is logged:
  the stream connects all the same. `opts[:run_store]` overrides the store the runs and the answers
  their agents acked are read from.
  """
  @spec connect(String.t(), integer() | nil, keyword()) :: {:ok, [CommandStream.command()]}
  def connect(host_id, last_event_id, opts \\ []) when is_binary(host_id) do
    {:ok, commands} = CommandStream.connect(host_id, last_event_id)
    send_undelivered_answers(host_id, Keyword.get(opts, :run_store, RunStore))
    HostVm.resend_unsettled(host_id)
    MacosVms.resend_deletes(host_id)
    {:ok, commands}
  end

  @doc """
  Sends run `run_id` (a run on a host Symphony keeps the spec of) what it is owed and its host's
  agent has not acked, as a connect does: the answers to its questions and to the ones it goes on
  from, and the ends of those withdrawn. Called once its spec is kept, so an answer given while it
  was built reaches it. Always `:ok`.
  """
  @spec send_owed(String.t()) :: :ok
  def send_owed(run_id) when is_binary(run_id) do
    case RunStore.get_run_spec(run_id) do
      %{host_id: host_id} = spec when is_binary(host_id) -> send_to_runs(host_id, [spec], RunStore)
      _none -> :ok
    end
  end

  @doc "Takes `host_id`'s agent's ack of command `command_id`; an acked answer or steer is recorded as delivered."
  @spec acknowledge(String.t(), integer()) :: {:ok, CommandStream.command()} | {:error, :not_found}
  def acknowledge(host_id, command_id) when is_binary(host_id) and is_integer(command_id) do
    with {:ok, command} <- CommandStream.ack(host_id, command_id) do
      :ok = record_delivered(command)
      {:ok, command}
    end
  end

  @doc """
  Takes `host_id`'s agent's decline of command `command_id`, saying `why` no runner on the host will
  take it: the command is not sent again, a declined steer is recorded as undelivered with `why`, a
  declined `run.start` ends its run lost with it (`RunnerLoss.start_declined/4`), and a declined
  command for a host VM records what it was for failed with it (`HostVm.command_declined/2`), and a declined
  `agent.update` records the update refused (`AgentUpdate.declined/3`), and a declined `agent.address`
  names the host on Symphony's address (`Address.host_declined/3`). A `run.start` declined
  permanently (`{:permanent, agent_started_at}`: no start can succeed on the host until a person
  acts, said by the agent started then) first records that the host refuses runs
  (`Infrastructure.refuse_run_starts/4`), so placement holds the runs it would take rather than
  send them again, and the run's ticket is held, not retried (`HostRun`). One declined because the host is
  `:full` waits for a place: on any host when that one holds no sandbox of the ticket, on that one (or elsewhere from
  its saved work) when it does (`RunnerLoss.start_declined/4`). A `:transient` one may
  succeed when the run is sent again.
  """
  @spec decline(String.t(), integer(), String.t(), permanence(), String.t() | nil) ::
          {:ok, CommandStream.command()} | {:error, :not_found}
  def decline(host_id, command_id, why, permanence \\ :transient, step \\ nil)
      when is_binary(host_id) and is_integer(command_id) and is_binary(why) do
    with {:ok, command} <- CommandStream.ack(host_id, command_id) do
      :ok = refuse_run_starts(host_id, command, why, permanence)
      :ok = record_failed_step(host_id, command, step, why)
      :ok = record_declined(host_id, command, failed_in(step, why), permanence)
      {:ok, command}
    end
  end

  # A run.start declined in one of its setup steps: the step failed, and the run's end names it.
  defp record_failed_step(host_id, %{type: "run.start", run_id: run_id}, step, why), do: SetupSteps.declined(host_id, run_id, step, why)
  defp record_failed_step(_host_id, _command, _step, _why), do: :ok

  defp failed_in(step, why) when is_binary(step) and step != "", do: "#{step} failed: #{why}"
  defp failed_in(_step, why), do: why

  defp refuse_run_starts(host_id, %{type: "run.start", run_id: run_id}, why, {:permanent, agent_started_at}),
    do: Infrastructure.refuse_run_starts(host_id, run_id, agent_started_at, why)

  defp refuse_run_starts(_host_id, _command, _why, _permanence), do: :ok

  # An answer the host's agent acked reached the run's runner, which keeps it: the run's store says
  # so, and it is not sent again. The ticket's history says the run took it once its walk did
  # (`question.answer_delivered`, reported by the runner).
  defp record_delivered(%{type: "answer", run_id: run_id, question_id: question_id} = command) do
    :ok = RunStore.put_answer_delivered(run_id, Map.get(command, :delivery_id) || question_id)
  end

  defp record_delivered(%{type: "question.ended", run_id: run_id, question_id: question_id}),
    do: RunStore.put_answer_delivered(run_id, ended_delivery(question_id))

  defp record_delivered(%{type: "run.steer", run_id: run_id, steer_id: steer_id}) do
    case take_pending_steer(run_id, steer_id) do
      %{steer: steer} -> Steer.record(steer, run_id, %{how: "next_turn", at: DateTime.to_iso8601(DateTime.utc_now())})
      nil -> :ok
    end
  end

  defp record_delivered(_command), do: :ok

  defp record_declined(_machine_id, %{type: "vm." <> _step} = command, why, _permanence), do: HostVm.command_declined(command, why)
  defp record_declined(_machine_id, %{type: "named_vm." <> _step} = command, why, _permanence), do: HostVm.command_declined(command, why)
  defp record_declined(machine_id, %{type: "job_vm.delete", name: name}, why, _permanence), do: MacosVms.delete_declined(machine_id, name, why, DateTime.utc_now())
  defp record_declined(host_id, %{type: "agent.update"}, why, _permanence), do: AgentUpdate.declined(host_id, why)
  defp record_declined(host_id, %{type: "agent.address"}, why, _permanence), do: Address.host_declined(host_id, why)

  defp record_declined(host_id, %{type: "host.command", session_id: session_id}, why, _permanence), do: HostCommand.declined(session_id, host_id, why)
  defp record_declined(host_id, %{type: "session.open", session_id: session_id}, why, _permanence), do: VmSession.end_with_decline(session_id, host_id, why)

  defp record_declined(host_id, %{type: "data.copy", copy_id: copy_id}, why, _permanence), do: DataCopy.declined(copy_id, host_id, why)

  defp record_declined(_host_id, %{type: "github_runner.start", runner_id: runner_id}, why, _permanence), do: Runners.declined(runner_id, why, DateTime.utc_now())

  defp record_declined(_host_id, %{type: "run.steer", run_id: run_id, steer_id: steer_id}, why, _permanence) do
    case take_pending_steer(run_id, steer_id) do
      %{steer: steer} -> Steer.record_undelivered(steer, run_id, why)
      nil -> :ok
    end
  end

  defp record_declined(host_id, %{type: "run.start", run_id: run_id}, why, permanence),
    do: RunnerLoss.start_declined(host_id, run_id, why, permanence)

  defp record_declined(_host_id, command, why, _permanence) do
    Logger.warning("The host declined command #{command.id} (#{command.type}): #{why}")
  end

  # A steer answered twice (sent again after a restart, or never stored) is recorded once, or not at all.
  defp take_pending_steer(run_id, steer_id), do: read("steer #{steer_id} of run #{run_id}", fn -> RunStore.take_pending_steer(run_id, steer_id) end)

  defp send_undelivered_answers(host_id, run_store) do
    case run_store.list_run_specs() do
      {:error, reason} ->
        Logger.warning("Answers to the runs on host #{host_id} were not sent on its connect: the runs on hosts could not be read reason=#{inspect(reason)}")

      specs ->
        send_to_runs(host_id, specs, run_store)
    end

    :ok
  end

  defp send_to_runs(host_id, specs, run_store) do
    send_pending_steers(host_id, specs)

    # An answer the ticket's Conductor still reads goes once that turn ended (`RunQuestions.release/1`).
    for %{host_id: ^host_id, run_id: run_id, ticket: ticket} = spec <- specs,
        not RunQuestions.held?(ticket),
        delivered = answers_delivered(run_store, run_id),
        question <- answered(spec),
        delivery_id(question) not in delivered,
        not resumed_with?(spec, question) do
      {:ok, _id} = send_answer(host_id, run_id, question)
    end

    for %{host_id: ^host_id, run_id: run_id, ticket: ticket} = spec <- specs,
        not RunQuestions.held?(ticket),
        delivered = answers_delivered(run_store, run_id),
        question <- ticket |> ticket_of() |> Questions.open() |> Enum.filter(&(taken_back?(&1) and waits_on?(spec, &1))),
        back_delivery_id(question) not in delivered do
      {:ok, _id} = send_taken_back(host_id, run_id, question)
    end

    for %{host_id: ^host_id, run_id: run_id, ticket: ticket} = spec <- specs,
        delivered = answers_delivered(run_store, run_id),
        question <- ticket |> ticket_of() |> Questions.withdrawn() |> Enum.filter(&waits_on?(spec, &1)),
        Questions.ends_run?(question),
        ended_delivery(question.id) not in delivered do
      {:ok, _id} = send_question_ended(host_id, run_id, question.id, question.withdrawn.reason)
    end

    :ok
  end

  # The answers of run `run_id` its host's agent acked; none when the store cannot be read, so the
  # stream still connects and the answers go again (the runner takes each once).
  defp answers_delivered(run_store, run_id), do: read("the answers delivered to run #{run_id}", fn -> run_store.get_answers_delivered(run_id) end) || []

  defp send_pending_steers(host_id, specs) do
    pending_by_run = read("the pending steers of the runs on host #{host_id}", &RunStore.list_pending_steers/0) || %{}
    for %{host_id: ^host_id, run_id: run_id} <- specs, pending <- Map.get(pending_by_run, run_id, []), do: send_pending_steer(host_id, run_id, pending)
    :ok
  end

  # The questions run `run_id` asked at a step that the Director answered, and the ones a run gone
  # before it asked that it went on from (`RunQuestions.goes_on_from?/2`).
  defp answered(%{ticket: ticket} = spec),
    do: ticket |> ticket_of() |> Questions.answered() |> Enum.filter(&waits_on?(spec, &1))

  # A question the run of `spec` waits on: one it asked at a step, or one a run gone before it asked
  # that it goes on from.
  defp waits_on?(%{run_id: run_id} = spec, question), do: asked_at_step?(question, run_id) or RunQuestions.goes_on_from?(spec, question.id)

  # An answer the spec already gives the run as it stands (its resume): nothing to send.
  defp resumed_with?(%{resume: %{answers: [_ | _] = answers}}, question),
    do: Enum.any?(answers, &(Map.get(&1, :question_id) == question.id and Map.get(&1, :delivery_id) == delivery_id(question)))

  defp resumed_with?(_spec, _question), do: false

  # An open question whose answer a person took back (Undo) and gave none yet.
  defp taken_back?(question), do: match?([_ | _], Map.get(question, :taken_back))

  defp asked_at_step?(question, run_id), do: is_binary(question.step) and match?(%{run_id: ^run_id}, question.asked_by)

  defp ticket_of(%{repo_key: repo_key, issue_id: issue_id}), do: {:ticket, repo_key, issue_id}
end
