defmodule SymphonyElixir.ControlClient do
  @moduledoc """
  Client for the Symphony daemon's operator controls: pause, resume, stop and
  PR dispatch. Talks to the HTTP control plane at
  `POST /api/v1/control/*` so the CLI does not need distributed Erlang. It also
  fetches the terminal dashboard frame (`GET /api/v1/state?format=terminal`)
  for `symphony dashboard`, and the state itself for `mix pr_watch.sweep`.

  Calls invoked from inside the daemon BEAM (e.g. tests, attached IEx)
  short-circuit to the in-process `SymphonyElixir.Orchestrator` GenServer
  unless `prefer_local?: false` is passed.
  """

  alias SymphonyElixir.{ControlToken, ControlUrl, Orchestrator}

  @default_url "http://127.0.0.1:4000"
  @url_env "SYMPHONY_CONTROL_URL"
  @token_env "SYMPHONY_CONTROL_TOKEN"
  @control_path "/api/v1/control/"
  @state_path "/api/v1/state"

  @type control_result :: {:ok, map()} | :unavailable | {:error, term()}

  @spec pause_dispatch(String.t() | nil, keyword()) :: control_result()
  def pause_dispatch(reason, opts \\ []) when is_binary(reason) or is_nil(reason) do
    invoke(:pause_dispatch, [reason], "pause", body_for_pause(reason), opts)
  end

  @spec resume_dispatch(keyword()) :: control_result()
  def resume_dispatch(opts \\ []) do
    invoke(:resume_dispatch, [], "resume", %{}, opts)
  end

  @spec stop_running(String.t(), keyword()) :: control_result()
  def stop_running(identifier, opts \\ []) when is_binary(identifier) do
    invoke(:stop_running, [identifier], "stop", %{issue_identifier: identifier}, opts)
  end

  @spec dispatch_pr(String.t(), keyword(), keyword()) :: control_result()
  def dispatch_pr(target, pr_opts \\ [], opts \\ [])
      when is_binary(target) and is_list(pr_opts) and is_list(opts) do
    invoke(:dispatch_pr, [target, pr_opts], "dispatch_pr", body_for_pr(target, pr_opts), opts)
  end

  @doc """
  Starts a report run on the period from `from` to `to` (`SymphonyElixir.Reports.start/2`) through
  the running Symphony, which answers at once with the run's id; the report itself is published
  once the run ends.
  """
  @spec start_report(DateTime.t(), DateTime.t(), keyword()) :: control_result()
  def start_report(%DateTime{} = from, %DateTime{} = to, opts \\ []) do
    if Keyword.get(opts, :prefer_local?, true) and local_orchestrator_alive?() do
      SymphonyElixir.Reports.start(%{from: from, to: to})
    else
      remote_post("report", %{from: DateTime.to_iso8601(from), to: DateTime.to_iso8601(to)}, opts)
    end
  end

  @doc """
  Asks the running Symphony for a session on host `host` (its name or id) for `person`, to run
  `command` (nil: an interactive one), for `time_limit_seconds` at most on a Linux host (nil: the usual
  limit): recorded as started and answered with how to reach it
  (`SymphonyElixir.Infrastructure.OperatorSession`). Always goes over HTTP.
  """
  @spec start_operator_session(String.t(), String.t() | nil, String.t(), pos_integer() | nil, keyword()) ::
          control_result()
  def start_operator_session(host, command, person, time_limit_seconds \\ nil, opts \\ []) do
    body = %{host: host, command: command, person: person, time_limit_seconds: time_limit_seconds}
    remote_post("infrastructure/hosts/ssh_sessions", body, opts)
  end

  @doc "Tells the running Symphony that SSH session `session_id` ended with `exit_status`. Always goes over HTTP."
  @spec finish_operator_session(String.t(), non_neg_integer(), keyword()) :: control_result()
  def finish_operator_session(session_id, exit_status, opts \\ []),
    do: remote_post(session_path(session_id, "end"), %{exit_status: exit_status}, opts)

  @doc "Gives a carried session's command the next of its input (`SymphonyElixirWeb.HostCommandController`). Always goes over HTTP."
  @spec put_host_command_input(String.t(), map(), keyword()) :: control_result()
  def put_host_command_input(session_id, input, opts \\ []), do: remote_post(session_path(session_id, "input"), input, opts)

  @doc "A carried session's output after piece `number`, and its command's end. Always goes over HTTP."
  @spec host_command_output(String.t(), non_neg_integer(), keyword()) :: control_result()
  def host_command_output(session_id, number, opts \\ []) do
    with {:ok, token} <- resolve_token(opts) do
      getter = Keyword.get(opts, :http_get, &get_host_command_output/2)
      answer = getter.(control_url(opts) <> @control_path <> session_path(session_id, "output") <> "?after=#{number}", token)
      control_result(answer)
    end
  end

  @doc "Says a carried session's CLI is still there. Always goes over HTTP."
  @spec keep_host_command_alive(String.t(), keyword()) :: control_result()
  def keep_host_command_alive(session_id, opts \\ []), do: remote_post(session_path(session_id, "keep_alive"), %{}, opts)

  defp session_path(session_id, part), do: "infrastructure/hosts/ssh_sessions/#{URI.encode(session_id, &URI.char_unreserved?/1)}/#{part}"

  @doc """
  Fetches the running Symphony's terminal dashboard, rendered for `columns`
  (the server's default width when nil). Always goes over HTTP.
  """
  @spec dashboard_frame(pos_integer() | nil, keyword()) :: {:ok, String.t()} | :unavailable | {:error, term()}
  def dashboard_frame(columns, opts \\ []) do
    with {:ok, token} <- resolve_token(opts) do
      query = URI.encode_query(Enum.reject([format: "terminal", columns: columns], &is_nil(elem(&1, 1))))
      url = control_url(opts) <> @state_path <> "?" <> query
      getter = Keyword.get(opts, :http_get, &default_get/2)

      case getter.(url, token) do
        {:ok, 200, frame} when is_binary(frame) -> {:ok, frame}
        {:ok, 503, _payload} -> :unavailable
        {:ok, status, payload} -> {:error, {:http_status, status, payload}}
        {:error, reason} -> {:error, {:connection_failed, reason}}
      end
    end
  end

  @doc """
  The running Symphony's state (`GET /api/v1/state`), decoded, with string keys. Always goes over
  HTTP.
  """
  @spec state(keyword()) :: {:ok, map()} | :unavailable | {:error, term()}
  def state(opts \\ []) do
    with {:ok, token} <- resolve_token(opts) do
      getter = Keyword.get(opts, :http_get, &default_get/2)

      case getter.(control_url(opts) <> @state_path, token) do
        {:ok, 200, payload} -> decode_state(payload)
        {:ok, 503, _payload} -> :unavailable
        {:ok, status, payload} -> {:error, {:http_status, status, payload}}
        {:error, reason} -> {:error, {:connection_failed, reason}}
      end
    end
  end

  defp decode_state(%{} = state), do: {:ok, state}

  defp decode_state(payload) when is_binary(payload) do
    case Jason.decode(payload) do
      {:ok, %{} = state} -> {:ok, state}
      _not_a_state -> {:error, {:invalid_state, payload}}
    end
  end

  defp decode_state(payload), do: {:error, {:invalid_state, payload}}

  @doc """
  The control plane URL the client talks to: `:control_url`, then
  `SYMPHONY_CONTROL_URL`, then the URL the running Symphony wrote.
  """
  @spec control_url(keyword()) :: String.t()
  def control_url(opts \\ []) do
    Keyword.get(opts, :control_url) ||
      System.get_env(@url_env) ||
      ControlUrl.read() ||
      @default_url
  end

  defp invoke(function, args, path_suffix, body, opts) do
    if Keyword.get(opts, :prefer_local?, true) and local_orchestrator_alive?() do
      apply(Orchestrator, function, args)
    else
      remote_post(path_suffix, body, opts)
    end
  end

  defp local_orchestrator_alive? do
    case Process.whereis(Orchestrator) do
      pid when is_pid(pid) -> Process.alive?(pid)
      _ -> false
    end
  end

  defp remote_post(path_suffix, body, opts) do
    with {:ok, token} <- resolve_token(opts) do
      url = control_url(opts) <> @control_path <> path_suffix
      poster = Keyword.get(opts, :http_post, &default_post/3)

      control_result(poster.(url, body, token))
    end
  end

  defp control_result({:ok, 200, payload}), do: {:ok, atomize_keys(payload)}
  defp control_result({:ok, 401, payload}), do: {:error, {:unauthorized, payload}}
  defp control_result({:ok, 422, payload}), do: {:error, {:invalid_request, payload}}
  defp control_result({:ok, 503, _payload}), do: :unavailable
  defp control_result({:ok, status, payload}), do: {:error, {:http_status, status, payload}}
  defp control_result({:error, reason}), do: {:error, {:connection_failed, reason}}

  defp resolve_token(opts) do
    case Keyword.get(opts, :control_token) ||
           System.get_env(@token_env) ||
           ControlToken.read() do
      nil -> {:error, :control_token_unavailable}
      token when is_binary(token) -> {:ok, token}
    end
  end

  defp body_for_pause(nil), do: %{}
  defp body_for_pause(reason) when is_binary(reason), do: %{reason: reason}

  defp body_for_pr(target, pr_opts) do
    base = %{target: target}

    case Keyword.get(pr_opts, :intent) do
      intent when is_binary(intent) ->
        case String.trim(intent) do
          "" -> base
          trimmed -> Map.put(base, :intent, trimmed)
        end

      _ ->
        base
    end
  end

  defp default_post(url, body, token) do
    {:ok, _started} = Application.ensure_all_started(:req)

    case Req.post(url,
           json: body,
           headers: [{"authorization", "Bearer " <> token}],
           connect_options: [timeout: 5_000],
           receive_timeout: 15_000
         ) do
      {:ok, %Req.Response{status: status, body: payload}} -> {:ok, status, payload}
      {:error, reason} -> {:error, reason}
    end
  end

  # The answer waits for output a few seconds; `SymphonyElixir.HostCommandStreams` asks again itself.
  defp get_host_command_output(url, token) do
    {:ok, _started} = Application.ensure_all_started(:req)
    headers = [{"authorization", "Bearer " <> token}]

    with {:ok, %Req.Response{status: status, body: payload}} <-
           Req.get(url, headers: headers, retry: false, connect_options: [timeout: 5_000], receive_timeout: 20_000),
         do: {:ok, status, payload}
  end

  # No retries: the dashboard polls again a second later anyway.
  defp default_get(url, token) do
    {:ok, _started} = Application.ensure_all_started(:req)

    case Req.get(url,
           headers: [{"authorization", "Bearer " <> token}],
           decode_body: false,
           retry: false,
           connect_options: [timeout: 2_000],
           receive_timeout: 5_000
         ) do
      {:ok, %Req.Response{status: status, body: payload}} -> {:ok, status, payload}
      {:error, reason} -> {:error, reason}
    end
  end

  # Convert response keys to atoms only when the atom already exists in the BEAM —
  # otherwise keep the binary key. Falls back to binary keys for anything we do
  # not recognise so a misconfigured SYMPHONY_CONTROL_URL pointing at an arbitrary
  # server cannot exhaust the atom table.
  defp atomize_keys(value) when is_map(value) do
    Map.new(value, fn
      {k, v} when is_binary(k) -> {to_known_atom(k), atomize_keys(v)}
      {k, v} -> {k, atomize_keys(v)}
    end)
  end

  defp atomize_keys(value) when is_list(value), do: Enum.map(value, &atomize_keys/1)
  defp atomize_keys(value), do: value

  defp to_known_atom(key) do
    String.to_existing_atom(key)
  rescue
    ArgumentError -> key
  end
end
