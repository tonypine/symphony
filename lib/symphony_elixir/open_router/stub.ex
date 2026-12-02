defmodule SymphonyElixir.OpenRouter.Stub do
  @moduledoc """
  A stand-in for the OpenRouter API, so QA tests OpenRouter flows without a real, paid key.

  It listens on `127.0.0.1` only and answers with canned data:

  - `GET /api/v1/key`: the key `sk-or-v1-symphony-qa-stub` is valid (a label and credit),
    any other key or none gets a 401, as OpenRouter answers an unknown key;
  - `GET /api/v1/models`: three models, one with tools and reasoning, one with tools and no
    reasoning, and one without tools;
  - `GET /api/opencode-go/v1/models`: OpenCode Go's models list, which the macOS app's Test
    connection on OpenCode Go's provider page reads; the same valid key gets two models, any
    other key or none a 401, so QA tests that key with no real one either;
  - `GET /api/opencode-go/v1/usage`: OpenCode Go's usage meters in its usage API's shape
    (`opencode_go_usage/1`), which Symphony reads in QA mode (`SymphonyElixir.OpencodeGo.Usage`):
    with the same valid key, the 5 hours at 30 %, the week at 92 % (above the reserve the QA seed
    sets for OpenCode Go) and the month at 55 %, each resetting ahead of the request; any other key
    or none a 401;
  - Anthropic's plan usage (`claude_code_usage/1`) is not served over HTTP: Symphony reads it
    from the Claude Code CLI, and in QA mode answers that read with it instead
    (`SymphonyElixir.ClaudeCode.Usage.default_request/1`);
  - `POST /api/v1/messages` (and `/messages/count_tokens`): with the valid key, a canned
    Anthropic Messages answer that names the model it was asked for, as JSON or as an SSE stream
    when the request asks for one. That is enough to show a `claude` run's env and model id
    reach OpenRouter.

  Each request is logged (method, path, model, whether the key was accepted), never the key.
  The QA driver starts one for each macOS app pass (`SymphonyElixir.QaDriver`), and
  `symphony openrouter-stub` runs one for the `cli` playbook. Symphony and the macOS app use it
  only in QA mode (see `SymphonyElixir.OpenRouter.base_url/1`).
  """

  @behaviour Plug

  import Plug.Conn

  require Logger

  @valid_key "sk-or-v1-symphony-qa-stub"
  @body_limit 8_000_000

  @key_info %{
    "label" => "Symphony QA stub",
    "usage" => 1.25,
    "limit" => 10.0,
    "limit_remaining" => 8.75,
    "is_free_tier" => false
  }

  @models [
    %{
      "id" => "symphony-qa/reasoning-tools",
      "name" => "QA Stub: Reasoning and tools",
      "context_length" => 200_000,
      "supported_parameters" => ["max_tokens", "temperature", "tools", "tool_choice", "reasoning", "include_reasoning"]
    },
    %{
      "id" => "symphony-qa/tools-only",
      "name" => "QA Stub: Tools, no reasoning",
      "context_length" => 128_000,
      "supported_parameters" => ["max_tokens", "temperature", "tools", "tool_choice"]
    },
    %{
      "id" => "symphony-qa/no-tools",
      "name" => "QA Stub: No tools",
      "context_length" => 32_000,
      "supported_parameters" => ["max_tokens", "temperature"]
    }
  ]

  @opencode_go_models [
    %{"id" => "kimi-k3", "object" => "model", "owned_by" => "opencode-go"},
    %{"id" => "symphony-qa-go", "object" => "model", "owned_by" => "opencode-go"}
  ]

  @type log :: (String.t() -> any())

  @doc "The one key the stub accepts. It is not a secret."
  @spec valid_key() :: String.t()
  def valid_key, do: @valid_key

  @doc "The models `GET /api/v1/models` lists, in OpenRouter's format."
  @spec models() :: [map()]
  def models, do: @models

  @doc "The models `GET /api/opencode-go/v1/models` lists, in OpenCode Go's (OpenAI's) format."
  @spec opencode_go_models() :: [map()]
  def opencode_go_models, do: @opencode_go_models

  @doc """
  OpenCode Go's usage at `now`, as its usage API answers it: `rolling` (5 hours) at 30 %
  resetting in 2 hours, `weekly` at 92 % resetting in 3 days, `monthly` at 55 % resetting in 20
  days, all `ok`, each reset on the minute.
  """
  @spec opencode_go_usage(DateTime.t()) :: map()
  def opencode_go_usage(%DateTime{} = now) do
    now = %{DateTime.truncate(now, :second) | second: 0}

    meter = fn percent, seconds ->
      %{"status" => "ok", "percent" => percent, "resetsAt" => now |> DateTime.add(seconds) |> DateTime.to_iso8601()}
    end

    %{
      "usage" => %{
        "rolling" => meter.(30, 2 * 3600),
        "weekly" => meter.(92, 3 * 86_400),
        "monthly" => meter.(55, 20 * 86_400)
      }
    }
  end

  @doc """
  Anthropic's plan usage at `now`, as the Claude Code CLI answers its `get_usage` control request
  (the `response` map `SymphonyElixir.ClaudeCode.Usage.parse/1` reads), which Symphony answers
  itself in QA mode instead of starting the CLI: the 5 hours at 30 % resetting in 2 hours, the
  week at 61 % resetting in 5 days, as the live capture's plan, each reset on the minute.
  """
  @spec claude_code_usage(DateTime.t()) :: map()
  def claude_code_usage(%DateTime{} = now) do
    now = %{DateTime.truncate(now, :second) | second: 0}
    window = fn utilization, seconds -> %{"utilization" => utilization, "resets_at" => now |> DateTime.add(seconds) |> DateTime.to_iso8601()} end

    %{
      "rate_limits_available" => true,
      "rate_limits" => %{
        "five_hour" => window.(30, 2 * 3600),
        "seven_day" => window.(61, 5 * 86_400),
        "seven_day_opus" => nil,
        "seven_day_sonnet" => nil
      }
    }
  end

  @doc "The base URL to export as `SYMPHONY_QA_OPENROUTER_URL` for a stub on `port`."
  @spec url(:inet.port_number()) :: String.t()
  def url(port), do: "http://127.0.0.1:#{port}/api"

  @doc """
  Starts a stub linked to the caller and returns its port. Options: `:port` (default `0`, any
  free port) and `:log` (a function given each request line, default `Logger.info/1`). A port
  that is already taken returns `{:error, :eaddrinuse}`.
  """
  @spec start_link(keyword()) :: {:ok, pid(), :inet.port_number()} | {:error, term()}
  def start_link(opts \\ []) do
    log = Keyword.get(opts, :log, &default_log/1)

    bandit_opts = [
      plug: {__MODULE__, log: log},
      ip: {127, 0, 0, 1},
      port: Keyword.get(opts, :port, 0),
      startup_log: false,
      http_2_options: [enabled: false],
      thousand_island_options: [num_acceptors: 2]
    ]

    with {:ok, pid} <- start_bandit(bandit_opts),
         {:ok, {_ip, port}} <- ThousandIsland.listener_info(pid) do
      {:ok, pid, port}
    end
  end

  # A listener that can't bind stops Bandit's supervisor while it starts, and through the link
  # that exit would kill the caller before the error came back. Trapping exits for the start
  # turns it into `{:error, reason}`; `proc_lib` consumes the exit message.
  defp start_bandit(bandit_opts) do
    trap_exit? = Process.flag(:trap_exit, true)

    try do
      case Bandit.start_link(bandit_opts) do
        {:error, {:shutdown, {:failed_to_start_child, :listener, reason}}} -> {:error, reason}
        result -> result
      end
    after
      Process.flag(:trap_exit, trap_exit?)
    end
  end

  @doc "Stops a stub `start_link/1` started."
  @spec stop(pid()) :: :ok
  def stop(pid) do
    ThousandIsland.stop(pid)
  catch
    :exit, _reason -> :ok
  end

  # Plug's `opts` type has no function, so the logger stays inside the keyword list.
  @impl Plug
  def init(opts), do: [log: Keyword.fetch!(opts, :log)]

  @impl Plug
  def call(conn, opts) do
    log = Keyword.fetch!(opts, :log)
    accepted? = valid_key?(conn)
    {conn, status, model} = route(conn, conn.method, conn.path_info, accepted?)
    model_note = if model, do: " model=#{model}", else: ""
    # Log before the response goes out, so a caller that has the response has the log line too.
    log.("OpenRouter stub: #{conn.method} #{conn.request_path}#{model_note} key=#{if accepted?, do: "accepted", else: "rejected"} status=#{status}")
    send_resp(conn)
  end

  defp route(conn, "GET", ["api", "v1", "key"], true), do: {json(conn, 200, %{"data" => @key_info}), 200, nil}
  defp route(conn, "GET", ["api", "v1", "key"], false), do: unauthorized(conn)
  defp route(conn, "GET", ["api", "v1", "models"], _accepted?), do: {json(conn, 200, %{"data" => @models}), 200, nil}

  defp route(conn, "GET", ["api", "opencode-go", "v1", "models"], true),
    do: {json(conn, 200, %{"object" => "list", "data" => @opencode_go_models}), 200, nil}

  defp route(conn, "GET", ["api", "opencode-go", "v1", "models"], false), do: unauthorized(conn)

  defp route(conn, "GET", ["api", "opencode-go", "v1", "usage"], true),
    do: {json(conn, 200, opencode_go_usage(DateTime.utc_now())), 200, nil}

  defp route(conn, "GET", ["api", "opencode-go", "v1", "usage"], false), do: unauthorized(conn)
  defp route(conn, "POST", ["api", "v1", "messages" | _rest], false), do: unauthorized(conn)

  defp route(conn, "POST", ["api", "v1", "messages" | rest], true) do
    case read_json(conn) do
      {:ok, conn, request} -> answer_messages(conn, rest, request)
      {:error, conn} -> {json(conn, 400, error_body(400, "The request body is not a JSON object.")), 400, nil}
    end
  end

  defp route(conn, _method, _path, _accepted?), do: {json(conn, 404, error_body(404, "Not found in the OpenRouter QA stub.")), 404, nil}

  defp answer_messages(conn, ["count_tokens"], request), do: {json(conn, 200, %{"input_tokens" => 1}), 200, model(request)}

  defp answer_messages(conn, [], request) do
    model = model(request)
    text = "The OpenRouter QA stub answered for model #{model}."

    conn =
      if request["stream"] == true do
        conn
        |> put_resp_content_type("text/event-stream")
        |> resp(200, stream_body(model, text))
      else
        json(conn, 200, message(model, text))
      end

    {conn, 200, model}
  end

  defp answer_messages(conn, _rest, _request), do: {json(conn, 404, error_body(404, "Not found in the OpenRouter QA stub.")), 404, nil}

  defp model(%{"model" => model}) when is_binary(model), do: model
  defp model(_request), do: "unknown"

  defp message(model, text) do
    %{
      "id" => "msg_symphony_qa_stub",
      "type" => "message",
      "role" => "assistant",
      "model" => model,
      "content" => [%{"type" => "text", "text" => text}],
      "stop_reason" => "end_turn",
      "stop_sequence" => nil,
      "usage" => %{"input_tokens" => 1, "output_tokens" => 1}
    }
  end

  defp stream_body(model, text) do
    start = %{message(model, text) | "content" => [], "stop_reason" => nil, "usage" => %{"input_tokens" => 1, "output_tokens" => 0}}

    [
      {"message_start", %{"type" => "message_start", "message" => start}},
      {"content_block_start", %{"type" => "content_block_start", "index" => 0, "content_block" => %{"type" => "text", "text" => ""}}},
      {"content_block_delta", %{"type" => "content_block_delta", "index" => 0, "delta" => %{"type" => "text_delta", "text" => text}}},
      {"content_block_stop", %{"type" => "content_block_stop", "index" => 0}},
      {"message_delta", %{"type" => "message_delta", "delta" => %{"stop_reason" => "end_turn", "stop_sequence" => nil}, "usage" => %{"output_tokens" => 1}}},
      {"message_stop", %{"type" => "message_stop"}}
    ]
    |> Enum.map_join(fn {event, data} -> "event: #{event}\ndata: #{Jason.encode!(data)}\n\n" end)
  end

  # A body over the limit is a bad request like invalid JSON. The conn `read_body/2` returns
  # answers either way: Bandit refuses the one it replaced. Bandit raises on a body it can't read.
  defp read_json(conn) do
    case read_body(conn, length: @body_limit) do
      {:ok, body, conn} ->
        case Jason.decode(body) do
          {:ok, %{} = request} -> {:ok, conn, request}
          _not_an_object -> {:error, conn}
        end

      {:more, _partial, conn} ->
        {:error, conn}
    end
  end

  # OpenRouter takes the key as a bearer token; `claude` sends it that way from
  # `ANTHROPIC_AUTH_TOKEN`, other Anthropic clients as `x-api-key`.
  defp valid_key?(conn) do
    Enum.any?(get_req_header(conn, "authorization"), &(&1 == "Bearer " <> @valid_key)) or
      Enum.any?(get_req_header(conn, "x-api-key"), &(&1 == @valid_key))
  end

  defp unauthorized(conn), do: {json(conn, 401, error_body(401, "No auth credentials found")), 401, nil}

  defp error_body(status, message), do: %{"error" => %{"code" => status, "message" => message}}

  defp json(conn, status, body) do
    conn
    |> put_resp_content_type("application/json")
    |> resp(status, Jason.encode!(body))
  end

  defp default_log(line), do: Logger.info(line)
end
