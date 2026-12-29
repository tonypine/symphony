defmodule SymphonyElixir.RemoteRuns.RunQuestions do
  @moduledoc """
  A remote run's questions to the Director (`POST /run-api/:run_id/questions`,
  `SymphonyElixirWeb.RunApiController`), and the way their answers go back to it.

  A run keeps its session open while it waits: the runner posts the question and blocks on the
  answer. The question goes through the one decision path, `SymphonyElixir.Questions.ask/3`, which
  checks it against the writing standard, puts it on the ticket's record, pauses the ticket on it
  and shows it in the Inbox; the Director answers it there with Decide, like any other. It is asked
  on the run's ticket as Symphony keeps it in the run's spec (`SymphonyElixir.RunStore.get_run_spec/1`),
  never one the request names, by the run (`asked_by` names the run's id) at the step it names
  (`step`). A runner that posts the same question again, as it does when it did not hear back, gets
  the open one, or the answer once the Director gave it: never a second Inbox row. Only a machine
  step's own question is new again once the run went on from its answer
  (`question.answer_delivered`): the step, run again, stopped the same way.

  The body is the decision request (`SymphonyElixir.DecisionRequest.check/1`) with the step it is
  asked at: `step_id`, `title`, `question`, `why`, `if_unanswered`, `recommendation_reason` and
  `options` (2 or more, each with a `label`, an `effect`, `recommended` on exactly one, and at most
  three `tradeoffs` of a `kind` and a `text`, and the agent-protected paths it `unlocks`). The
  sandbox runs untrusted code, so the shape is checked before anything reads it, and only these
  fields are read. An option's `unlocks` is what it is on the Mac (`SymphonyElixir.PathUnlock`): it
  may name only protected paths, the Why names what each such option lets the ticket change in plain
  words (`SymphonyElixir.PathUnlock.describe_unlocks/1`), and the Director's pick grants them to the
  ticket, so the run's next push of them (`SymphonyElixir.RemoteRuns.GitEndpoint`) is accepted. An
  option marked `pause`, or `back_to_review` (only on a ticket in Rework,
  `SymphonyElixir.DecisionMove.with_back_to_review/3`), is carried out by Symphony, which stops the run:
  its pick is not sent to it.

  Once the Director answers a question a remote run asked at a step, `send_answer/1` (called by
  `SymphonyElixir.Questions.answer/4`) sends the answer down the command stream of the run's host
  (`SymphonyElixir.RemoteRuns.Control`). Any other question's answer sends nothing: the questions of
  a run on this Mac are answered as they always were.
  """

  require Logger

  alias SymphonyElixir.{AgentSandboxConfig, Config, DecisionMove, PathUnlock}
  alias SymphonyElixir.Conductor.Message
  alias SymphonyElixir.{Questions, RunStore, TicketEvents, TicketState}
  alias SymphonyElixir.RemoteRuns.{Control, RunSpec}

  @step_id_max 200
  # The fields read of the request, as the atoms they become: each is looked up by its own name, so
  # no text of the request is ever turned into an atom.
  @request_fields ~w(title question why if_unanswered recommendation_reason)a
  @option_fields ~w(label effect recommended tradeoffs unlocks waives back_to_review pause)a
  @tradeoff_fields ~w(kind text)a
  @asker_name "The run"

  @typedoc "A question as `ask/2` returns it: its id, and the Director's answer once given."
  @type asked :: %{id: String.t(), answer: Control.answer() | nil}

  @doc """
  Asks `body` (see the moduledoc) on run `run_id`'s ticket: the question's id with its answer, nil
  while it is open. A question this run already asked at this step and the Director answered is not
  asked again: its answer comes back, so a runner that missed it on its command stream gets it by
  asking again; a machine step's is asked again once the run went on from that answer. `:unknown_run` for a run with no spec, `{:invalid, message}` for a body of the wrong
  shape or one the writing standard refuses, or the store's error.
  """
  @spec ask(String.t(), map()) :: {:ok, asked()} | {:error, :unknown_run | {:invalid, String.t()} | term()}
  def ask(run_id, body) when is_binary(run_id) and is_map(body) do
    with {:ok, step_id, request} <- request(body),
         {:ok, %{ticket: ticket} = spec} <- RunSpec.stored(run_id),
         {:ok, request} <- with_back_to_review(request, ticket) do
      answered_or_asked(ticket, run_id, step_id, request, machine_step?(spec, step_id))
    end
  end

  @doc """
  Sends the answer of `question` down the command stream of the host of the remote run that asked
  it at a step, which keeps it until the host's agent acks it. A question no remote run asked sends
  nothing (`:not_remote`). An answer that cannot be sent (the run's spec names no host) is logged;
  it goes down the stream of the run's host when that stream connects
  (`SymphonyElixir.RemoteRuns.Control.connect/2`), and the runner gets it when it asks the question
  again (`ask/2`). An answer the ticket's Conductor is reading is not sent yet (`:held`, `held?/1`):
  it goes once that turn ended (`release/1`), so the run goes on with what the answer promised
  already carried out.
  """
  @spec send_answer(map()) :: :ok | :not_remote | :held | {:error, :no_host}
  def send_answer(%{id: id, step: step, asked_by: %{run_id: run_id}, answer: %{text: _text}} = question)
      when is_binary(step) and is_binary(run_id) do
    case answering_run(question) do
      {run_id, %{ticket: ticket} = spec} ->
        if held?(ticket), do: :held, else: send_to_host(spec, ticket, run_id, id, question)

      nil ->
        :not_remote
    end
  end

  def send_answer(_question), do: :not_remote

  @doc """
  Tells the runner of the remote run that takes the answers to `question`, reopened (the Director's
  Undo), that its answer was taken back (`SymphonyElixir.RemoteRuns.Control.send_taken_back/3`): its
  next turn is told to stop work depending on it, and its step waits for the new answer. Sends nothing
  for a question no remote run waits on (`:not_remote`), while the ticket's Conductor holds its
  answers (`:held`, `release/1` sends it), or to a run whose spec names no host (`{:error, :no_host}`).
  """
  @spec send_taken_back(map()) :: :ok | :held | :not_remote | {:error, :no_host}
  def send_taken_back(%{id: id, step: step, asked_by: %{run_id: asker}, taken_back: [_ | _]} = question) when is_binary(step) and is_binary(asker) do
    case answering_run(question) do
      {run_id, %{host_id: host_id, ticket: ticket}} when is_binary(host_id) ->
        if held?(ticket), do: :held, else: send_back(host_id, run_id, question)

      {run_id, %{ticket: ticket}} ->
        Logger.warning("remote_runs.taken_back_unsent issue_id=#{Map.get(ticket, :issue_id)} run_id=#{run_id} question_id=#{id} reason=:no_host")
        {:error, :no_host}

      nil ->
        :not_remote
    end
  end

  def send_taken_back(_question), do: :not_remote

  defp send_back(host_id, run_id, question) do
    {:ok, _command_id} = Control.send_taken_back(host_id, run_id, question)
    :ok
  end

  @doc """
  Tells the runner of the remote run that takes the answers to `question` (`answering_run/1`: the run
  that asked it at a step, else the one that went on from that step), now withdrawn, that it ended,
  down its host's command stream (`SymphonyElixir.RemoteRuns.Control.send_question_ended/4`): the
  runner stops waiting on it and its step fails with the reason. Any other question sends nothing
  (`:not_remote`), as does a run whose spec names no host (`{:error, :no_host}`, logged): its
  runner is gone with its spec.
  """
  @spec send_ended(map()) :: :ok | :not_remote | {:error, :no_host}
  def send_ended(%{id: id, step: step, asked_by: %{run_id: asker}, withdrawn: %{reason: reason}} = question) when is_binary(step) and is_binary(asker) do
    # The run answers go to: the one that asked, else the one that went on from its step.
    case answering_run(question) do
      {run_id, %{host_id: host_id}} when is_binary(host_id) ->
        {:ok, _command_id} = Control.send_question_ended(host_id, run_id, id, reason)
        :ok

      {run_id, %{ticket: ticket}} ->
        Logger.warning("remote_runs.question_ended_unsent issue_id=#{Map.get(ticket, :issue_id)} run_id=#{run_id} question_id=#{id} reason=:no_host")
        {:error, :no_host}

      nil ->
        :not_remote
    end
  end

  def send_ended(_question), do: :not_remote

  @doc """
  Whether the answers to the questions of the runs on `ticket` (a run spec's ticket) are held back:
  the ticket's Conductor is reading one (`SymphonyElixir.Conductor.Message.reading?/1`), and the run
  goes on only once that turn carried out what the answer promises.
  """
  @spec held?(map()) :: boolean()
  def held?(%{repo_key: repo_key, issue_id: issue_id}) when is_binary(repo_key) and is_binary(issue_id), do: Message.reading?({:ticket, repo_key, issue_id})
  def held?(_ticket), do: false

  @doc """
  Sends the answers `ticket`'s runs on hosts still wait for, once the Conductor no longer reads
  them (`send_answer/1`): each answered question a run asked at a step whose host's agent has not
  acked it, and each answer taken back since (`send_taken_back/1`). Always `:ok`.
  """
  @spec release(Questions.ticket()) :: :ok
  def release({:ticket, _repo_key, _issue_id} = ticket) do
    for %{step: step, asked_by: %{run_id: asked_by}} = question <- Questions.answered(ticket),
        is_binary(step) and is_binary(asked_by),
        {run_id, _spec} <- List.wrap(answering_run(question)),
        Control.delivery_id(question) not in List.wrap(delivered(run_id)),
        do: send_answer(question)

    for %{step: step, asked_by: %{run_id: asked_by}, taken_back: [_ | _]} = question <- Questions.open(ticket),
        is_binary(step) and is_binary(asked_by),
        {run_id, _spec} <- List.wrap(answering_run(question)),
        Control.back_delivery_id(question) not in List.wrap(delivered(run_id)),
        do: send_taken_back(question)

    :ok
  end

  @doc """
  The run that takes the answer to `question` (asked by a run at a step), with its spec: the run
  that asked it while Symphony keeps its spec, else the ticket's run that went on from that run's
  step with it (`goes_on_from?/2`); nil when no run on a host takes it.
  """
  @spec answering_run(map()) :: {String.t(), map()} | nil
  def answering_run(%{id: id, asked_by: %{run_id: run_id}}) when is_binary(run_id) do
    case RunStore.get_run_spec(run_id) do
      %{ticket: _ticket} = spec ->
        {run_id, spec}

      _gone ->
        specs = with {:error, _reason} <- RunStore.list_run_specs(), do: []
        Enum.find_value(specs, &if(goes_on_from?(&1, id), do: {&1.run_id, &1}))
    end
  end

  def answering_run(_question), do: nil

  @doc """
  Whether the run of `spec` went on from question `question_id`, which a run gone before it asked
  (`SymphonyElixir.RemoteRuns.RunSpec.resume/3`): it waits for its answer, or resumed on it, and
  takes a changed answer to it.
  """
  @spec goes_on_from?(map(), String.t()) :: boolean()
  def goes_on_from?(%{resume: %{} = resume}, question_id) do
    question_id in List.wrap(Map.get(resume, :awaiting)) or Enum.any?(List.wrap(Map.get(resume, :answers)), &(Map.get(&1, :question_id) == question_id))
  end

  def goes_on_from?(_spec, _question_id), do: false

  defp delivered(run_id), do: with({:error, _reason} <- RunStore.get_answers_delivered(run_id), do: [])

  defp send_to_host(spec, ticket, run_id, id, question) do
    case Map.get(spec, :host_id) do
      host_id when is_binary(host_id) ->
        {:ok, _command_id} = Control.send_answer(host_id, run_id, question)
        :ok

      _none ->
        Logger.warning(
          "remote_runs.answer_unsent issue_id=#{Map.get(ticket, :issue_id)} issue_identifier=#{Map.get(ticket, :identifier)} " <>
            "run_id=#{run_id} question_id=#{id} reason=:no_host"
        )

        {:error, :no_host}
    end
  end

  defp with_back_to_review(%{options: options} = request, ticket) do
    if Enum.any?(options, &(Map.get(&1, :back_to_review) == true)),
      do: with_review_move(request, ticket),
      else: {:ok, request}
  end

  defp with_review_move(%{options: options} = request, %{repo_key: repo_key, issue_id: issue_id}) do
    phase = with %{} = record <- RunStore.get_ticket_state(issue_id), do: TicketState.normalize(record).phase
    review_state = Config.settings_for_repo!(repo_key).tracker.code_review_state

    case DecisionMove.with_back_to_review(options, phase, review_state) do
      {:ok, options} -> {:ok, %{request | options: options}}
      {:error, message} -> invalid(message)
    end
  end

  # Only the step runner asks at a machine step; an agent asks at its own.
  defp machine_step?(spec, step_id), do: Enum.any?(Map.get(spec, :steps, []), &(Map.get(&1, :id) == step_id and Map.get(&1, :mode) == "machine"))

  defp answered_or_asked(ticket, run_id, step_id, request, machine_step?) do
    case answered(ticket, run_id, step_id, request, machine_step?) do
      nil -> with {:ok, %{id: id}} <- ask_on(ticket, run_id, step_id, request), do: {:ok, %{id: id, answer: nil}}
      # An answer the Conductor still reads is not the run's yet: the question reads as open.
      question -> {:ok, %{id: question.id, answer: if(held?(ticket), do: nil, else: Control.answer_of(question))}}
    end
  end

  # The last answer the Director gave to the question this run asked at this step. The answer to a
  # machine step's question the run went on from says nothing of a later stop.
  defp answered(%{repo_key: repo_key, issue_id: issue_id}, run_id, step_id, request, machine_step?) do
    {:ticket, repo_key, issue_id}
    |> Questions.answered_asking(request)
    |> Enum.filter(&(&1.step == step_id and Map.get(&1.asked_by, :run_id) == run_id))
    |> List.last()
    |> then(&if(&1 && not (machine_step? and taken?(&1, issue_id)), do: &1))
  end

  defp taken?(%{id: id} = question, issue_id) do
    events = with {:error, _reason} <- TicketEvents.query(issue_id, types: ["question.answer_delivered"], limit: :all), do: []
    delivery_id = Control.delivery_id(question)
    Enum.any?(events, &(&1.payload.question_id == id and (Map.get(&1.payload, :delivery_id) || id) == delivery_id))
  end

  defp ask_on(%{repo_key: repo_key, issue_id: issue_id}, run_id, step_id, request) do
    case Questions.ask({:ticket, repo_key, issue_id}, request, asked_by: %{kind: :run, name: @asker_name, run_id: run_id}, step: step_id) do
      {:error, {:invalid_question, message}} -> {:error, {:invalid, message}}
      result -> result
    end
  end

  defp request(%{"step_id" => step_id, "options" => options} = body) when is_binary(step_id) and is_list(options) do
    cond do
      String.trim(step_id) == "" or String.length(step_id) > @step_id_max -> invalid("`step_id` must name the step the question is asked at.")
      not Enum.all?(@request_fields, &text_or_absent?(Map.get(body, Atom.to_string(&1)))) -> invalid("`#{Enum.join(@request_fields, "`, `")}` must be text.")
      not Enum.all?(options, &option?/1) -> invalid("Each of `options` must be an object with a text `label` and `effect`.")
      unprotected_unlocks(options) != [] -> invalid(unprotected_message(unprotected_unlocks(options)))
      true -> {:ok, String.trim(step_id), body |> take(@request_fields) |> Map.put(:options, Enum.map(options, &option/1)) |> describe_unlocks()}
    end
  end

  defp request(_body), do: invalid("A question needs a `step_id` and a list of `options`.")

  defp invalid(message), do: {:error, {:invalid, message}}

  defp option?(%{"label" => label, "effect" => effect} = option) when is_binary(label) and is_binary(effect) do
    recommended = Map.get(option, "recommended")
    tradeoffs = Map.get(option, "tradeoffs")

    Enum.all?([recommended, option["back_to_review"], option["pause"]], &(is_nil(&1) or is_boolean(&1))) and (is_nil(tradeoffs) or (is_list(tradeoffs) and Enum.all?(tradeoffs, &tradeoff?/1))) and
      texts_or_absent?(Map.get(option, "unlocks")) and texts_or_absent?(Map.get(option, "waives"))
  end

  defp option?(_option), do: false

  defp texts_or_absent?(value), do: is_nil(value) or (is_list(value) and Enum.all?(value, &is_binary/1))

  defp tradeoff?(%{"kind" => kind, "text" => text}), do: is_binary(kind) and is_binary(text)
  defp tradeoff?(_tradeoff), do: false

  defp option(option) do
    option
    |> take(@option_fields)
    |> Map.update(:tradeoffs, nil, &Enum.map(&1, fn tradeoff -> take(tradeoff, @tradeoff_fields) end))
    |> Map.reject(fn {_field, value} -> is_nil(value) end)
    |> Map.update(:unlocks, [], &PathUnlock.protected/1)
  end

  defp unprotected_unlocks(options), do: options |> Enum.flat_map(&List.wrap(&1["unlocks"])) |> PathUnlock.unprotected() |> Enum.uniq()

  defp unprotected_message(paths) do
    "`unlocks` names paths that are not protected: #{Enum.join(paths, ", ")}. It may only name the protected paths: " <>
      "#{Enum.join(AgentSandboxConfig.workspace_protected_paths(), ", ")}, or one path inside #{Enum.join(AgentSandboxConfig.file_grant_folders(), ", ")}."
  end

  # A request with no why is refused by the writing standard: the unlocks' sentences must not fill it.
  defp describe_unlocks(%{why: why} = request) when is_binary(why), do: PathUnlock.describe_unlocks(request)
  defp describe_unlocks(request), do: request

  defp text_or_absent?(value), do: is_nil(value) or is_binary(value)

  # The `fields` of `map`, which its string keys name, that hold a value.
  defp take(map, fields), do: for(field <- fields, value = map[Atom.to_string(field)], not is_nil(value), into: %{}, do: {field, value})
end
