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

  **Back to Symphony** (`result/1`, `run.finished`'s `qa.stepped`): the pass's result as JSON in the
  `qa_verdict` tool's own shape (`SymphonyElixir.QaAgent.Verdict.to_map/1`), which `read_result/1`
  reads with the verdict's own reader (`Verdict.from_record/1`), so the result comes back with every
  field a pass on the Mac has: the verdict and its steps, findings and their details, the design
  check's judgment and the steps Symphony marked unprovable; with the tokens the pass spent and the
  review's session; or why the pass could not end.
  """

  alias SymphonyElixir.Config.Schema.Phases.Step
  alias SymphonyElixir.{QaAgent, TicketJourney}
  alias SymphonyElixir.QaAgent.{StepPrompts, Verdict}

  # Every part of the QA prompt a step reads (`QaAgent.prompt_parts/3`).
  @prompt_parts [:intro, :issue, :conductor, :design, :servers, :qa_mode, :qa_mode_in_setting, :unprovable]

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
    do: %{"result" => Verdict.to_map(result), "tokens" => tokens_map(tokens), "session_id" => Map.get(run, :session_id)}

  def result({:error, reason, tokens}), do: %{"error" => inspect(reason, limit: 50, printable_limit: 2_000), "tokens" => tokens_map(tokens)}

  @doc """
  The pass `run.finished`'s `qa.stepped` reports (`result/1`), as `Steps.run/6` answers it, read
  with `Verdict.from_record/1`. A report it cannot read is an error naming why.
  """
  @spec read_result(term()) :: {:ok, map()} | {:error, term(), map()}
  def read_result(%{"result" => %{} = result} = reported) do
    tokens = read_tokens(reported["tokens"])

    case Verdict.from_record(result) do
      {:ok, read} -> {:ok, %{result: read, tokens: tokens, session_id: string(reported["session_id"])}}
      {:error, reason} -> {:error, {:host_qa_steps, "the pass's verdict could not be read: " <> Verdict.describe_error(reason)}, tokens}
    end
  end

  def read_result(%{"error" => error} = reported) when is_binary(error), do: {:error, {:host_qa_steps, error}, read_tokens(reported["tokens"])}
  def read_result(_reported), do: {:error, {:host_qa_steps, "the run reported no stepped pass"}, QaAgent.empty_tokens()}

  defp read_tokens(%{} = tokens) do
    for {key, value} <- QaAgent.empty_tokens(), into: %{}, do: {key, number(tokens[Atom.to_string(key)], value)}
  end

  defp read_tokens(_tokens), do: QaAgent.empty_tokens()

  defp number(value, _default) when is_integer(value) and value >= 0, do: value
  defp number(_value, default), do: default

  defp tokens_map(tokens), do: Map.new(tokens, fn {key, value} -> {to_string(key), value} end)

  defp string(value) when is_binary(value), do: value
  defp string(_value), do: nil
end
