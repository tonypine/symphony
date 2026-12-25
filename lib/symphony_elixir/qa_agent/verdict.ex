defmodule SymphonyElixir.QaAgent.Verdict do
  @moduledoc """
  The QA agent's verdict contract: the `qa_verdict` tool the QA agent calls as its last act, and
  the coercion that reads a verdict map, whether it came as the tool's input or as JSON scraped
  from the agent's final message (`SymphonyElixir.QaAgent.parse_response/1`, the fallback kept for
  one release).

  The call is the verdict: `record/2` sends it to the QA process the moment it arrives, so a pass
  whose session then ends without a word (an empty final message, a `claude` process that never
  exits) still has it. The coercion is lenient where a slip has only one reading, as the
  reviewer's `SymphonyElixir.ReviewAgent.Verdict` is: a verdict or step status in any case or a
  synonym (`PASS`, `Failed`, `block`), `findings` as a list, a single object or a single sentence,
  `steps` as a list or a single object, and `needs_person`/`needs_dev_server` as `true` or `"true"`.
  A step's `environment` (`fixture`, `live`, or `fixtures`/`live server`) names where it was proved,
  as the QA report and the step's ledger evidence carry it. A step's `unprovable` status says it needs what no playbook of the pass can give
  (`SymphonyElixir.QaVerification` then decides the pass from the other steps).
  A finding object (`step`, `viewport`, `expected`, `actual`, `evidence`) is rendered to the one
  line the QA report and the rework run read (`findings`); `finding_details` keeps, per finding and
  in the same order, that line with the finding's `step`, `viewport` and `evidence` as given, for
  the ledger's `finding.recorded` events (`SymphonyElixir.QaVerification`), and its `summary`,
  `expected` and `actual`, which the verdict's event keeps (`SymphonyElixir.TicketEvents.VerdictFacts`).

  Nothing the agent gave is accepted and then dropped: a field the tool does not name (on the
  verdict, a step or a finding), a step's `environment` that is not one of its words, a blank
  finding, an evidence or `blocked_by` entry that is not a string, a `scope` other than `none` and a
  `covered_by` that is not a ticket identifier are refused, and the refusal states the valid shape
  (`SymphonyElixir.Codex.DynamicTool`).
  """

  @tool_name "qa_verdict"

  @verdict_words %{
    "pass" => :pass,
    "passed" => :pass,
    "fail" => :fail,
    "failed" => :fail,
    "blocked" => :blocked,
    "block" => :blocked
  }

  @step_statuses %{
    "pass" => "pass",
    "passed" => "pass",
    "fail" => "fail",
    "failed" => "fail",
    "blocked" => "blocked",
    "block" => "blocked",
    "skipped" => "skipped",
    "skip" => "skipped",
    "unprovable" => "unprovable"
  }

  @environments %{
    "fixture" => "fixture",
    "fixtures" => "fixture",
    "committed fixtures" => "fixture",
    "live" => "live",
    "live server" => "live",
    "host" => "host",
    "host sandbox" => "host"
  }

  @identifier_pattern ~r/\A[A-Za-z][A-Za-z0-9]*-\d+\z/

  @typedoc """
  A finding's line with the step, viewport and evidence it named (nil and `[]` when none), and, for
  a finding given as an object, its `summary`, `expected` and `actual` as given.
  """
  @type finding_detail :: %{
          required(:line) => String.t(),
          required(:step) => String.t() | nil,
          required(:viewport) => String.t() | nil,
          required(:evidence) => [String.t()],
          optional(:summary) => String.t() | nil,
          optional(:expected) => String.t() | nil,
          optional(:actual) => String.t() | nil
        }

  @evidence_schema %{
    "type" => "array",
    "items" => %{"type" => "string"},
    "description" => "The paths the {{tool_family:ui_}} tools answered."
  }

  @finding_schema %{
    "type" => "object",
    "properties" => %{
      "summary" => %{"type" => "string", "description" => "The defect in one sentence."},
      "step" => %{"type" => "string", "description" => "The walkthrough step or check it was found on."},
      "viewport" => %{"type" => "string", "description" => "The window size it shows at, as the step it was found on names it in its `viewport`."},
      "expected" => %{"type" => "string", "description" => "What the ticket says should happen."},
      "actual" => %{"type" => "string", "description" => "What happened instead."},
      "evidence" => @evidence_schema
    }
  }

  @step_schema %{
    "type" => "object",
    "required" => ["name", "status"],
    "properties" => %{
      "name" => %{"type" => "string", "description" => "What you checked."},
      "status" => %{
        "type" => "string",
        "enum" => ["pass", "fail", "blocked", "skipped", "unprovable"],
        "description" => "unprovable: the step needs what no playbook of this pass can give (the prompt says when); the reason goes in details."
      },
      "details" => %{"type" => "string", "description" => "The command and the relevant output, or what you saw."},
      "evidence" => @evidence_schema,
      "environment" => %{
        "type" => "string",
        "enum" => ["fixture", "live", "host"],
        "description" =>
          "Where you proved the step: fixture (the app started on data committed in the repository), live (the project's own server) or host (the app in the pass's sandbox, when it has no such choice)."
      },
      "check" => %{"type" => "string", "description" => "Epic review: the id of the epic's check the step resolves, such as c1."},
      "gap" => %{"type" => "string", "description" => "Epic review: a short label for a failing step."},
      "blocked_by" => %{"type" => "array", "items" => %{"type" => "string"}, "description" => "Epic review: gap labels or sub-tickets it waits on."},
      "defect" => %{"type" => "string", "description" => "Epic review: a few words naming the defect a failing step rests on."}
    }
  }

  @tool_spec %{
    "name" => @tool_name,
    "description" =>
      "Record your QA verdict. Call it as your last act, once every step you could run has run, then end your turn. " <>
        "A verdict the tool refuses comes back with the reason: fix it and call the tool again. A later call replaces an earlier one.",
    "inputSchema" => %{
      "type" => "object",
      "additionalProperties" => false,
      "required" => ["verdict"],
      "properties" => %{
        "verdict" => %{"type" => "string", "enum" => ["pass", "fail", "blocked"]},
        "summary" => %{"type" => "string", "description" => "One or two sentences."},
        "steps" => %{"type" => "array", "items" => @step_schema, "description" => "Each step you checked, with its result."},
        "findings" => %{
          "type" => "array",
          "items" => @finding_schema,
          "description" => "Required for fail: one actionable defect per entry, with the step, the viewport, what you expected, what happened and the evidence."
        },
        "reason" => %{"type" => "string", "description" => "Required for blocked: why the change could not be tested."},
        "needs_person" => %{"type" => "boolean", "description" => "Only a person can hand over what the block needs (a secret, an account, a real device)."},
        "needs_dev_server" => %{"type" => "boolean", "description" => "The project's own server or database was not running for the pass."},
        "covered_by" => %{"type" => "string", "description" => "The identifier of an open ticket that already tracks the missing QA tool."},
        "scope" => %{"type" => "string", "enum" => ["none"], "description" => "none: a macOS pass with nothing to judge on screen."}
      }
    }
  }

  @spec tool_name() :: String.t()
  def tool_name, do: @tool_name

  @doc "The `qa_verdict` tool's spec, as the QA agent's tool list carries it."
  @spec tool_spec() :: map()
  def tool_spec, do: @tool_spec

  @doc "The tool's argument names."
  @spec tool_arguments() :: [String.t()]
  def tool_arguments, do: Map.keys(@tool_spec["inputSchema"]["properties"])

  @doc """
  The `qa_verdict` tool's call: reads `args` as a verdict and sends it to `sink`, the QA process
  (`{:qa_verdict, result}`), which takes the last one the session recorded. A verdict it cannot
  read comes back as the error, so the agent fixes it in the same turn. `opts[:open_items]` are the
  ids of the QA run's items still open (`SymphonyElixir.TicketItems.open_ids/2`): any verdict is
  refused while one is (`{:open_items, ids}`).
  """
  @spec record(map(), pid() | nil) :: {:ok, map()} | {:error, term()}
  def record(args, sink), do: record(args, sink, [])

  @spec record(map(), pid() | nil, keyword()) :: {:ok, map()} | {:error, term()}
  def record(args, sink, opts) when is_pid(sink) do
    with :ok <- answered_items(Keyword.get(opts, :open_items, [])), do: send_verdict(args, sink)
  end

  def record(_args, _sink, _opts), do: {:error, :qa_verdict_unavailable}

  defp answered_items([]), do: :ok
  defp answered_items(ids), do: {:error, {:invalid_qa_verdict, {:open_items, ids}}}

  defp send_verdict(args, sink) do
    case from_map(args) do
      {:ok, result} ->
        send(sink, {:qa_verdict, result})

        {:ok,
         %{
           "recorded" => true,
           "verdict" => Atom.to_string(result.verdict),
           "next" => "Symphony recorded the verdict. Stop every process you started, then end your turn."
         }}

      {:error, reason} ->
        {:error, {:invalid_qa_verdict, reason}}
    end
  end

  @doc "Reads a decoded verdict object into the QA agent's result."
  @spec from_map(term()) :: {:ok, map()} | {:error, term()}
  def from_map(decoded), do: read(decoded, :agent)

  @doc """
  Reads back a result `to_map/1` wrote, with the same reading `from_map/1` gives the agent's
  verdict, so a result that travelled (a stepped pass's end, from a host's runner to Symphony,
  `SymphonyElixir.RemoteRuns.SteppedQa`) comes back with every field it had. It also takes what
  only Symphony adds to the agent's verdict, which the tool refuses from the agent: a step's
  `needs` (a step Symphony marked unprovable, `SymphonyElixir.QaAgent.PlanCheck.verdict_step/1`),
  the design check's judgment (`design`) and the `inconclusive` verdict.
  """
  @spec from_record(term()) :: {:ok, map()} | {:error, term()}
  def from_record(decoded), do: read(decoded, :record)

  @doc """
  The QA agent's result (`from_map/1`'s, with what Symphony added to it) as the JSON object
  `from_record/1` reads back to the same result: the `qa_verdict` tool's arguments, plus a step's
  `needs` and the verdict's `design`.
  """
  @spec to_map(map()) :: map()
  def to_map(%{verdict: verdict} = result) do
    %{
      "verdict" => Atom.to_string(verdict),
      "summary" => Map.get(result, :summary, ""),
      "steps" => result |> Map.get(:steps, []) |> Enum.map(&string_keys/1),
      "findings" => result |> Map.get(:finding_details) |> findings_map(Map.get(result, :findings, []))
    }
    |> put_present("reason", Map.get(result, :reason))
    |> put_present("covered_by", Map.get(result, :covered_by))
    |> put_present("needs_person", Map.get(result, :needs_person))
    |> put_present("needs_dev_server", Map.get(result, :needs_dev_server))
    |> put_present("scope", if(Map.get(result, :scope) == :none, do: "none"))
    |> put_present("design", result |> Map.get(:design) |> design_map())
  end

  defp read(decoded, origin) when is_map(decoded) do
    with :ok <- known_fields(decoded, verdict_fields(origin), :unknown_field),
         {:ok, verdict} <- coerce_verdict(Map.get(decoded, "verdict"), origin),
         {:ok, steps} <- coerce_steps(Map.get(decoded, "steps"), origin),
         {:ok, details} <- coerce_findings(Map.get(decoded, "findings")),
         findings = Enum.map(details, & &1.line),
         reason = trimmed(Map.get(decoded, "reason")),
         :ok <- validate_verdict(verdict, steps, findings, reason),
         :ok <- validate_scope(Map.get(decoded, "scope")),
         :ok <- validate_covered_by(Map.get(decoded, "covered_by")),
         {:ok, design} <- coerce_design(Map.get(decoded, "design")) do
      {:ok,
       %{verdict: verdict, summary: trimmed(Map.get(decoded, "summary")) || "", steps: steps, findings: findings, finding_details: details}
       |> put_if(:reason, reason, reason)
       |> put_if(:needs_person, true, flag?(Map.get(decoded, "needs_person")))
       |> put_if(:needs_dev_server, true, flag?(Map.get(decoded, "needs_dev_server")))
       |> put_if(:scope, :none, scope_none?(Map.get(decoded, "scope")))
       |> put_covered_by(Map.get(decoded, "covered_by"))
       |> put_if(:design, design, design)}
    end
  end

  defp read(_decoded, _origin), do: {:error, :not_a_json_object}

  @doc """
  What was wrong with a verdict, in a sentence the agent can act on. A tool it tells the agent to
  call is named by its marker, which the tool's answer fills as the agent's harness calls it
  (`SymphonyElixir.ToolNames`).
  """
  @spec describe_error(term()) :: String.t()
  def describe_error(:empty_response), do: "the answer was empty."

  def describe_error({:open_items, ids}),
    do: "the run's items #{Enum.join(ids, ", ")} are still open. Read them with {{tool:ticket_items}}, answer each with {{tool:ticket_record}} `item.answered`, then record the verdict again."

  def describe_error(:no_verdict_object), do: "the answer had no verdict tool call and no JSON verdict object."
  def describe_error(:not_a_json_object), do: "the verdict must be a JSON object."
  def describe_error(:invalid_verdict), do: "`verdict` must be one of pass, fail or blocked."
  def describe_error(:invalid_steps), do: "each step must be an object with a non-empty `name` and a `status` of pass, fail, blocked, skipped or unprovable."
  def describe_error(:invalid_findings), do: "`findings` must be a list of findings."
  def describe_error(:invalid_finding), do: "each finding must be a sentence, or an object with a `summary` or the `actual` result."
  def describe_error(:missing_fail_findings), do: "a fail needs at least one finding or failing step."
  def describe_error(:missing_blocked_reason), do: "a blocked verdict needs a non-empty `reason`."
  def describe_error(:unknown_field), do: "the verdict names a field the tool does not take; use only the fields of the valid shape."
  def describe_error(:invalid_step_field), do: "a step names a field the tool does not take; a step takes name, status, details, evidence, environment, check, gap, blocked_by and defect."
  def describe_error(:invalid_finding_field), do: "a finding names a field the tool does not take; a finding takes summary, step, viewport, expected, actual and evidence."
  def describe_error(:invalid_step_environment), do: "a step's `environment` must be the word this pass's instructions give for its product, or `host`."
  def describe_error(:invalid_evidence), do: "`evidence` and `blocked_by` must be lists of strings."
  def describe_error(:invalid_scope), do: "`scope` must be none, or left out."
  def describe_error(:invalid_design), do: "`design` must be an object with a `status`, `checks` as a list of strings and `details` as a string."
  def describe_error(:invalid_covered_by), do: "`covered_by` must be a ticket identifier such as TP-12, or left out."
  def describe_error(reason), do: "#{inspect(reason)}."

  # What the agent may name, and what Symphony's own record of a result adds to it (`from_record/1`).
  defp verdict_fields(:agent), do: tool_arguments()
  defp verdict_fields(:record), do: ["design" | tool_arguments()]

  defp step_fields(:agent), do: Map.keys(@step_schema["properties"])
  defp step_fields(:record), do: ["needs" | step_fields(:agent)]

  defp coerce_verdict(verdict, origin) do
    case {Map.fetch(@verdict_words, word(verdict)), origin, word(verdict)} do
      {{:ok, verdict}, _origin, _word} -> {:ok, verdict}
      {:error, :record, "inconclusive"} -> {:ok, :inconclusive}
      _unknown -> {:error, :invalid_verdict}
    end
  end

  # The design check's judgment of a stepped pass (`SymphonyElixir.QaAgent.Steps`), as Symphony
  # recorded it; only `from_record/1` reads one.
  defp coerce_design(nil), do: {:ok, nil}

  defp coerce_design(%{"status" => status} = design) when is_binary(status) do
    checks = design |> Map.get("checks") |> List.wrap()

    if Enum.all?(checks, &is_binary/1) and string_fields?(design, ["details"]),
      do: {:ok, %{status: status, checks: checks, details: Map.get(design, "details")}},
      else: {:error, :invalid_design}
  end

  defp coerce_design(_design), do: {:error, :invalid_design}

  defp word(value) when is_binary(value), do: value |> String.trim() |> String.downcase()
  defp word(_value), do: nil

  defp coerce_steps(nil, _origin), do: {:ok, []}
  defp coerce_steps(step, origin) when is_map(step), do: coerce_steps([step], origin)

  defp coerce_steps(steps, origin) when is_list(steps) do
    with :ok <- each_known(steps, step_fields(origin), :invalid_step_field),
         :ok <- each_valid(steps, &valid_environment?/1, :invalid_step_environment),
         :ok <- each_valid(steps, &Enum.all?(~w(evidence blocked_by needs), fn key -> string_entries?(&1, key) end), :invalid_evidence),
         :ok <- each_valid(steps, &string_fields?(&1, ~w(details check gap defect)), :invalid_steps) do
      steps
      |> Enum.map(&coerce_step/1)
      |> collect(:invalid_steps)
    end
  end

  defp coerce_steps(_steps, _origin), do: {:error, :invalid_steps}

  defp coerce_step(%{"name" => name} = step) when is_binary(name) do
    with name when name != "" <- String.trim(name),
         {:ok, status} <- Map.fetch(@step_statuses, word(Map.get(step, "status"))) do
      coerced =
        %{name: name, status: status, details: trimmed(Map.get(step, "details")) || "", evidence: step |> Map.get("evidence") |> List.wrap() |> string_list()}
        |> put_environment(Map.get(step, "environment"))
        |> put_trimmed(:check, Map.get(step, "check"))
        |> put_trimmed(:gap, Map.get(step, "gap"))
        |> put_trimmed(:defect, Map.get(step, "defect"))
        |> put_needs(step)

      case step |> Map.get("blocked_by") |> List.wrap() |> string_list() do
        [] -> {:ok, coerced}
        blocked_by -> {:ok, Map.put(coerced, :blocked_by, blocked_by)}
      end
    else
      _invalid -> :error
    end
  end

  defp coerce_step(_step), do: :error

  # What a step Symphony marked unprovable needed, as it recorded it (only `from_record/1` reads it).
  defp put_needs(coerced, %{"needs" => needs}), do: Map.put(coerced, :needs, needs |> List.wrap() |> string_list())
  defp put_needs(coerced, _step), do: coerced

  # The environment a step was proved in, as a word the report and the ledger read (anything else
  # was refused).
  defp put_environment(step, environment) do
    case Map.fetch(@environments, word(environment)) do
      {:ok, environment} -> Map.put(step, :environment, environment)
      :error -> step
    end
  end

  defp coerce_findings(nil), do: {:ok, []}
  defp coerce_findings(finding) when is_map(finding) or is_binary(finding), do: coerce_findings([finding])

  defp coerce_findings(findings) when is_list(findings) do
    with :ok <- each_known(findings, Map.keys(@finding_schema["properties"]), :invalid_finding_field),
         :ok <- each_valid(findings, &string_entries?(&1, "evidence"), :invalid_evidence),
         :ok <- each_valid(findings, &string_fields?(&1, ~w(summary step viewport expected actual)), :invalid_finding) do
      findings
      |> Enum.map(&coerce_finding/1)
      |> collect(:invalid_finding)
    end
  end

  defp coerce_findings(_findings), do: {:error, :invalid_findings}

  defp coerce_finding(finding) when is_binary(finding) do
    case trimmed(finding) do
      nil -> :error
      line -> {:ok, %{line: line, step: nil, viewport: nil, evidence: []}}
    end
  end

  defp coerce_finding(finding) when is_map(finding) do
    summary = trimmed(Map.get(finding, "summary"))
    actual = trimmed(Map.get(finding, "actual"))

    if summary || actual do
      {:ok,
       %{
         line: finding_line(finding, summary, actual),
         step: trimmed(Map.get(finding, "step")),
         viewport: trimmed(Map.get(finding, "viewport")),
         evidence: evidence(finding),
         summary: summary,
         expected: trimmed(Map.get(finding, "expected")),
         actual: actual
       }}
    else
      :error
    end
  end

  defp coerce_finding(_finding), do: :error

  # One line per finding, for the report's `### Findings` and the rework run's prompt:
  # `Step 2 at 1400×900 px: The header still says Choose a model. Expected: the model's name.
  # Actual: "Choose a model". Evidence: <url>.`
  defp finding_line(finding, summary, actual) do
    location =
      case {trimmed(Map.get(finding, "step")), trimmed(Map.get(finding, "viewport"))} do
        {nil, nil} -> nil
        {step, nil} -> "#{step}:"
        {nil, viewport} -> "At #{viewport}:"
        {step, viewport} -> "#{step} at #{viewport}:"
      end

    [
      location,
      summary && sentence(summary),
      labelled("Expected", trimmed(Map.get(finding, "expected"))),
      labelled("Actual", actual),
      labelled("Evidence", finding |> evidence() |> join_list())
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(" ")
  end

  defp evidence(finding), do: finding |> Map.get("evidence") |> List.wrap() |> string_list()

  defp labelled(_label, nil), do: nil
  defp labelled(label, text), do: "#{label}: #{sentence(text)}"

  defp join_list([]), do: nil
  defp join_list(items), do: Enum.join(items, ", ")

  defp sentence(text), do: if(String.ends_with?(text, [".", "!", "?"]), do: text, else: text <> ".")

  defp collect(results, error) do
    Enum.reduce_while(results, {:ok, []}, fn
      {:ok, item}, {:ok, acc} -> {:cont, {:ok, [item | acc]}}
      :error, _acc -> {:halt, {:error, error}}
    end)
    |> case do
      {:ok, items} -> {:ok, Enum.reverse(items)}
      error -> error
    end
  end

  defp validate_verdict(:fail, steps, findings, _reason) do
    if findings != [] or Enum.any?(steps, &(&1.status == "fail")), do: :ok, else: {:error, :missing_fail_findings}
  end

  defp validate_verdict(:blocked, _steps, _findings, nil), do: {:error, :missing_blocked_reason}
  defp validate_verdict(_verdict, _steps, _findings, _reason), do: :ok

  # A map's fields the tool names; any other is refused rather than dropped.
  defp known_fields(map, fields, error) when is_map(map) do
    if Enum.all?(Map.keys(map), &(&1 in fields)), do: :ok, else: {:error, error}
  end

  defp known_fields(_value, _fields, _error), do: :ok

  defp each_known(items, fields, error), do: Enum.find_value(items, :ok, &(known_fields(&1, fields, error) != :ok && {:error, error}))

  defp each_valid(items, valid?, error), do: if(Enum.all?(items, &(not is_map(&1) or valid?.(&1))), do: :ok, else: {:error, error})

  defp valid_environment?(step) do
    case Map.get(step, "environment") do
      nil -> true
      environment -> Map.has_key?(@environments, word(environment))
    end
  end

  defp string_entries?(map, key) do
    case Map.get(map, key) do
      nil -> true
      values -> values |> List.wrap() |> Enum.all?(&is_binary/1)
    end
  end

  defp string_fields?(map, keys), do: Enum.all?(keys, &(Map.get(map, &1) == nil or is_binary(Map.get(map, &1))))

  defp validate_scope(scope) when scope in [nil, ""], do: :ok
  defp validate_scope(scope), do: if(scope_none?(scope), do: :ok, else: {:error, :invalid_scope})

  defp validate_covered_by(nil), do: :ok

  defp validate_covered_by(covered_by) when is_binary(covered_by) do
    case trimmed(covered_by) do
      nil -> :ok
      identifier -> if identifier =~ @identifier_pattern, do: :ok, else: {:error, :invalid_covered_by}
    end
  end

  defp validate_covered_by(_covered_by), do: {:error, :invalid_covered_by}

  defp flag?(true), do: true
  defp flag?(value), do: word(value) == "true"

  defp scope_none?(scope), do: word(scope) == "none"

  # The open ticket the agent says already tracks the missing QA tool (anything else was refused).
  defp put_covered_by(result, covered_by) when is_binary(covered_by) do
    case trimmed(covered_by) do
      nil -> result
      identifier -> Map.put(result, :covered_by, String.upcase(identifier))
    end
  end

  defp put_covered_by(result, _covered_by), do: result

  defp put_if(map, _key, _value, truthy) when truthy in [nil, false], do: map
  defp put_if(map, key, value, _truthy), do: Map.put(map, key, value)

  defp put_trimmed(map, key, value) do
    case trimmed(value) do
      nil -> map
      trimmed -> Map.put(map, key, trimmed)
    end
  end

  defp trimmed(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp trimmed(_value), do: nil

  defp string_list(values) when is_list(values), do: values |> Enum.map(&trimmed/1) |> Enum.reject(&is_nil/1)

  # A finding as the tool takes it: the object it was given as (its `summary` key set, possibly
  # nil), else its line; findings with no details are their lines.
  defp findings_map([_ | _] = details, _findings), do: Enum.map(details, &finding_map/1)
  defp findings_map(_details, findings), do: findings

  defp finding_map(%{summary: _summary} = detail) do
    detail
    |> Map.take([:summary, :step, :viewport, :expected, :actual, :evidence])
    |> Enum.reject(fn {_key, value} -> value in [nil, []] end)
    |> Map.new(fn {key, value} -> {Atom.to_string(key), value} end)
  end

  defp finding_map(%{line: line}), do: line

  defp design_map(%{status: status, checks: checks} = design), do: %{"status" => status, "checks" => checks, "details" => string_or_nil(Map.get(design, :details))}
  defp design_map(_design), do: nil

  defp string_or_nil(value) when is_binary(value), do: value
  defp string_or_nil(_value), do: nil

  defp string_keys(map), do: Map.new(map, fn {key, value} -> {Atom.to_string(key), value} end)

  defp put_present(map, _key, nil), do: map
  defp put_present(map, key, value), do: Map.put(map, key, value)
end
