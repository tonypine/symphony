defmodule SymphonyElixir.ReviewAgent.Verdict do
  @moduledoc """
  The reviewer's verdict contract: the `review_verdict` tool the reviewer calls with its verdict,
  and the coercion that reads a verdict map, whether it came as the tool's input or as JSON
  scraped from the reviewer's final message (`SymphonyElixir.ReviewAgent.parse_response/1`).

  The coercion is lenient where a slip has only one reading: a verdict word in another case or a
  synonym (`Approved`, `changes_requested`, `request-changes`, `blocked`), and a line range given
  as one line (`12`, `"12"`), a span (`"12-15"`), a reversed pair (`[15, 12]`) or an object
  (`{"start": 12, "end": 15}`).

  `comments` is text, one note to a line, and a list of notes is read too. As a list in the schema it
  was the argument whose call did not parse: a model writes a list of sentences as it writes text,
  so the argument's own tag ended up inside the call's JSON (`"comments": <parameter
  name="comments">["...`), and the harness refused the call before Symphony saw it. Text needs no JSON
  of the model's own.

  Nothing the reviewer gave is accepted and then dropped: a field the tool does not name (on the
  verdict or a finding), a comment or an unread file that is not a string and a finding's
  `decision` that is not one are refused, and the refusal states the valid shape
  (`SymphonyElixir.Codex.DynamicTool`). Every part of an accepted verdict is stored on its event
  (`SymphonyElixir.TicketEvents.VerdictFacts`).
  """

  alias SymphonyElixir.AgentTools.ArgumentShape
  alias SymphonyElixir.{CheckType, TicketChecks, TraceRecord}

  @tool_name "review_verdict"

  # The check types QA proves after the review, so a review does not answer for them.
  @qa_proved_types ["qa_step", "design_match"]

  @verdict_words %{
    "approve" => :approve,
    "approved" => :approve,
    "request_changes" => :request_changes,
    "request_change" => :request_changes,
    "changes_requested" => :request_changes,
    "block" => :block,
    "blocked" => :block
  }

  @line_span ~r/\A\s*L?(\d+)\s*(?:(?:-|–|:|\.\.)\s*L?(\d+))?\s*\z/i

  @finding_schema %{
    "type" => "object",
    "additionalProperties" => false,
    "required" => ["summary", "file", "line_range", "quoted_snippet", "suggested_fix"],
    "properties" => %{
      "summary" => %{"type" => "string", "description" => "A concise, actionable summary of the problem."},
      "file" => %{"type" => "string", "description" => "The file's path from the repository root, e.g. lib/app/thing.ex."},
      "line_range" => %{
        "type" => "array",
        "items" => %{"type" => "integer", "minimum" => 1},
        "minItems" => 2,
        "maxItems" => 2,
        "description" => "[start, end]: the 1-based lines the quoted snippet sits on, start no later than end."
      },
      "quoted_snippet" => %{"type" => "string", "description" => "The exact line or lines at line_range, copied from the diff or the file."},
      "suggested_fix" => %{"type" => "string", "description" => "A concrete fix."},
      "decision" => %{"type" => "string", "description" => "The ticket's recorded decision the finding is about, as D<n>, only when it is about one."}
    }
  }

  @check_schema %{
    "type" => "object",
    "additionalProperties" => false,
    "required" => ["id", "proved", "evidence"],
    "properties" => %{
      "id" => %{"type" => "string", "description" => "The check's id in the plan, e.g. c2."},
      "proved" => %{"type" => "boolean", "description" => "Whether the change, its tests and the pull request's description prove the check."},
      "evidence" => %{"type" => "string", "description" => "What proves it, or what is missing: the test, the lines or the part of the description you read."}
    }
  }

  @tool_spec %{
    "name" => @tool_name,
    "description" =>
      "Record your review verdict. Call it once the review is done, then end your turn. " <>
        "A verdict the tool refuses comes back with the reason: fix it and call the tool again. A later call replaces an earlier one.",
    "inputSchema" => %{
      "type" => "object",
      "additionalProperties" => false,
      "required" => ["verdict"],
      "properties" => %{
        "verdict" => %{"type" => "string", "enum" => ["approve", "request_changes", "block"]},
        "findings" => %{"type" => "array", "items" => @finding_schema, "description" => "Each problem, with the evidence that proves it."},
        "comments" => %{"type" => "string", "description" => "Notes that are not findings, as plain text, one note to a line."},
        "checks" => %{
          "type" => "array",
          "items" => @check_schema,
          "description" => "Each check of the ticket's plan, by its id, stated as proved or not. approve needs every check proved."
        },
        "trace" => Map.put(TraceRecord.schema(), "description", "The path the change lives on, and its gaps. approve needs one that leaves no major gap open."),
        "reason" => %{"type" => "string", "description" => "Why the change is blocked; required for block."},
        "unread_files" => %{
          "type" => "array",
          "items" => %{"type" => "string"},
          "description" => "The changed files you did not read before giving the verdict, when you ran out of time or turns. Leave it out once you read the whole change."
        }
      }
    }
  }

  # A whole verdict the tool takes, for a review that answers for the check c1.
  @example %{
    "verdict" => "approve",
    "findings" => [],
    "checks" => [%{"id" => "c1", "proved" => true, "evidence" => "test/app/thing_test.exs: covers the empty list."}],
    "trace" => %{
      "segments" => [
        %{
          "id" => "p1",
          "name" => "The page asks for the list",
          "where" => "lib/app/thing.ex",
          "exists" => "yes",
          "evidence" => "lib/app/thing.ex:12 calls it",
          "owner" => "c1",
          "tested_by" => "test/app/thing_test.exs"
        }
      ],
      "gaps" => [],
      "earlier" => []
    },
    "comments" => "The name `thing` says little.",
    "reason" => "Every check is proved."
  }

  # The argument a refusal of a verdict's shape is about.
  @shaped_arguments %{
    invalid_comments: "comments",
    invalid_unread_files: "unread_files",
    invalid_findings: "findings",
    invalid_finding: "findings",
    invalid_checks: "checks",
    invalid_trace: "trace"
  }

  @spec tool_name() :: String.t()
  def tool_name, do: @tool_name

  @doc "The `review_verdict` tool's spec, as the agent's tool list carries it."
  @spec tool_spec() :: map()
  def tool_spec, do: @tool_spec

  @doc "A verdict the tool takes, which its refusal shows."
  @spec example() :: map()
  def example, do: @example

  @doc "The tool's argument names."
  @spec tool_arguments() :: [String.t()]
  def tool_arguments, do: Map.keys(@tool_spec["inputSchema"]["properties"])

  @doc """
  The `review_verdict` tool's call: reads `args` as a verdict and sends it to `sink`, the reviewer
  process (`{:review_verdict, result}`), which takes the last one a turn recorded. A verdict it
  cannot read comes back as the error, so the model fixes it in the same turn. `opts[:plan_checks]`
  are the ids of the ticket's plan checks the verdict answers for (`plan_checks/1`, `from_map/2`).
  """
  @spec record(map(), pid() | nil) :: {:ok, map()} | {:error, term()}
  def record(args, sink), do: record(args, sink, [])

  @spec record(map(), pid() | nil, keyword()) :: {:ok, map()} | {:error, term()}
  def record(args, sink, opts) when is_pid(sink) do
    case from_map(args, opts) do
      {:ok, result} ->
        send(sink, {:review_verdict, result})

        {:ok,
         %{
           "recorded" => true,
           "verdict" => Atom.to_string(result.verdict),
           "next" => "Symphony recorded the verdict. End your turn now."
         }}

      {:error, reason} ->
        {:error, {:invalid_review_verdict, shape_fault(reason, args)}}
    end
  end

  def record(_args, _sink, _opts), do: {:error, :review_verdict_unavailable}

  # An argument of another shape than the schema gives is refused naming it, what was sent and what
  # is taken; one of the right shape keeps the reason it was refused for.
  defp shape_fault(reason, args) do
    argument = @shaped_arguments[if(is_tuple(reason), do: elem(reason, 0), else: reason)]

    with true <- is_binary(argument),
         {:error, {:argument_shape, _message} = fault} <- ArgumentShape.check(@tool_spec["inputSchema"], Map.take(args, [argument])) do
      fault
    else
      _of_its_shape -> reason
    end
  end

  @doc """
  The ids of the checks of the ticket `issue_id`'s plan a review answers for: every check of the
  current plan (`SymphonyElixir.TicketChecks`) but the ones a person waived and the ones QA proves
  by walking the built app (`qa_step`, `design_match`: `SymphonyElixir.CheckType`). None for a
  ticket that is not groomed.
  """
  @spec plan_checks(String.t() | nil) :: [String.t()]
  def plan_checks(issue_id) when is_binary(issue_id) do
    for %{id: id, state: state} = check <- TicketChecks.list(issue_id), state != :waived, CheckType.of(check) not in @qa_proved_types, do: id
  end

  def plan_checks(_issue_id), do: []

  @doc """
  Reads a decoded verdict object into the reviewer's result.

  `opts[:plan_checks]` are the ids of the plan checks the review answers for (`plan_checks/1`). A
  verdict's `checks` must name only those, and `approve` is refused while one of them is not stated
  as proved (`{:unproved_checks, ids}`), so a review cannot approve past a check it did not prove.
  `approve` is refused too without a `trace` of the path the change lives on
  (`SymphonyElixir.TraceRecord`), or with one that leaves a major gap open (`trace_fault/1`).
  `opts[:open_items]` are the ids of the review's items still open
  (`SymphonyElixir.TicketItems.open_ids/2`): any verdict is refused while one is
  (`{:open_items, ids}`), so a review answers every point the Conductor recorded for it first.
  """
  @spec from_map(term()) :: {:ok, map()} | {:error, term()}
  def from_map(decoded), do: from_map(decoded, [])

  @spec from_map(term(), keyword()) :: {:ok, map()} | {:error, term()}
  def from_map(decoded, opts) when is_map(decoded) do
    plan_checks = Keyword.get(opts, :plan_checks, [])

    with :ok <- answered_items(Keyword.get(opts, :open_items, [])),
         :ok <- known_fields(decoded, tool_arguments(), :unknown_field),
         {:ok, verdict} <- coerce_verdict(Map.get(decoded, "verdict")),
         {:ok, comments} <- coerce_comments(Map.get(decoded, "comments")),
         {:ok, findings} <- coerce_findings(Map.get(decoded, "findings")),
         {:ok, reason} <- coerce_reason(Map.get(decoded, "reason"), verdict),
         {:ok, unread_files} <- coerce_unread_files(Map.get(decoded, "unread_files")),
         {:ok, checks} <- coerce_checks(Map.get(decoded, "checks")),
         :ok <- known_checks(checks, plan_checks),
         {:ok, trace} <- coerce_trace(Map.get(decoded, "trace")),
         result = %{
           verdict: verdict,
           comments: comments,
           findings: findings,
           reason: reason,
           unread_files: unread_files,
           checks: checks,
           trace: trace
         },
         {:ok, result} <- validate_result(result),
         :ok <- proved_checks(result, plan_checks),
         :ok <- traced_path(result) do
      {:ok, compact_result(result)}
    end
  end

  def from_map(_decoded, _opts), do: {:error, :not_a_json_object}

  @doc """
  What was wrong with a verdict, in a sentence the model can act on. A tool it names is named by
  its marker, which the tool's answer and the reviewer's repair prompt fill as the reviewer's
  harness calls it (`SymphonyElixir.ToolNames`).
  """
  @spec describe_error(term()) :: String.t()
  def describe_error(:empty_response), do: "the reply was empty."
  def describe_error(:no_json_object), do: "the reply had no {{tool:review_verdict}} call and no JSON object."
  def describe_error(:not_a_json_object), do: "the verdict must be a JSON object."
  def describe_error({:invalid_json, %Jason.DecodeError{} = error}), do: "the JSON object did not parse (#{Exception.message(error)})."
  def describe_error(:invalid_verdict), do: "`verdict` must be one of approve, request_changes or block."
  def describe_error({:argument_shape, message}), do: message
  def describe_error(:invalid_comments), do: "`comments` must be text, one note to a line."
  def describe_error(:invalid_unread_files), do: "`unread_files` must be a list of file paths."
  def describe_error(:invalid_findings), do: "`findings` must be a list of objects."
  def describe_error(:invalid_finding), do: "each finding must be an object."
  def describe_error(:unknown_field), do: "the verdict names a field the tool does not take; use only the fields of the valid shape."

  def describe_error(:invalid_finding_field),
    do: "a finding names a field the tool does not take; a finding takes summary, file, line_range, quoted_snippet, suggested_fix and decision."

  def describe_error(:invalid_finding_decision), do: "a finding's `decision` must be a recorded decision's id, such as D2."
  def describe_error(:invalid_finding_summary), do: "each finding needs a non-empty `summary`."
  def describe_error(:invalid_finding_file), do: "each finding needs a non-empty `file`."
  def describe_error(:invalid_finding_quoted_snippet), do: "each finding needs a non-empty `quoted_snippet`."
  def describe_error(:invalid_finding_suggested_fix), do: "each finding needs a non-empty `suggested_fix`."
  def describe_error(:invalid_finding_line_range), do: "each finding's `line_range` must be [start, end] with positive line numbers."
  def describe_error(:missing_block_reason), do: "a block needs a non-empty `reason`."
  def describe_error(:missing_request_changes_comments), do: "request_changes needs at least one finding, comment or major gap in its `trace`."

  def describe_error(:invalid_checks),
    do: "`checks` must be a list of objects, each with a plan check's `id`, `proved` (true or false) and a non-empty `evidence`."

  def describe_error({:unknown_checks, ids}),
    do: "`checks` names #{Enum.join(ids, ", ")}, which is not a check of the plan this review answers for; state only the checks the review's instructions name."

  def describe_error({:unproved_checks, ids}),
    do:
      "approve needs every check of the plan stated as proved in `checks`, and #{Enum.join(ids, ", ")} #{if length(ids) == 1, do: "is", else: "are"} not. " <>
        "Prove each from the diff, its tests and the pull request's title and description, or request changes naming the check the change does not meet."

  def describe_error({:open_items, ids}),
    do:
      "the review's items #{Enum.join(ids, ", ")} #{if length(ids) == 1, do: "is", else: "are"} still open. " <>
        "Read them with {{tool:ticket_items}}, answer each with {{tool:ticket_record}} `item.answered` (the answer and its evidence), then record the verdict again."

  def describe_error({:invalid_trace, why}), do: "`trace` could not be read: #{why}."
  def describe_error(:missing_trace), do: "approve needs the `trace` of the path the change lives on."

  def describe_error({:open_majors, ids}),
    do: "approve needs a `trace` that leaves no major gap open, and #{Enum.join(ids, ", ")} #{if length(ids) == 1, do: "is", else: "are"}. Request changes for it."

  def describe_error(reason), do: "#{inspect(reason)}."

  defp coerce_verdict(verdict) when is_binary(verdict) do
    word =
      verdict
      |> String.trim()
      |> String.downcase()
      |> String.replace(~r/[\s-]+/, "_")

    case Map.fetch(@verdict_words, word) do
      {:ok, verdict} -> {:ok, verdict}
      :error -> {:error, :invalid_verdict}
    end
  end

  defp coerce_verdict(_verdict), do: {:error, :invalid_verdict}

  defp coerce_comments(nil), do: {:ok, []}
  defp coerce_comments(text) when is_binary(text), do: text |> String.split("\n") |> Enum.map(&String.replace(&1, ~r/\A\s*[-*]\s+/, "")) |> coerce_comments()

  defp coerce_comments(comments) when is_list(comments) do
    if Enum.all?(comments, &is_binary/1),
      do: {:ok, comments |> Enum.map(&String.trim/1) |> Enum.reject(&(&1 == ""))},
      else: {:error, :invalid_comments}
  end

  defp coerce_comments(_comments), do: {:error, :invalid_comments}

  defp coerce_unread_files(nil), do: {:ok, []}

  defp coerce_unread_files(files) when is_list(files) do
    if Enum.all?(files, &is_binary/1),
      do: {:ok, files |> Enum.map(&String.trim/1) |> Enum.reject(&(&1 == "")) |> Enum.uniq()},
      else: {:error, :invalid_unread_files}
  end

  defp coerce_unread_files(_files), do: {:error, :invalid_unread_files}

  defp coerce_checks(nil), do: {:ok, []}

  defp coerce_checks(checks) when is_list(checks) do
    Enum.reduce_while(checks, {:ok, []}, fn check, {:ok, acc} ->
      case coerce_check(check) do
        {:ok, check} -> {:cont, {:ok, acc ++ [check]}}
        :error -> {:halt, {:error, :invalid_checks}}
      end
    end)
  end

  defp coerce_checks(_checks), do: {:error, :invalid_checks}

  defp coerce_check(%{"id" => id, "proved" => proved, "evidence" => evidence} = check) when is_boolean(proved) do
    with :ok <- known_fields(check, Map.keys(@check_schema["properties"]), :error),
         {:ok, id} <- required_string(id, :error),
         {:ok, evidence} <- required_string(evidence, :error) do
      {:ok, %{id: String.downcase(id), proved: proved, evidence: evidence}}
    else
      _invalid -> :error
    end
  end

  defp coerce_check(_check), do: :error

  defp answered_items([]), do: :ok
  defp answered_items(ids), do: {:error, {:open_items, ids}}

  # A check the plan does not hold is refused, as the plan's own tools refuse one, so nothing is
  # stated proved that the plan does not ask for.
  defp known_checks(checks, plan_checks) do
    case checks |> Enum.map(& &1.id) |> Enum.reject(&(&1 in plan_checks)) |> Enum.uniq() do
      [] -> :ok
      unknown -> {:error, {:unknown_checks, unknown}}
    end
  end

  defp proved_checks(%{verdict: :approve} = result, plan_checks) do
    case unproved_checks(result, plan_checks) do
      [] -> :ok
      open -> {:error, {:unproved_checks, open}}
    end
  end

  defp proved_checks(_result, _plan_checks), do: :ok

  @doc """
  The ids in `plan_checks` that `result`'s `checks` do not state as proved: one left out or stated
  unproved. An approve needs none, whoever turns a verdict into one (the tool, the final message,
  `SymphonyElixir.ReviewAgent.honour_decisions/3`). The last statement of a check counts.
  """
  @spec unproved_checks(map(), [String.t()]) :: [String.t()]
  def unproved_checks(result, plan_checks) do
    stated = result |> Map.get(:checks, []) |> Map.new(&{&1.id, &1.proved})
    Enum.reject(plan_checks, &(Map.get(stated, &1) == true))
  end

  @doc """
  Why `result`'s trace keeps it from being an approve: it has none (`:missing_trace`), or it leaves
  major gaps open (`{:open_majors, ids}`); nil when nothing does. Whoever turns a verdict into an
  approve asks it.
  """
  @spec trace_fault(map()) :: :missing_trace | {:open_majors, [String.t()]} | nil
  def trace_fault(%{trace: %{} = trace}) do
    case TraceRecord.open_majors(trace) do
      [] -> nil
      majors -> {:open_majors, Enum.map(majors, & &1.id)}
    end
  end

  def trace_fault(_result), do: :missing_trace

  defp traced_path(%{verdict: :approve} = result) do
    case trace_fault(result) do
      nil -> :ok
      fault -> {:error, fault}
    end
  end

  defp traced_path(_result), do: :ok

  defp coerce_trace(nil), do: {:ok, nil}

  defp coerce_trace(trace) do
    with {:error, why} <- TraceRecord.parse(trace), do: {:error, {:invalid_trace, why}}
  end

  defp coerce_findings(nil), do: {:ok, []}

  defp coerce_findings(findings) when is_list(findings) do
    findings
    |> Enum.map(&coerce_finding/1)
    |> collect_coerced_findings([])
  end

  defp coerce_findings(_findings), do: {:error, :invalid_findings}

  defp collect_coerced_findings([], acc), do: {:ok, Enum.reverse(acc)}
  defp collect_coerced_findings([{:ok, finding} | rest], acc), do: collect_coerced_findings(rest, [finding | acc])
  defp collect_coerced_findings([{:error, reason} | _rest], _acc), do: {:error, reason}

  defp coerce_finding(finding) when is_map(finding) do
    with :ok <- known_fields(finding, Map.keys(@finding_schema["properties"]), :invalid_finding_field),
         :ok <- valid_decision(Map.get(finding, "decision")),
         {:ok, summary} <- required_string(Map.get(finding, "summary"), :invalid_finding_summary),
         {:ok, file} <- required_string(Map.get(finding, "file"), :invalid_finding_file),
         {:ok, line_range} <- coerce_line_range(Map.get(finding, "line_range")),
         {:ok, quoted_snippet} <- required_string(Map.get(finding, "quoted_snippet"), :invalid_finding_quoted_snippet),
         {:ok, suggested_fix} <- required_string(Map.get(finding, "suggested_fix"), :invalid_finding_suggested_fix) do
      {:ok,
       maybe_put_decision(
         %{
           summary: summary,
           file: file,
           line_range: line_range,
           quoted_snippet: quoted_snippet,
           suggested_fix: suggested_fix
         },
         Map.get(finding, "decision")
       )}
    end
  end

  defp coerce_finding(_finding), do: {:error, :invalid_finding}

  # The recorded decision a finding is about (`ReviewAgent.honour_decisions/3`), as `D<n>`.
  defp maybe_put_decision(finding, decision) when is_binary(decision) do
    case String.trim(decision) |> String.upcase() do
      "" -> finding
      decision -> Map.put(finding, :decision, decision)
    end
  end

  defp maybe_put_decision(finding, _decision), do: finding

  defp valid_decision(decision) when is_nil(decision) or is_binary(decision), do: :ok
  defp valid_decision(_decision), do: {:error, :invalid_finding_decision}

  # A map's fields the tool names; any other is refused rather than dropped.
  defp known_fields(map, fields, error), do: if(Enum.all?(Map.keys(map), &(&1 in fields)), do: :ok, else: {:error, error})

  defp required_string(value, error) when is_binary(value) do
    case String.trim(value) do
      "" -> {:error, error}
      trimmed -> {:ok, trimmed}
    end
  end

  defp required_string(_value, error), do: {:error, error}

  # One line (`12`, `"12"`, `[12]`), a span (`[12, 15]`, `"12-15"`, `{"start": 12, "end": 15}`),
  # and a reversed pair, which is put in order.
  defp coerce_line_range(%{"start" => start_line} = range), do: coerce_line_pair(start_line, Map.get(range, "end", start_line))
  defp coerce_line_range([start_line, end_line]), do: coerce_line_pair(start_line, end_line)
  defp coerce_line_range([line]), do: coerce_line_pair(line, line)
  defp coerce_line_range(line) when is_integer(line), do: coerce_line_pair(line, line)

  defp coerce_line_range(text) when is_binary(text) do
    case Regex.run(@line_span, text) do
      [_match, start_line] -> coerce_line_pair(start_line, start_line)
      [_match, start_line, end_line] -> coerce_line_pair(start_line, end_line)
      nil -> {:error, :invalid_finding_line_range}
    end
  end

  defp coerce_line_range(_line_range), do: {:error, :invalid_finding_line_range}

  defp coerce_line_pair(start_line, end_line) do
    with {:ok, start_line} <- coerce_positive_integer(start_line),
         {:ok, end_line} <- coerce_positive_integer(end_line) do
      {:ok, {min(start_line, end_line), max(start_line, end_line)}}
    else
      _other -> {:error, :invalid_finding_line_range}
    end
  end

  defp coerce_positive_integer(value) when is_integer(value) and value > 0, do: {:ok, value}

  defp coerce_positive_integer(value) when is_binary(value) do
    case Integer.parse(String.trim(value)) do
      {integer, ""} when integer > 0 -> {:ok, integer}
      _other -> {:error, :invalid_positive_integer}
    end
  end

  defp coerce_positive_integer(_value), do: {:error, :invalid_positive_integer}

  defp coerce_reason(reason, :block) when is_binary(reason) do
    case String.trim(reason) do
      "" -> {:error, :missing_block_reason}
      trimmed -> {:ok, trimmed}
    end
  end

  defp coerce_reason(_reason, :block), do: {:error, :missing_block_reason}
  defp coerce_reason(reason, _verdict) when is_binary(reason), do: {:ok, String.trim(reason)}
  defp coerce_reason(_reason, _verdict), do: {:ok, nil}

  # A major gap in the trace is reason enough to request changes: it may sit outside the diff, where
  # no finding can quote a line.
  defp validate_result(%{verdict: :request_changes, comments: [], findings: []} = result) do
    case trace_fault(result) do
      {:open_majors, _ids} -> {:ok, result}
      _no_open_major -> {:error, :missing_request_changes_comments}
    end
  end

  defp validate_result(result), do: {:ok, result}

  defp compact_result(result) do
    result
    |> drop_when(:reason, nil)
    |> drop_when(:unread_files, [])
    |> drop_when(:checks, [])
    |> drop_when(:trace, nil)
  end

  defp drop_when(result, key, empty) do
    if Map.get(result, key) == empty, do: Map.delete(result, key), else: result
  end
end
