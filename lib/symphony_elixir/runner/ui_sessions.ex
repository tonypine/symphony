defmodule SymphonyElixir.Runner.UiSessions do
  @moduledoc """
  A QA pass's UI sessions in the runner: the process that owns them and runs the QA tools
  (`SymphonyElixir.Runner.UiTools`) one call at a time, for the whole pass, across the agent's
  turns. Each call's evidence (pictures, trees, reports, the gap list, environment faults) is handed
  to `keep_evidence` as it is gathered. When the process ends, every app it started stops.

  `open_session/2` opens the session of one product's adapter, the one its manifest names
  (`ui.adapter`) or its platform's default (`SymphonyElixir.UiDriver.Registry`), at the tree the
  run spec carries (`adapters`). Both ways give the same `SymphonyElixir.UiDriver.Session`:

    * **local**: a target the sandbox drives itself, whose adapter folder is in the sandbox
      (`<adapters_root>/<adapter>-<tree>`, the host's read-only adapter cache): the adapter is
      started here (`SymphonyElixir.UiDriver.Adapter.connect/2`);
    * **relayed**: a target the sandbox cannot drive (a desktop app, run by `symphony-desktop` in
      the host's desktop session), or an adapter the sandbox does not hold: the host agent fetches
      and starts it, `POST /run/ui-session {adapter, tree, target, evidence_dir, pass_id}` on its socket
      (`agent_socket_path/1`), and relays its stdio over that connection once it answers `101`. The
      adapter speaks only once asked (`hello`), so nothing of its stream comes with the `101`. An
      adapter the host runs outside the sandbox (a desktop app's) writes its evidence on the host:
      the session's entry carries `fetch_evidence`, which reads a picture or report back through the
      agent (`fetch_evidence/3`) when it is not in the sandbox's evidence directory.

  The host lacking what the adapter needs is an `environment_fault` naming it, never a failure:
  the run carrying no tree of the adapter, the relay refusing to start it, or the adapter's
  `hello` answering one (with the grant it lacks).
  """

  use GenServer

  alias SymphonyElixir.RepoManifest.Product
  alias SymphonyElixir.Runner.{AppEnvironment, UiTools}
  alias SymphonyElixir.UiDriver.{Adapter, Registry, Session}

  @agent_socket "agent.sock"
  @desktop_socket "desktop.sock"
  @adapters_root "/opt/symphony/adapters"
  @relay_path "/run/ui-session"
  @evidence_path "/run/ui-session/evidence"
  @relay_timeout_ms 120_000

  @doc """
  Starts the pass's sessions. Options: `UiTools.new/1`'s (`manifest`, `workspace`,
  `evidence_directory`, `secrets`, `toolchain`, ...), `keep_evidence` (called with each call's
  evidence), `name`, and for `open_session/2`: `adapters` (the run spec's), `adapters_root`,
  `agent_socket` and `pass_id` (the QA pass every relayed session request names, so the host can
  tell one pass's sessions from another's). `open_session` replaces `open_session/2` (tests).
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(options) do
    GenServer.start_link(__MODULE__, options, Keyword.take(options, [:name]))
  end

  @doc "Runs one QA tool in the pass."
  @spec call_tool(GenServer.server(), String.t(), map() | nil) :: UiTools.tool_result()
  def call_tool(server, name, arguments), do: GenServer.call(server, {:call_tool, name, arguments}, :infinity)

  @doc "The pass's QA tools, as MCP tool specs naming its evidence directory (`UiTools.tools/1`)."
  @spec tools(GenServer.server()) :: [map()]
  def tools(server), do: GenServer.call(server, :tools)

  @doc """
  The host agent's socket beside the runner's control socket `control_path`: `agent.sock` where the
  host serves one (a Linux host), else the desktop socket (a macOS host, whose sandbox profile
  reaches that one socket only, and which answers UI sessions as well as desktop jobs).
  """
  @spec agent_socket_path(Path.t()) :: Path.t()
  def agent_socket_path(control_path) do
    agent_socket = Path.join(Path.dirname(control_path), @agent_socket)
    if File.exists?(agent_socket), do: agent_socket, else: Path.join(Path.dirname(control_path), @desktop_socket)
  end

  @impl true
  def init(options) do
    Process.flag(:trap_exit, true)
    open_session = Keyword.get(options, :open_session, &open_session(&1, options))
    tools = UiTools.new(Keyword.put(options, :open_session, open_session))
    {:ok, %{tools: tools, keep_evidence: Keyword.get(options, :keep_evidence, fn _evidence -> :ok end)}}
  end

  @impl true
  def handle_call(:tools, _from, state), do: {:reply, UiTools.tools(state.tools.evidence_directory), state}

  def handle_call({:call_tool, name, arguments}, _from, state) do
    {result, tools} = UiTools.call(name, arguments, state.tools)
    {evidence, tools} = UiTools.take_evidence(tools)
    if evidence != [], do: state.keep_evidence.(evidence)
    {:reply, result, %{state | tools: tools}}
  end

  @impl true
  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    UiTools.close(state.tools)
    :ok
  end

  @doc """
  Opens a session on `product`'s adapter (see the moduledoc). Options: `adapters`, `adapters_root`
  (`/opt/symphony/adapters` by default), `agent_socket`, `evidence_directory`, `pass_id` (the QA
  pass a relayed session request names, so the host can tell one pass's sessions from another's)
  and `hello_timeout_ms`.
  """
  @spec open_session(Product.t(), keyword()) :: UiTools.opened()
  def open_session(product, options) do
    with {:ok, adapter} <- adapter_name(product),
         {:ok, tree} <- adapter_tree(adapter, Keyword.get(options, :adapters, [])),
         {connect, evidence_source} = connect(product, adapter, tree, options),
         {:ok, session} <- Session.open(connect, open_options(options)) do
      hello = Session.hello(session)
      {:ok, Map.merge(%{session: session, adapter: adapter, capabilities: hello.capabilities}, evidence_source)}
    else
      {:error, reason} -> {:error, open_error(reason)}
    end
  end

  defp open_options(options), do: [owner: self()] ++ Keyword.take(options, [:hello_timeout_ms])

  defp adapter_name(%Product{ui: %Product.Ui{adapter: adapter}}) when is_binary(adapter), do: {:ok, adapter}

  defp adapter_name(%Product{name: name, platform: platform}) do
    case platform && Registry.default_for(Atom.to_string(platform)) do
      {:ok, %{name: adapter}} -> {:ok, adapter}
      _none -> {:error, {"no_adapter", "#{name} names no ui.adapter and its platform (#{platform || "none"}) has no default adapter"}}
    end
  end

  defp adapter_tree(adapter, adapters) do
    case Enum.find(adapters, &(&1["name"] == adapter)) do
      %{"tree" => tree} when is_binary(tree) -> {:ok, tree}
      _none -> {:error, {:environment_fault, %{detail: "the run carries no #{adapter} adapter for this host"}}}
    end
  end

  defp connect(product, adapter, tree, options) do
    folder = Path.join(Keyword.get(options, :adapters_root, @adapters_root), "#{adapter}-#{tree}")
    evidence_directory = Keyword.fetch!(options, :evidence_directory)

    if not AppEnvironment.desktop_app?(product) and File.dir?(folder) do
      {Adapter.connect(folder, evidence_directory), %{}}
    else
      socket = Keyword.get(options, :agent_socket)
      pass_id = Keyword.get(options, :pass_id)

      request = %{
        adapter: adapter,
        tree: tree,
        target: relayed_target(product),
        evidence_dir: evidence_directory,
        pass_id: pass_id
      }

      {relay_connect(socket, request), relayed_evidence(socket, pass_id)}
    end
  end

  defp relayed_evidence(socket, pass_id) when is_binary(socket) and is_binary(pass_id), do: %{fetch_evidence: &fetch_evidence(socket, pass_id, &1)}
  defp relayed_evidence(_socket, _pass_id), do: %{}

  @doc """
  Reads one file of pass `pass_id`'s evidence the host keeps (an adapter run outside the sandbox
  writes there), `name` relative to the pass's evidence folder:
  `GET /run/ui-session/evidence?pass=<pass_id>&name=<name>` on the host agent's `socket`.
  """
  @spec fetch_evidence(Path.t(), String.t(), String.t()) :: {:ok, binary()} | {:error, term()}
  def fetch_evidence(socket, pass_id, name) do
    with {:ok, connection} <- connect_agent(socket) do
      query = URI.encode_query(%{"pass" => pass_id, "name" => name})
      head = "GET #{@evidence_path}?#{query} HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n"

      answer =
        with :ok <- :gen_tcp.send(connection, head), do: read_answer(connection, "")

      :gen_tcp.close(connection)

      case answer do
        {:ok, 200, body} -> {:ok, body}
        {:ok, status, body} -> {:error, {:evidence_refused, status, String.trim(body)}}
        {:error, reason} -> {:error, reason}
      end
    end
  end

  defp relayed_target(%Product{ui: %Product.Ui{target: target}}), do: Map.new(target, fn {key, value} -> {Atom.to_string(key), value} end)
  defp relayed_target(_product), do: %{}

  @doc """
  The connect of a relayed session: `POST /run/ui-session` with `request` on the host agent's
  `socket`, then the connection itself once the agent answers `101`. Any other answer is
  `{:relay_refused, status, body}`.
  """
  @spec relay_connect(Path.t() | nil, map()) :: Session.connect()
  def relay_connect(socket, request) do
    fn ->
      with {:ok, connection} <- connect_agent(socket), do: request_session(connection, request)
    end
  end

  defp request_session(connection, request) do
    body = Jason.encode!(request)
    head = "POST #{@relay_path} HTTP/1.1\r\nHost: localhost\r\nContent-Type: application/json\r\nContent-Length: #{byte_size(body)}\r\n\r\n"

    with :ok <- :gen_tcp.send(connection, head <> body),
         {:ok, 101, _rest} <- read_answer(connection, "") do
      {:ok, connection}
    else
      other ->
        :gen_tcp.close(connection)
        refusal(other)
    end
  end

  defp connect_agent(nil), do: {:error, {:agent_unreachable, "this sandbox has no host agent socket"}}

  defp connect_agent(socket) do
    case :gen_tcp.connect({:local, socket}, 0, [:binary, active: false], @relay_timeout_ms) do
      {:ok, connection} -> {:ok, connection}
      {:error, reason} -> {:error, {:agent_unreachable, "the host agent's socket #{socket} does not answer (#{:inet.format_error(reason)})"}}
    end
  end

  defp refusal({:ok, status, body}), do: {:error, {:relay_refused, status, String.trim(body)}}
  defp refusal({:error, reason}), do: {:error, reason}

  # The status line and headers, then for a refusal its body (by Content-Length, else what came).
  defp read_answer(connection, buffer) do
    case :binary.split(buffer, "\r\n\r\n") do
      [head, rest] ->
        status = head |> String.split(" ", parts: 3) |> Enum.at(1, "0") |> Integer.parse() |> elem(0)
        if status == 101, do: {:ok, 101, rest}, else: {:ok, status, read_body(connection, rest, content_length(head))}

      [_incomplete] ->
        case :gen_tcp.recv(connection, 0, @relay_timeout_ms) do
          {:ok, data} -> read_answer(connection, buffer <> data)
          {:error, reason} -> {:error, {:relay_unanswered, reason}}
        end
    end
  end

  defp content_length(head) do
    case Regex.run(~r/\r\ncontent-length:\s*(\d+)/i, head) do
      [_line, length] -> String.to_integer(length)
      nil -> 0
    end
  end

  defp read_body(_connection, body, length) when byte_size(body) >= length, do: body

  defp read_body(connection, body, length) do
    case :gen_tcp.recv(connection, 0, @relay_timeout_ms) do
      {:ok, data} -> read_body(connection, body <> data, length)
      {:error, _reason} -> body
    end
  end

  defp open_error({:environment_fault, _fault} = fault), do: fault
  defp open_error({:relay_refused, status, body}), do: {:environment_fault, %{detail: "the host could not start the adapter (#{status}): #{body}"}}
  defp open_error({:agent_unreachable, detail}), do: {:environment_fault, %{detail: detail}}
  defp open_error({:relay_unanswered, reason}), do: {:environment_fault, %{detail: "the host agent did not answer the session request: #{inspect(reason)}"}}
  defp open_error({:hello_failed, %{code: :environment_fault} = error}), do: {:environment_fault, error}
  defp open_error({"no_adapter", _detail} = error), do: error
  defp open_error(reason), do: {"adapter_fault", "the adapter's session could not open: #{inspect(reason)}"}
end
