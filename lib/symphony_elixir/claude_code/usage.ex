defmodule SymphonyElixir.ClaudeCode.Usage do
  @moduledoc """
  Anthropic plan usage windows, read from the Claude Code CLI without a model turn (TP-1734).

  ## The source

  Claude Code's own `/usage` screen draws its plan windows from the CLI's structured usage data,
  which the CLI also serves on its SDK control protocol: a `control_request` with subtype
  `get_usage` sent to `claude -p --input-format stream-json --output-format stream-json --verbose`
  is answered by a `control_response` carrying `rate_limits`, with `five_hour`, `seven_day`,
  `seven_day_opus` and `seven_day_sonnet`. With `skip_behaviors: true` the CLI skips its scan of
  local transcripts, which only the dialog's breakdown needs. Without a plan login (an API key,
  Bedrock, Vertex, or no login at all) it answers `rate_limits_available: false` and
  `rate_limits: null`.

  Behind it the CLI calls `GET /api/oauth/usage` on Anthropic's API with its claude.ai OAuth token.

  ## Where the answer's shape comes from

  The shape is read from the control schema bundled in the installed Claude Code 2.1.334 (the zod
  schema of the `get_usage` control request's answer, inside the CLI's single binary): its
  `rate_limits` object lists `five_hour`, `seven_day`, `seven_day_oauth_apps`, `seven_day_opus`
  and `seven_day_sonnet`, each optional and nullable, and each window is
  `{utilization: number | null, resets_at: string | null}`, described there as "Percentage of the
  window used, 0-100." and "ISO 8601 timestamp when the window resets.". The request itself is
  described as "Experimental — the response shape may change."

  Both examples the tests read were captured live from Claude Code 2.1.334 on 2026-12-02: the
  signed-out answer in the agent sandbox, which has no plan login, and the signed-in one
  (`signed_in.jsonl`) by the operator on the host, on a Max plan, from the same request with
  `skip_behaviors: true`, with the model's name replaced by placeholders. It confirms the schema:
  `utilization` 61 beside `utilization_precise` 60.2 is a percentage, and `resets_at` is ISO 8601
  with an offset. Windows the plan does not have come as `null` and are left out: that answer
  holds `seven_day` alone. The tests' four-window answer is derived from it, not captured, and
  the lines before the answer in that file (a session hook, a line that isn't JSON, another
  request's answer) were added to test the skipping of other output. `parse/1` still trusts the
  scale only inside its documented range: a `utilization` outside 0 to 100 leaves its window out,
  and an answer left with no window is an error, never a reading on a wrong scale.

  The captured answer also holds a `limits` list beside the named windows (`weekly_all`, and
  `weekly_scoped` with a `scope.model`). A per-model weekly limit is only there: that answer gave
  `weekly_scoped` at 71% while `seven_day` read 61%, and `seven_day_opus` and `seven_day_sonnet`
  were `null`. So the read also takes each `weekly_scoped` entry (TP-1735), as the window
  `seven_day_<family>` of its model's family (`claude-opus-4-5` fills `seven_day_opus`), with its
  `percent` (the same 0-100 scale) and `resets_at`; when a named window of that family is there
  too, the higher utilization is kept. `weekly_all` is `seven_day` and is not read twice. A
  `seven_day_<family>` window holds only that family's runs at the reserve
  (`SymphonyElixir.UsageLimit.scope_for_window/1`).

  ## Why this way

  - The control request is the CLI's published SDK surface (the subtype is part of its control
    schema, not marked internal; its answer is marked experimental, so `parse/1` reads it
    defensively and an answer it can't read is an error, never a guess). The HTTP endpoint behind
    it is undocumented and needs the OAuth token from the CLI's login, which Symphony's engine does
    not hold: a harness signs in with its own login files (`SymphonyElixir.AgentEnv`). Running the
    CLI with the agent environment reads with exactly the login the Claude runs use, and the CLI
    refreshes the token itself.
  - It costs no tokens: the request answers before any prompt, so no model turn runs. Both
    captured reads reported `total_cost_usd: 0` and empty `model_usage`, and the CLI sent no
    assistant or result message. The fallback the ticket allowed, a one-turn `claude -p` probe
    returning the turn's `rate_limit_event`, would spend a model turn per read; it is not needed.
  - A read costs one CLI start (about a second, most of it the CLI's own startup and session
    hooks) and one call to Anthropic's usage endpoint. The process runs in the system temp
    directory, never in a repository, and is closed as soon as the answer arrives.

  ## The result

  `read/1` returns the windows in the shape `SymphonyElixir.OpencodeGo.Usage.read/1` returns, which
  `SymphonyElixir.UsageLimit.remember_windows/3` and `headroom_crossings/4` take: a map of window
  name to `%{status:, utilization:, resets_at:}`, `utilization` from 0 to 1 and `status` `allowed`,
  or `rejected` once the window is used up. A window the answer lacks, holds as `null`, or holds
  with a utilization outside 0 to 100 or a `resets_at` that is not ISO 8601, is left out; an answer with no readable window is
  `{:error, :invalid_body}`, and one without a plan login `{:error, :rate_limits_unavailable}`.

  In QA mode no Claude process is started: the read is answered locally
  (`default_request/1`). Tests swap the outside call with the `:claude_code_usage_request` app env
  or the `:request_fun` option, a `(command, request, opts) -> {:ok, answer} | {:error, reason}` function given the CLI
  command, the control request and the read's options, answering the control response's
  `response` map. `request/3` is the real call; a crash while it runs the CLI comes back as an
  error tuple, never as an exit of the caller.
  """

  alias SymphonyElixir.{AgentEnv, OpenRouter}

  @command "claude"
  @args ["-p", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose"]
  @timeout_ms 30_000
  @window_names ["five_hour", "seven_day", "seven_day_opus", "seven_day_sonnet"]

  @type window :: %{status: String.t(), utilization: float(), resets_at: DateTime.t()}
  @type windows :: %{optional(String.t()) => window()}
  @type request_fun :: (String.t(), map(), keyword() -> {:ok, map()} | {:error, term()})

  @doc "The provider whose usage this reads."
  @spec provider() :: String.t()
  def provider, do: "anthropic"

  @doc "The control request that asks the CLI for its usage data."
  @spec control_request(String.t()) :: map()
  def control_request(request_id) do
    %{"type" => "control_request", "request_id" => request_id, "request" => %{"subtype" => "get_usage", "skip_behaviors" => true}}
  end

  @doc """
  Reads Anthropic's plan usage windows. Options: `:command` (default `claude`), `:request_fun`,
  `:timeout_ms` (default 30 seconds).
  """
  @spec read(keyword()) :: {:ok, windows()} | {:error, term()}
  def read(opts \\ []) do
    request_fun = Keyword.get(opts, :request_fun) || Application.get_env(:symphony_elixir, :claude_code_usage_request) || default_request(System.get_env())
    request_id = "symphony-usage-" <> Integer.to_string(System.unique_integer([:positive]))

    case safe_request(request_fun, Keyword.get(opts, :command, @command), control_request(request_id), opts) do
      {:ok, answer} -> parse(answer)
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  A stand-in for the CLI call that never starts a process and answers as a CLI with no plan login
  does. The test config sets it, so the app's boot read never starts the real CLI: `mix test`
  boots the app before the test helper runs.
  """
  @spec signed_out_request(String.t(), map(), keyword()) :: {:ok, map()}
  def signed_out_request(_command, _request, _opts), do: {:ok, %{"rate_limits_available" => false, "rate_limits" => nil}}

  @doc """
  The outside call a read makes with no other set: in QA mode
  (`SymphonyElixir.OpenRouter.qa_base_url/1`) a local answer
  (`SymphonyElixir.OpenRouter.Stub.claude_code_usage/1`), so QA never starts a Claude process or
  calls Anthropic; else `request/3`, the CLI.
  """
  @spec default_request(%{optional(String.t()) => String.t()}) :: request_fun()
  def default_request(env) do
    case OpenRouter.qa_base_url(env) do
      nil -> &__MODULE__.request/3
      _qa -> fn _command, _request, _opts -> {:ok, OpenRouter.Stub.claude_code_usage(DateTime.utc_now())} end
    end
  end

  @doc """
  Runs the CLI, sends it the control request and answers the matching control response's
  `response` map. The CLI runs with the agent environment, in the system temp directory, and is
  closed once it answers: its port belongs to a task that ends with the answer.
  """
  @spec request(String.t(), map(), keyword()) :: {:ok, map()} | {:error, term()}
  def request(command, %{"request_id" => request_id} = control_request, opts) do
    case System.find_executable(command) do
      nil ->
        {:error, {:command_not_found, command}}

      executable ->
        timeout_ms = Keyword.get(opts, :timeout_ms, @timeout_ms)
        # The port belongs to a task, so it closes when the task ends and no late output of the
        # CLI ever reaches the caller's mailbox.
        task = Task.async(fn -> guarded_run(executable, control_request, request_id, timeout_ms) end)
        Task.await(task, :infinity)
    end
  end

  @doc "The windows in a `get_usage` answer (decoded or as JSON text)."
  @spec parse(term()) :: {:ok, windows()} | {:error, :invalid_body | :rate_limits_unavailable}
  def parse(body) when is_binary(body) do
    case Jason.decode(body) do
      {:ok, decoded} -> parse(decoded)
      {:error, _reason} -> {:error, :invalid_body}
    end
  end

  def parse(%{"rate_limits" => %{} = rate_limits}) do
    named = for name <- @window_names, window = window(Map.get(rate_limits, name)), into: %{}, do: {name, window}
    windows = rate_limits |> Map.get("limits") |> scoped_windows() |> Enum.reduce(named, &put_higher/2)
    if windows == %{}, do: {:error, :invalid_body}, else: {:ok, windows}
  end

  def parse(%{"rate_limits_available" => false}), do: {:error, :rate_limits_unavailable}
  def parse(_body), do: {:error, :invalid_body}

  @doc "A short reason for a failed read, for the log."
  @spec format_reason(term()) :: String.t()
  def format_reason(:rate_limits_unavailable), do: "Claude Code is not signed in to a Claude plan"
  def format_reason(:invalid_body), do: "unexpected usage answer"
  def format_reason(:timeout), do: "Claude Code did not answer in time"
  def format_reason({:command_not_found, command}), do: "#{command} was not found"
  def format_reason({:exit_status, status}), do: "Claude Code exited with status #{status} before answering"
  def format_reason({:control_error, message}), do: "Claude Code refused the usage request: #{message}"
  def format_reason(%{__exception__: true} = exception), do: Exception.message(exception)
  def format_reason(reason), do: inspect(reason)

  # The task is linked to the caller: a crash inside it is answered as an error, so it never takes
  # the caller down.
  defp guarded_run(executable, control_request, request_id, timeout_ms) do
    run(executable, control_request, request_id, timeout_ms)
  catch
    kind, reason -> {:error, Exception.normalize(kind, reason, __STACKTRACE__)}
  end

  defp run(executable, control_request, request_id, timeout_ms) do
    port = Port.open({:spawn_executable, executable}, [:binary, :exit_status, args: @args, cd: System.tmp_dir!(), env: AgentEnv.build()])
    Port.command(port, Jason.encode!(control_request) <> "\n")
    await_answer(port, request_id, "", System.monotonic_time(:millisecond) + timeout_ms)
  end

  defp await_answer(port, request_id, buffer, deadline) do
    receive do
      {^port, {:data, data}} ->
        {lines, rest} = split_lines(buffer <> data)

        case Enum.find_value(lines, &answer(&1, request_id)) do
          nil -> await_answer(port, request_id, rest, deadline)
          result -> result
        end

      {^port, {:exit_status, status}} ->
        {:error, {:exit_status, status}}
    after
      max(deadline - System.monotonic_time(:millisecond), 0) -> {:error, :timeout}
    end
  end

  defp split_lines(text) do
    [rest | lines] = text |> String.split("\n") |> Enum.reverse()
    {Enum.reverse(lines), rest}
  end

  # Other lines (session hooks, system messages, text that isn't JSON) are not the answer.
  defp answer(line, request_id) do
    case Jason.decode(line) do
      {:ok, %{"type" => "control_response", "response" => %{"request_id" => ^request_id} = response}} -> control_result(response)
      _other -> nil
    end
  end

  defp control_result(%{"subtype" => "success", "response" => %{} = answer}), do: {:ok, answer}
  defp control_result(%{"subtype" => "error", "error" => message}) when is_binary(message), do: {:error, {:control_error, message}}
  defp control_result(_response), do: {:error, :invalid_body}

  # The schema gives utilization as a percentage, 0 to 100: a value outside it means the scale is
  # not the one documented, so the window is not read.
  defp window(%{"utilization" => utilization, "resets_at" => resets_at})
       when is_number(utilization) and utilization >= 0 and utilization <= 100 and is_binary(resets_at) do
    case DateTime.from_iso8601(resets_at) do
      {:ok, resets_at, _offset} ->
        %{status: status(utilization), utilization: utilization / 100, resets_at: resets_at}

      {:error, _reason} ->
        nil
    end
  end

  defp window(_window), do: nil

  # A per-model weekly limit (`kind: weekly_scoped` with a `scope.model`) as the window of its
  # model's family, `seven_day_<family>`: the family is the model id's first word after `claude-`
  # (`claude-opus-4-5` is `opus`). `percent` has the same 0-100 scale as a named window's
  # `utilization`. An entry whose model names no family, or whose values can't be read, is left out.
  defp scoped_windows(limits) when is_list(limits) do
    for %{"kind" => "weekly_scoped", "scope" => %{"model" => %{"id" => model_id}}, "percent" => percent, "resets_at" => resets_at} <- limits,
        family = model_family(model_id),
        window = window(%{"utilization" => percent, "resets_at" => resets_at}),
        do: {"seven_day_" <> family, window}
  end

  defp scoped_windows(_limits), do: []

  defp model_family(model_id) when is_binary(model_id) do
    case Regex.run(~r/^(?:claude-)?([a-z]+)(?:-|$)/, String.downcase(model_id)) do
      [_match, family] when family != "claude" -> family
      _none -> nil
    end
  end

  defp model_family(_model_id), do: nil

  # A family named by both a window and a scoped limit keeps the higher utilization.
  defp put_higher({name, window}, windows) do
    Map.update(windows, name, window, fn named -> if window.utilization > named.utilization, do: window, else: named end)
  end

  # The answer gives no status: a window is spent once it reaches 100%.
  defp status(utilization) when utilization == 100, do: "rejected"
  defp status(_utilization), do: "allowed"

  defp safe_request(request_fun, command, control_request, opts) do
    request_fun.(command, control_request, opts)
  rescue
    exception -> {:error, exception}
  catch
    :exit, reason -> {:error, {:exit, reason}}
  end
end
