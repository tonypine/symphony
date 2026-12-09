defmodule SymphonyElixir.RemoteRuns.SteppedQa do
  @moduledoc """
  A stepped QA pass (`SymphonyElixir.QaAgent.Steps`) that runs on a host: what Symphony hands the
  runner at dispatch, and what the runner hands back when the run ends.

  **To the runner** (`pass/4`, the run spec's `qa.stepped`): the pass's job, its step list and its
  parent, as `Steps` takes them, with what only Symphony's record holds computed for it: each part
  of the QA prompt (`SymphonyElixir.QaAgent.prompt_parts/3`, written for a host) and the plan's
  design checks. The job is marked `on_host`, and each step whose prompt is Symphony's own for the
  Mac takes Symphony's own for a host (`SymphonyElixir.QaAgent.StepPrompts`, kind
  `<kind>_host`), which drives the app with the runner's `ui_*` tools. The runner runs the same
  release as Symphony, so the pass travels as Erlang terms (Base64), read back with `[:safe]`:
  Symphony writes it, and only the runner reads it.

  **Back to Symphony** (`result/1`, `run.finished`'s `qa.stepped`): the pass's result as JSON, which
  `read_result/1` reads with the fields it knows alone, since the sandbox wrote it: the verdict and
  its steps, findings, the design check's judgment, the steps Symphony marked unprovable, the
  tokens the pass spent and the review's session; or why the pass could not end.
  """

  alias SymphonyElixir.Config.Schema.Phases.Step
  alias SymphonyElixir.{QaAgent, TicketJourney}
  alias SymphonyElixir.QaAgent.StepPrompts

  # Every part of the QA prompt a step reads (`QaAgent.prompt_parts/3`).
  @prompt_parts [:intro, :issue, :conductor, :design, :servers, :qa_mode, :qa_mode_in_setting, :unprovable]
  @verdicts %{"pass" => :pass, "fail" => :fail, "blocked" => :blocked, "inconclusive" => :inconclusive}
  @step_fields ~w(name status details evidence check gap blocked_by defect environment needs)a
  @finding_fields ~w(line step viewport evidence summary expected actual)a
  @flags ~w(needs_person needs_dev_server)a

  @typedoc "What the runner walks: the job, the step list and the parent, as `Steps.run/6` takes them."
  @type pass :: %{job: QaAgent.job(), steps: [Step.t()], parent: map() | nil}

  @doc """
  The run spec's `qa.stepped` for `job`'s pass of `steps`, with `parent` (`QaAgent.parent/1`): see
  the moduledoc.
  """
  @spec pass(QaAgent.job(), [Step.t()], map() | nil) :: %{String.t() => String.t()}
  def pass(job, steps, parent) do
    host_job = Map.put(job, :on_host, true)

    job =
      Map.merge(host_job, %{
        prompt_parts: Map.new(@prompt_parts, &{&1, QaAgent.prompt_parts(host_job, parent, [&1])}),
        design_checks: TicketJourney.design_checks(job.issue)
      })

    kind = job.playbooks |> Enum.map(&Map.get(&1, :kind)) |> Kernel.--(["cli"]) |> List.first()
    pass = %{job: job, steps: Enum.map(steps, &host_step(&1, kind)), parent: parent}
    %{"pass" => pass |> :erlang.term_to_binary() |> Base.encode64()}
  end

  # A step that takes Symphony's own prompt for the Mac takes Symphony's own for a host, when there
  # is one; a prompt the repository wrote stays its own.
  defp host_step(%Step{id: id, prompt: prompt} = step, kind) when is_binary(kind) do
    with ^prompt when is_binary(prompt) <- StepPrompts.prompt(kind, id),
         host when is_binary(host) <- StepPrompts.prompt(kind <> "_host", id) do
      %Step{step | prompt: host}
    else
      _own -> step
    end
  end

  defp host_step(step, _kind), do: step

  @doc "The pass the spec's `qa.stepped` carries (`pass/3`), read on the runner."
  @spec read_pass(term()) :: {:ok, pass()} | {:error, String.t()}
  def read_pass(%{"pass" => encoded}) when is_binary(encoded) do
    with {:ok, binary} <- Base.decode64(encoded),
         %{job: %{}, steps: [_ | _], parent: _parent} = pass <- :erlang.binary_to_term(binary, [:safe]) do
      {:ok, pass}
    else
      _unread -> {:error, "The spec's stepped QA pass could not be read."}
    end
  rescue
    ArgumentError -> {:error, "The spec's stepped QA pass could not be read."}
  end

  def read_pass(_stepped), do: {:error, "The spec carries no stepped QA pass."}

  @doc """
  What the runner reports of a stepped pass that ended (`Steps.run/6`'s answer), as JSON: the
  result, the tokens and the review's session, or the error and the tokens.
  """
  @spec result({:ok, map()} | {:error, term(), map()}) :: map()
  def result({:ok, %{result: result, tokens: tokens} = run}),
    do: %{"result" => json(result), "tokens" => json(tokens), "session_id" => Map.get(run, :session_id)}

  def result({:error, reason, tokens}), do: %{"error" => inspect(reason, limit: 50, printable_limit: 2_000), "tokens" => json(tokens)}

  @doc """
  The pass `run.finished`'s `qa.stepped` reports (`result/1`), as `Steps.run/6` answers it, with
  the fields it knows alone. A report it cannot read is an error.
  """
  @spec read_result(term()) :: {:ok, map()} | {:error, term(), map()}
  def read_result(%{"result" => %{} = result} = reported) do
    tokens = read_tokens(reported["tokens"])

    case Map.fetch(@verdicts, result["verdict"]) do
      {:ok, verdict} ->
        {:ok, %{result: read_verdict(verdict, result), tokens: tokens, session_id: string(reported["session_id"])}}

      :error ->
        {:error, {:host_qa_steps, "the pass's verdict #{inspect(result["verdict"])} is not one Symphony knows"}, tokens}
    end
  end

  def read_result(%{"error" => error} = reported) when is_binary(error), do: {:error, {:host_qa_steps, error}, read_tokens(reported["tokens"])}
  def read_result(_reported), do: {:error, {:host_qa_steps, "the run reported no stepped pass"}, QaAgent.empty_tokens()}

  defp read_verdict(verdict, result) do
    %{
      verdict: verdict,
      summary: string(result["summary"]) || "",
      steps: result |> Map.get("steps") |> list() |> Enum.map(&fields(&1, @step_fields)) |> Enum.filter(&(is_binary(&1[:name]) and is_binary(&1[:status]))),
      findings: result |> Map.get("findings") |> list() |> Enum.filter(&is_binary/1),
      finding_details: result |> Map.get("finding_details") |> list() |> Enum.map(&fields(&1, @finding_fields)) |> Enum.filter(&is_binary(&1[:line]))
    }
    |> put_string(:reason, result["reason"])
    |> put_string(:covered_by, result["covered_by"])
    |> Map.merge(Map.new(for flag <- @flags, result[Atom.to_string(flag)] == true, do: {flag, true}))
    |> then(&if(result["scope"] == "none", do: Map.put(&1, :scope, :none), else: &1))
    |> put_design(result["design"])
  end

  defp put_design(result, %{"status" => status} = design) when is_binary(status) do
    checks = design |> Map.get("checks") |> list() |> Enum.filter(&is_binary/1)
    Map.put(result, :design, %{status: status, checks: checks, details: string(design["details"])})
  end

  defp put_design(result, _design), do: result

  # A step or finding with the fields it may have, by their own names: a string, or a list of strings.
  defp fields(%{} = map, known) do
    for field <- known, value = map[Atom.to_string(field)], readable?(value), into: %{}, do: {field, value}
  end

  defp fields(_other, _known), do: %{}

  defp readable?(value) when is_binary(value), do: true
  defp readable?(value) when is_list(value), do: Enum.all?(value, &is_binary/1)
  defp readable?(_value), do: false

  defp read_tokens(%{} = tokens) do
    for {key, value} <- QaAgent.empty_tokens(), into: %{}, do: {key, number(tokens[Atom.to_string(key)], value)}
  end

  defp read_tokens(_tokens), do: QaAgent.empty_tokens()

  defp number(value, _default) when is_integer(value) and value >= 0, do: value
  defp number(_value, default), do: default

  defp put_string(map, key, value) when is_binary(value), do: Map.put(map, key, value)
  defp put_string(map, _key, _value), do: map

  defp string(value) when is_binary(value), do: value
  defp string(_value), do: nil

  defp list(value) when is_list(value), do: value
  defp list(_value), do: []

  # A term as JSON takes it: atoms as strings, a tuple as its inspected text.
  defp json(%DateTime{} = at), do: DateTime.to_iso8601(at)
  defp json(%_struct{} = struct), do: inspect(struct)
  defp json(%{} = map), do: Map.new(map, fn {key, value} -> {json_key(key), json(value)} end)
  defp json(list) when is_list(list), do: Enum.map(list, &json/1)
  defp json(value) when is_tuple(value), do: inspect(value)
  defp json(value), do: value

  defp json_key(key) when is_atom(key) or is_binary(key), do: key
  defp json_key(key), do: inspect(key)
end
