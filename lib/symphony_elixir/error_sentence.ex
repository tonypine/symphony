defmodule SymphonyElixir.ErrorSentence do
  @moduledoc """
  An error Symphony stores or shows, in one plain sentence a person reads: why a run ended (the run
  record's `error` and the `failed (…)` of its `run.ended` exit), why a retry waits, why a check or
  a read failed (`SymphonyElixir.Orchestrator` and the pollers that store an error).

  The sentence names the reason and nothing else: no ticket or run ids, no Elixir terms, no JSON,
  and never more than `max_length/0` characters. Each error shape the code gives has its sentence;
  a tagged error whose tag has none reads as the error it wraps, and one with no known error inside
  reads as `unknown_reason_sentence/0`. The raw error stays in the log line its caller writes, and a
  host run's full error stays on its `run.finished` event.

  A run on a host reads where it ran from `context`: `host_name`, the host's name as a person reads
  it, and `run_finished`, the payload of the run's `run.finished` event, whose `ended_because` and
  `runner_status` say why Symphony ended the run and how its runner ended
  (`SymphonyElixir.RemoteRuns.Report.ended/4`). A run its own runner failed also says why: the
  last line of the error the runner gave, which is words already (`SymphonyElixir.FailureCause`) and,
  after a command's output, says how the command ended.
  """

  require Logger

  alias SymphonyElixir.AgentRunner.RunFailedError
  alias SymphonyElixir.Dispatch.HostHold
  alias SymphonyElixir.Runner.MemoryKills
  alias SymphonyElixir.{TokenBudget, UsageLimit}

  @max_length 140
  @unknown_reason_sentence "Symphony hit an error it has no words for yet; its log has the details."

  # The errors a run's end names by their tag alone: an atom, or a tuple's first element.
  @sentences %{
    turn_timeout: "The agent's turn took longer than its time limit.",
    response_timeout: "The agent stopped answering.",
    turn_failed: "The agent's turn failed.",
    answer_cut: "The agent's answer ran past the model's length limit.",
    turn_cancelled: "The agent's turn was cancelled.",
    turn_input_required: "The agent asked for input that no one can give during a run.",
    agent_command_not_found: "The agent's command is not installed where the run ran.",
    agent_command_start_failed: "The agent's command did not start.",
    timeout: "It took longer than its time limit.",
    killed: "Its process was killed.",
    workspace_hook_timeout: "A workspace hook took longer than its time limit.",
    workspace_hook_failed: "A workspace hook failed.",
    workspace_sync_failed: "Symphony could not bring the run's workspace up to date.",
    workspace_prepare_failed: "Symphony could not prepare the run's workspace.",
    workspace_outside_root: "The run's workspace is outside the workspace root, so Symphony refused it.",
    dependency_audit_failed: "The dependency audit before the run failed.",
    linear_rate_limited: "Linear's rate limit was reached, so Symphony waits for it.",
    linear_graphql_errors: "Linear refused the request.",
    linear_unknown_payload: "Linear answered with something Symphony could not read.",
    missing_linear_api_token: "Symphony has no Linear API token.",
    gh_failed: "A GitHub command failed.",
    gh_unavailable: "GitHub could not be reached.",
    invalid_pr_url: "The pull request's address is not one Symphony can read.",
    no_url: "The ticket has no pull request.",
    issue_update_failed: "Linear did not take the ticket's update.",
    comment_create_failed: "Linear did not take the comment.",
    port_pool_exhausted: "Every verification port is in use.",
    eaddrinuse: "The port is already in use.",
    econnrefused: "The connection was refused.",
    enoent: "A file or command Symphony needed is missing.",
    eacces: "The file system denied Symphony access to a file it needed.",
    enospc: "The disk is full.",
    noproc: "A Symphony process it called was not running.",
    closed: "The connection closed before an answer came.",
    forbidden: "Symphony's GitHub token lacks the permission.",
    unauthorized: "Symphony's sign-in was refused.",
    not_found: "What it needed was not found.",
    head_moved: "The branch moved on meanwhile.",
    busy: "Another Symphony task held its lock.",
    conflict: "It conflicts with a change made meanwhile.",
    unavailable: "The Symphony service it called was not running.",
    protected_paths_unread: "Symphony could not read which paths are protected.",
    gh_down: "GitHub could not be reached.",
    git_failed: "A git command failed.",
    disk_full: "The disk is full.",
    mnesia_down: "Symphony's store is not running.",
    raised: "Symphony hit an error in its own code; its log has the details.",
    state_failed: "Linear did not take the move.",
    blank_answer: "The answer is empty.",
    question_not_answered: "The question has no answer to undo.",
    machine_handoff_failed: "Symphony could not move the ticket to its next state.",
    rework_handoff_failed: "Symphony could not move the ticket to its next state.",
    pushed_head_handoff_failed: "Symphony could not move the ticket to Code Review.",
    pushed_pr_head_handoff_failed: "Symphony could not move the ticket to Code Review.",
    green_fix_handoff_failed: "Symphony could not move the ticket back after its CI fix.",
    checks_unproved: "Some of the plan's checks are not proved yet.",
    qa_self_heal_failed: "Symphony could not file the fix ticket.",
    ledger_backfill_pending: "The ticket history has not been carried over yet.",
    no_job: "The check has no job to read.",
    remote_cleanup_failed: "The cleanup on the host failed.",
    cleanup_task_start_failed: "Symphony could not start the cleanup.",
    qa_escalation_failed: "Symphony could not escalate the QA verdict.",
    handoff_signal_missing: "The run did not say it was ready to hand off.",
    ci_only: "The check runs only in CI.",
    linear_unavailable: "Linear could not be reached.",
    rate_limited: "The rate limit was reached, so Symphony waits.",
    branch_checked_out: "The branch is checked out in another workspace."
  }

  # Tags that wrap the error that made them: the wrapped error's sentence says more, when it has one.
  @wrapping_tags ~w(machine_handoff_failed rework_handoff_failed pushed_head_handoff_failed pushed_pr_head_handoff_failed
                    green_fix_handoff_failed qa_self_heal_failed qa_escalation_failed cleanup_task_start_failed)a

  # Why Symphony ended a host run its runner could not end, or why its runner interrupted it
  # (`symphony_unreachable`), as its `run.finished` says.
  @ended_because_values ~w(start_declined host_full runner_unreached runner_ended runner_gone out_of_memory
                          run_missing host_silent reports_refused host_recreated host_restarted
                          symphony_unreachable)

  @typedoc "Where the run ran: the host's name and its `run.finished` payload, each when known."
  @type context :: %{optional(:host_name) => String.t() | nil, optional(:run_finished) => map() | nil}

  @doc "The longest sentence `describe/2` gives, in characters."
  @spec max_length() :: pos_integer()
  def max_length, do: @max_length

  @doc "The sentence for a reason `describe/2` has no words for."
  @spec unknown_reason_sentence() :: String.t()
  def unknown_reason_sentence, do: @unknown_reason_sentence

  @doc "The values a host run's `run.finished` `ended_because` takes."
  @spec ended_because_values() :: [String.t()]
  def ended_because_values, do: @ended_because_values

  @doc """
  Whether `reason` is a host run's end that its runner or Symphony recorded, for which `describe/2`
  reads the run's `run.finished` from `context`.
  """
  @spec host_run_end?(term()) :: boolean()
  def host_run_end?(reason), do: match?({:host_run_ended, _outcome, _error}, unwrap(reason))

  @doc "Why the run ended on `reason`, in one plain sentence of at most `max_length/0` characters (see the moduledoc)."
  @spec describe(term(), context()) :: String.t()
  def describe(reason, context \\ %{}) when is_map(context) do
    reason |> unwrap() |> sentence(context) |> bound()
  end

  @doc """
  What failed, `failure` (a sentence of its own), then why, when `reason` has a sentence: "Symphony
  could not start the run. A GitHub command failed." A reason with none adds that the log has the
  details, and goes to the log raw. At most `max_length/0` characters.
  """
  @spec describe_failure(String.t(), term()) :: String.t()
  def describe_failure(failure, reason) when is_binary(failure) do
    case reason |> unwrap() |> sentence(%{}) do
      @unknown_reason_sentence ->
        Logger.warning("#{failure} reason=#{inspect(reason)}")
        bound(failure <> " Its log has the details.")

      why ->
        bound(failure <> " " <> why)
    end
  end

  @doc """
  What `reason` is called, for one `describe/2` has no sentence for: its tag in words, with the text or
  the numbers beside it ("comment not owned by run", "file upload status 500", "host not allowed:
  example.com"). Never an Elixir term.
  """
  @spec name(term()) :: String.t()
  def name(reason) when is_binary(reason), do: reason |> String.trim_trailing(".") |> String.slice(0, @max_length)
  def name(reason) when is_atom(reason), do: reason |> Atom.to_string() |> String.replace("_", " ")
  def name({tag, text}) when is_atom(tag) and is_binary(text), do: "#{name(tag)}: #{name(text)}"

  def name(reason) when is_tuple(reason) and tuple_size(reason) > 0 and is_atom(elem(reason, 0)) do
    [tag | rest] = Tuple.to_list(reason)
    Enum.join([name(tag) | Enum.filter(rest, &is_integer/1)], " ")
  end

  def name(_reason), do: "an error Symphony has no name for"

  @doc """
  A value a person gave, quoted for a sentence: “SY-1”, “42”. A value that is not text or a number
  reads as "that value".
  """
  @spec quote_value(term()) :: String.t()
  def quote_value(value) when is_binary(value), do: "“#{String.slice(value, 0, 60)}”"
  def quote_value(value) when is_number(value) or (is_atom(value) and not is_nil(value) and not is_boolean(value)), do: "“#{value}”"
  def quote_value(_value), do: "that value"

  # A run's error reaches the orchestrator inside the exception that ended its task, or inside a
  # QA pass's or an epic review's own error.
  defp unwrap({%RunFailedError{reason: reason}, _stacktrace}), do: unwrap(reason)
  defp unwrap(%RunFailedError{reason: reason}), do: unwrap(reason)
  defp unwrap({:host_run_failed, reason}), do: unwrap(reason)
  defp unwrap({:host_held_pull_request_run, {:host_held, _hold} = held}), do: held
  defp unwrap(reason), do: reason

  defp sentence({:host_run_ended, "failed", error}, context), do: "The run failed on #{host(context)}." <> runner_error(error)
  defp sentence({:host_run_ended, outcome, _error}, context), do: host_run_ended(outcome, host(context), run_finished(context))
  defp sentence({:host_restarted, _error}, context), do: "#{capitalized(host(context))} restarted under the run, and the next run goes on from where it stopped."

  defp sentence({:out_of_memory, _error}, context), do: out_of_memory(host(context), run_finished(context)) <> "."

  defp sentence({:symphony_unreachable, _error}, context),
    do: "#{capitalized(host(context))} could not reach Symphony for too long, so the run was interrupted, and the next run goes on from where it stopped."

  defp sentence({:host_run_undecided, _error}, _context), do: "The run ended, but Symphony could not decide what comes after it."
  defp sentence({:host_dispatch_failed, _reason}, _context), do: "Symphony could not send the run to a host."
  defp sentence({:host_held, hold}, _context), do: "The run is held: #{HostHold.describe(hold)}."
  defp sentence({:orchestrator_down, _reason}, _context), do: "Symphony restarted while the run was waiting on its host."

  defp sentence({:usage_limited, _info}, _context), do: "The agent reached its provider's usage limit."

  defp sentence({:model_api_unreachable, info}, _context) when is_map(info) do
    if UsageLimit.sign_in_failed?(info),
      do: "The agent could not sign in to its model provider.",
      else: "The agent could not reach the model API."
  end

  defp sentence({:resume_not_found, %{session_id: session_id}}, _context) when is_binary(session_id),
    do: "The agent could not resume its saved session #{session_id}: Claude Code found no conversation with that id."

  defp sentence({:budget_exhausted, %{limit: limit}}, _context) when is_integer(limit),
    do: "The run spent its token budget of #{TokenBudget.compact(limit)} tokens."

  defp sentence({:ci_pending, %{runs: [_ | _] = runs}}, _context),
    do: "The run ended to wait for CI, still running: #{Enum.map_join(runs, ", ", &(Map.get(&1, :workflow_name) || "a workflow"))}."

  defp sentence({:ci_pending, _info}, _context), do: "The run ended to wait for CI, which was still running."
  defp sentence({:instructions_behind, _behind}, _context), do: "The run's instructions need a newer Symphony build, so it waits for that build."
  defp sentence({:workflow_unrenderable, %{error: error}}, _context), do: "The repository's WORKFLOW.md can't be rendered: #{error}."
  defp sentence({:linear_unavailable, _reason}, _context), do: "Linear could not be reached."

  defp sentence({:gh_failed, _args, _status, output}, _context) when is_binary(output) do
    if output =~ "no pull requests found", do: "No pull request for this branch yet.", else: @sentences.gh_failed
  end

  defp sentence({:state_not_found, state}, _context) when is_binary(state), do: "Linear has no state named “#{state}”."

  # A call to a Symphony process that was not running names the process.
  defp sentence({:noproc, {_module, _function, [server | _args]}}, _context) when is_atom(server) and not is_nil(server),
    do: "#{process_name(server)} was not running."

  defp sentence({:protected_paths_changed, files}, _context) when is_list(files),
    do: "The change touches protected paths, which need your approval: #{files |> Enum.take(3) |> Enum.join(", ")}."

  defp sentence({:not_allowed, why}, _context) when is_binary(why), do: "Symphony refused it: #{String.trim_trailing(why, ".")}."
  defp sentence({:http_status, 403, _body}, _context), do: "The service refused it: Symphony lacks the permission (HTTP status 403)."
  defp sentence({:http_status, 503, _body}, _context), do: "The service it called was unavailable (HTTP status 503)."
  defp sentence({:setup_block, {:verification_failed, cause}}, _context), do: dev_server(cause)
  defp sentence({:setup_block, _cause}, _context), do: dev_server(nil)
  defp sentence({:tool_failure_circuit_breaker, _payload}, _context), do: "The agent repeated a failing tool call until Symphony stopped it."

  defp sentence({exited, status, _output}, _context) when exited in [:port_exit, :exit_status] and is_integer(status),
    do: "The agent's process exited with status #{status}."

  defp sentence({exited, status}, _context) when exited in [:port_exit, :exit_status] and is_integer(status),
    do: "The agent's process exited with status #{status}."

  # Its exit status is not known: the write failed first.
  defp sentence({:port_exit, :epipe, _output}, _context), do: "The agent's process ended while Symphony was writing to it."
  defp sentence({:port_exit, :epipe}, _context), do: "The agent's process ended while Symphony was writing to it."

  defp sentence({:ticket_repo, {:ticket_has_no_repo, _issue_id}}, _context), do: "Its ticket names no repository."
  defp sentence({:ticket_repo, {:repo_not_configured, _repo_key}}, _context), do: "Its ticket's repository is not set up in Symphony."
  defp sentence({:ticket_repo, _reason}, _context), do: "Symphony could not tell which repository its ticket belongs to."

  defp sentence({:linear_api_status, status, _body}, _context) when is_integer(status) and (status == 429 or status >= 500),
    do: "Linear could not be reached."

  defp sentence({:linear_api_status, status, _body}, _context) when is_integer(status), do: "Linear refused the request (HTTP status #{status})."
  defp sentence({:linear_api_request, _reason}, _context), do: "Linear could not be reached."

  # A request that got no answer: the connection failed, not Symphony's own code.
  defp sentence(%connection{reason: reason}, context) when connection in [Req.TransportError, Req.HTTPError],
    do: reason |> sentence(context) |> known() || "The connection failed before an answer came."

  # A task that crashed on an exception of Symphony's own code, not on a run's error.
  defp sentence({%{__exception__: true}, _stacktrace}, _context), do: "Symphony hit an error in its own code; its log has the details."
  defp sentence(%{__exception__: true}, _context), do: "Symphony hit an error in its own code; its log has the details."

  defp sentence(reason, _context) when is_atom(reason), do: Map.get(@sentences, reason, @unknown_reason_sentence)

  # The other errors are tagged tuples whose first element names them, whatever else they carry; a
  # tag with no sentence of its own reads as the known error it wraps, if any.
  defp sentence(reason, context) when is_tuple(reason) and tuple_size(reason) > 0 and is_atom(elem(reason, 0)) do
    tag = elem(reason, 0)

    case Map.fetch(@sentences, tag) do
      {:ok, sentence} when tag in @wrapping_tags -> wrapped(reason, context, sentence)
      {:ok, sentence} -> sentence
      :error -> wrapped(reason, context, @unknown_reason_sentence)
    end
  end

  defp sentence(_reason, _context), do: @unknown_reason_sentence

  defp wrapped(reason, context, otherwise) do
    reason
    |> Tuple.to_list()
    |> Enum.drop(1)
    |> Enum.reverse()
    |> Enum.find_value(otherwise, fn inner ->
      if is_atom(inner) or is_tuple(inner), do: inner |> unwrap() |> sentence(context) |> known()
    end)
  end

  @process_names %{
    SymphonyElixir.RunStore => "Symphony's store",
    SymphonyElixir.Orchestrator => "Symphony's orchestrator",
    SymphonyElixir.TaskSupervisor => "Symphony's task supervisor",
    SymphonyElixir.WorkspaceCleanup => "Symphony's workspace cleanup"
  }

  defp process_name(server) do
    case Map.fetch(@process_names, server) do
      {:ok, name} -> name
      :error -> "Symphony's " <> (server |> Atom.to_string() |> String.split(".") |> List.last() |> Macro.underscore() |> String.replace("_", " "))
    end
  end

  defp known(@unknown_reason_sentence), do: nil
  defp known(sentence), do: sentence

  # Why the verification dev server kept the run from setting up (`SymphonyElixir.SetupBlock`).
  defp dev_server({:dev_server_build_failed, 127}), do: "The verification dev server's build ran a command the sandbox does not have."
  defp dev_server({:dev_server_build_failed, status}) when is_integer(status), do: "The verification dev server's build failed with exit status #{status}."
  defp dev_server(:dev_server_build_timeout), do: "The verification dev server's build took longer than its time limit."
  defp dev_server(:health_timeout), do: "The verification dev server did not pass its health check in time."
  defp dev_server({:dev_server_exit, status}) when is_integer(status), do: "The verification dev server exited with status #{status} before it was healthy."
  defp dev_server(_cause), do: "The verification dev server did not start, so the run could not set up."

  # A host run that did not pass, from its outcome and, for one Symphony ended, why it did.
  defp host_run_ended("lost", host, run_finished), do: lost(field(run_finished, :ended_because), host, run_finished)
  defp host_run_ended("stopped", host, run_finished), do: stopped(field(run_finished, :ended_because), host)
  defp host_run_ended("cancelled", host, _run_finished), do: "The run on #{host} was cancelled."
  defp host_run_ended(_outcome, host, _run_finished), do: "The run on #{host} ended without passing."

  # What the runner said failed, after the run's own sentence: " The agent's turn failed: command timeout."
  defp runner_error(error) when is_binary(error) do
    case error |> String.trim() |> String.split("\n") |> List.last() |> String.trim_trailing(".") do
      "" -> ""
      said -> " #{said}."
    end
  end

  defp runner_error(_none), do: ""

  defp lost("start_declined", host, _run_finished), do: "#{capitalized(host)} declined to start the run."
  defp lost("host_full", host, _run_finished), do: "#{capitalized(host)} had no place left for the run."
  defp lost("runner_unreached", host, _run_finished), do: "The runner on #{host} never reached Symphony."
  defp lost("runner_ended", host, run_finished), do: "The runner on #{host} stopped before it reported" <> runner_status(run_finished) <> "."
  defp lost("runner_gone", host, _run_finished), do: "The runner on #{host} is gone, so the run cannot report."
  defp lost("out_of_memory", host, run_finished), do: out_of_memory(host, run_finished) <> "."
  defp lost("run_missing", host, _run_finished), do: "#{capitalized(host)} has no trace of the run: its sandbox is gone."
  defp lost("host_silent", host, _run_finished), do: "#{capitalized(host)} stopped reporting, so the run was lost."
  defp lost("reports_refused", _host, _run_finished), do: "Symphony could not store the run's reports, so the run could not report its end."
  defp lost("host_recreated", host, _run_finished), do: "#{capitalized(host)} was recreated, and the run's sandbox with it."
  defp lost("host_restarted", host, _run_finished), do: "#{capitalized(host)} restarted under the run."
  defp lost(_unrecorded, host, _run_finished), do: "The runner on #{host} stopped before it reported."

  defp out_of_memory(host, run_finished) do
    stopped = "#{capitalized(host)} ran out of memory for its runs and stopped this one"

    case field(run_finished, :memory_used_mb) do
      used_mb when is_integer(used_mb) -> "#{stopped}, which #{MemoryKills.describe_use(used_mb, field(run_finished, :memory_guaranteed_mb))}"
      _not_said -> stopped
    end
  end

  defp stopped("host_silent", host), do: "#{capitalized(host)} stopped reporting, so the run was stopped."
  defp stopped("symphony_unreachable", host), do: "#{capitalized(host)} could not reach Symphony for too long, so the run was interrupted."
  defp stopped(_by_its_runner, host), do: "The run on #{host} was stopped."

  # ", with exit status 1": how the runner's process ended, when its host saw it and said it in words.
  defp runner_status(run_finished) do
    case field(run_finished, :runner_status) do
      status when is_binary(status) -> if Regex.match?(~r/\A[a-z][a-z :]{0,30}\d{0,5}\z/, status), do: ", with #{status}", else: ""
      _unknown -> ""
    end
  end

  defp host(context) do
    case Map.get(context, :host_name) do
      name when is_binary(name) and name != "" -> name
      _unknown -> "its host"
    end
  end

  defp run_finished(context) do
    case Map.get(context, :run_finished) do
      %{} = payload -> payload
      _none -> %{}
    end
  end

  defp field(map, key), do: Map.get(map, key, Map.get(map, Atom.to_string(key)))

  defp capitalized(<<first::utf8, rest::binary>>), do: String.upcase(<<first::utf8>>) <> rest

  # A host name is the only part a person or a host sets: a long one is cut at a word, never mid-word.
  defp bound(sentence) do
    if String.length(sentence) <= @max_length do
      sentence
    else
      # Every sentence opens with words of its own, so a cut always keeps some.
      words = sentence |> String.slice(0, @max_length - 1) |> String.split(" ") |> Enum.drop(-1) |> Enum.join(" ")
      words <> "…"
    end
  end
end
