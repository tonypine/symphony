defmodule SymphonyElixir.UiDriver.FakeAdapter do
  @moduledoc """
  An in-process UI adapter for tests: it listens on a loopback TCP socket and answers each
  request from a handler, `(method, params, state) -> {reply, state}`, so a
  `SymphonyElixir.UiDriver.Session` talks to it over a real stream. Every connection is a fresh
  adapter with the initial state, as every adapter process is.

  A reply is `{:result, map}`, `{:error, code, detail}`, `{:error, code, detail, grant}`,
  `{:later, milliseconds, reply}`, `:no_answer`, `:close` (the adapter's stream ends) or
  `{:raw, line}` (a line sent as it is).
  """

  alias SymphonyElixir.UiDriver.{Capabilities, Protocol}

  @type t :: %{acceptor: pid(), log: pid(), connect: (-> {:ok, port()} | {:error, term()})}

  @doc "Starts a fake that answers with `handler` from `state`."
  def start(handler, state) do
    {:ok, log} = Agent.start_link(fn -> %{calls: [], connections: []} end)
    {:ok, listener} = :gen_tcp.listen(0, [:binary, ip: {127, 0, 0, 1}, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listener)
    acceptor = spawn_link(fn -> accept(listener, log, handler, state) end)
    :ok = :gen_tcp.controlling_process(listener, acceptor)
    %{acceptor: acceptor, log: log, connect: fn -> :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false]) end}
  end

  @doc "A fake that answers the requests in order from `replies`, a list of `{method, reply}`."
  def scripted(replies) do
    start(
      fn
        method, _params, [{method, reply} | rest] -> {reply, rest}
        method, _params, [{expected, _reply} | _rest] = script -> {{:error, :adapter_fault, "the script expected #{expected}, got #{method}"}, script}
        method, _params, [] -> {{:error, :adapter_fault, "the script has no answer for #{method}"}, []}
      end,
      replies
    )
  end

  @doc "The requests every connection received, in order, as `{method, params}`."
  def calls(%{log: log}), do: log |> Agent.get(& &1.calls) |> Enum.reverse()

  @doc "Ends every open connection's stream, as an adapter that exits."
  def close(%{log: log}), do: log |> Agent.get(& &1.connections) |> Enum.each(&send(&1, :close))

  @doc "A valid `hello` result for an adapter with `capabilities` (a document)."
  def hello(capabilities \\ capabilities(), protocol \\ Protocol.version()) do
    %{"protocol" => protocol, "adapter" => capabilities["adapter"], "version" => "0.0.0", "capabilities" => capabilities}
  end

  @doc "A valid capabilities document for `web-fake`, every tool supported but those in `overrides`."
  def capabilities(overrides \\ %{}) do
    tools = Map.new(Capabilities.declared_tools(), &{&1, %{"status" => "supported"}})
    %{"adapter" => "web-fake", "protocol" => Protocol.version(), "tools" => Map.merge(tools, overrides), "requires" => %{}}
  end

  defp accept(listener, log, handler, state) do
    case :gen_tcp.accept(listener) do
      {:ok, socket} ->
        connection = spawn_link(fn -> connection(log, handler, state) end)
        :ok = :gen_tcp.controlling_process(socket, connection)
        send(connection, {:socket, socket})
        Agent.update(log, &%{&1 | connections: [connection | &1.connections]})
        accept(listener, log, handler, state)

      {:error, _reason} ->
        :ok
    end
  end

  defp connection(log, handler, state) do
    receive do
      {:socket, socket} ->
        :ok = :inet.setopts(socket, active: true, packet: :line, buffer: 1_048_576)
        serve(%{socket: socket, log: log, handler: handler, state: state})
    end
  end

  defp serve(%{socket: socket} = connection) do
    receive do
      {:tcp, ^socket, line} ->
        %{"id" => id, "method" => method, "params" => params} = Jason.decode!(line)
        Agent.update(connection.log, &%{&1 | calls: [{method, params} | &1.calls]})
        {reply, state} = connection.handler.(method, params, connection.state)
        connection = %{connection | state: state}
        if send_reply(connection, id, reply) == :closed, do: :ok, else: serve(connection)

      {:send_later, id, reply} ->
        if send_reply(connection, id, reply) == :closed, do: :ok, else: serve(connection)

      :close ->
        :gen_tcp.close(socket)

      {:tcp_closed, ^socket} ->
        :ok
    end
  end

  defp send_reply(_connection, _id, :no_answer), do: :ok

  defp send_reply(%{socket: socket}, _id, :close) do
    :gen_tcp.close(socket)
    :closed
  end

  defp send_reply(_connection, id, {:later, milliseconds, reply}) do
    Process.send_after(self(), {:send_later, id, reply}, milliseconds)
    :ok
  end

  defp send_reply(%{socket: socket}, _id, {:raw, line}), do: send_line(socket, line)
  defp send_reply(%{socket: socket}, id, {:result, result}), do: send_line(socket, frame(id, %{"result" => result}))
  defp send_reply(connection, id, {:error, code, detail}), do: send_reply(connection, id, {:error, code, detail, nil})

  defp send_reply(%{socket: socket}, id, {:error, code, detail, grant}) do
    data = if grant, do: %{"detail" => detail, "grant" => grant}, else: %{"detail" => detail}
    send_line(socket, frame(id, %{"error" => %{"code" => Protocol.error_number(code), "message" => Atom.to_string(code), "data" => data}}))
  end

  defp frame(id, body), do: Jason.encode!(Map.merge(%{"jsonrpc" => "2.0", "id" => id}, body))

  defp send_line(socket, line) do
    case :gen_tcp.send(socket, line <> "\n") do
      :ok -> :ok
      {:error, _closed} -> :closed
    end
  end
end

defmodule SymphonyElixir.UiDriver.FakeAdapter.FixtureApp do
  @moduledoc """
  The fake adapter's fixture app: the fixture every adapter's conformance fixture provides, in
  memory, so the conformance suite runs against it in the ordinary test run.

  The home view (`/`) holds a button Save (test id `save`), a textbox Name (`name`), a text
  (`status`) reading Ready and then Saved once Save is clicked, a list (`items`) of Item 1 to
  Item 30 of which the first 10 are shown, and a button Hang (`hang`) that blocks the app for a
  moment. `/other` is a second view. It is a web fixture marked with `data-cy`: test ids are only
  found when the target names that attribute. Every open changes the view generation, so older
  handles are stale.

  Options: `capabilities` (a document; a tool declared unsupported answers `gap`),
  `evidence_directory` (where pictures go), `stale_handles` (false makes old handles keep
  working, a broken adapter) and `honour_gaps` (false makes unsupported tools work anyway).
  """

  alias SymphonyElixir.UiDriver.FakeAdapter

  @marked_with "data-cy"
  @hang_ms 2_500

  @doc "The fixture, as a `conformance.json` fixture."
  def fixture do
    %{
      "target" => %{"base_url" => "http://fixture.test", "test_id_attribute" => @marked_with},
      "views" => %{"home" => "/", "other" => "/other"},
      "build" => "main",
      "request" => %{"method" => "GET", "path" => "/api/items"},
      "catalog_entry" => %{"component" => "Button", "state" => "default"}
    }
  end

  @doc "Starts a fake adapter serving the fixture app."
  def start(opts \\ []) do
    state = %{
      capabilities: Keyword.get(opts, :capabilities, FakeAdapter.capabilities()),
      evidence_directory: Keyword.fetch!(opts, :evidence_directory),
      stale_handles: Keyword.get(opts, :stale_handles, true),
      honour_gaps: Keyword.get(opts, :honour_gaps, true),
      running: false,
      view: "home",
      generation: 1,
      status_text: "Ready",
      name_value: "",
      attribute: "data-testid",
      revealed: MapSet.new(),
      hung_until: nil,
      files: 0
    }

    FakeAdapter.start(&handle/3, state)
  end

  @doc "Answers one request."
  def handle("hello", _params, state), do: {{:result, FakeAdapter.hello(state.capabilities)}, state}

  def handle(method, params, state) do
    cond do
      hung?(state) -> {{:later, @hang_ms, {:error, :timeout, "the app is not answering"}}, state}
      gap = gap(method, params, state) -> {{:error, :gap, gap}, state}
      true -> answer(method, params, state)
    end
  end

  defp hung?(%{hung_until: nil}), do: false
  defp hung?(%{hung_until: until}), do: System.monotonic_time(:millisecond) < until

  defp gap(method, params, %{honour_gaps: true, capabilities: %{"tools" => tools}}) do
    Enum.find_value([tool(method, params) | variants(method, params)], fn tool ->
      case tools[tool] do
        %{"status" => "unsupported", "reason" => reason} -> reason
        _declared -> nil
      end
    end)
  end

  defp gap(_method, _params, _state), do: nil

  defp tool(method, _params), do: SymphonyElixir.UiDriver.Protocol.tool(method)

  defp variants("look", params) do
    for {param, variant} <- [{"crop", "ui_look.crop"}, {"app_report", "ui_look.app_report"}], Map.has_key?(params, param), do: variant
  end

  defp variants("open", %{"component" => _component}), do: ["ui_open.catalog"]
  defp variants(_method, _params), do: []

  defp answer("start", %{"target" => target}, state) do
    {{:result, %{"state" => "running"}}, %{state | running: true, attribute: Map.get(target, "test_id_attribute", "data-testid")}}
  end

  defp answer("stop", _params, state), do: {{:result, %{"state" => "stopped"}}, %{state | running: false}}
  defp answer("status", _params, state), do: {{:result, %{"state" => if(state.running, do: "running", else: "stopped")}}, state}
  defp answer("relaunch", _params, state), do: {{:result, %{"state" => "running"}}, next_view(state, "home")}

  defp answer("open", %{"location" => "/"}, state), do: {{:result, %{}}, next_view(state, "home")}
  defp answer("open", %{"location" => "/other"}, state), do: {{:result, %{}}, next_view(state, "other")}
  defp answer("open", %{"location" => location}, state), do: {{:error, :not_found, "no page at #{location}"}, state}
  defp answer("open", %{"component" => component, "state" => entry}, state), do: {{:result, %{}}, next_view(state, "catalog #{component} #{entry}")}

  defp answer("look", params, state) do
    with {:ok, tree} <- subtree(params, state) do
      {picture, state} = write_file(state, "look", "png")
      {width, height} = picture_size(params)
      {{:result, %{"picture" => picture, "width" => width, "height" => height, "tree" => tree}}, state}
    end
    |> reply(state)
  end

  defp answer("find", params, state) do
    locator = Map.take(params, ~w(role name test_id text))

    case Enum.filter(flatten(elements(state)), &matches?(&1, locator)) do
      [] -> {{:error, :not_found, "nothing matches #{inspect(locator)}"}, state}
      found -> {{:result, %{"elements" => found}}, state}
    end
  end

  defp answer("click", %{"target" => target}, state) do
    with {:ok, key} <- target_key(target, state) do
      case key do
        "save" -> {{:result, %{}}, %{state | status_text: "Saved"}}
        "hang" -> {{:result, %{}}, %{state | hung_until: System.monotonic_time(:millisecond) + @hang_ms}}
        _other -> {{:result, %{}}, state}
      end
    end
    |> reply(state)
  end

  defp answer("type", %{"text" => text} = params, state) do
    with {:ok, _key} <- target_key(Map.get(params, "target", %{"point" => %{"x" => 0, "y" => 0}}), state) do
      value = if params["replace"], do: text, else: state.name_value <> text
      {{:result, %{}}, %{state | name_value: value}}
    end
    |> reply(state)
  end

  defp answer("scroll", %{"reveal" => handle}, state) do
    with {:ok, key} <- handle_key(handle, state) do
      {{:result, %{}}, %{state | revealed: MapSet.put(state.revealed, key)}}
    end
    |> reply(state)
  end

  defp answer("read", %{"handle" => handle}, state) do
    with {:ok, key} <- handle_key(handle, state) do
      {{:result, %{"element" => Enum.find(flatten(elements(state)), &(&1["handle"] == handle(state, key)))}}, state}
    end
    |> reply(state)
  end

  defp answer(method, params, state) when method in ~w(scroll hover context_menu drag) do
    targets = for key <- ~w(target from to), Map.has_key?(params, key), do: params[key]

    case Enum.find(Enum.map(targets, &target_key(&1, state)), &match?({:error, _code, _detail}, &1)) do
      nil -> {{:result, if(method == "context_menu", do: %{"items" => [element(state, "copy", "menuitem", "Copy")]}, else: %{})}, state}
      error -> {error, state}
    end
  end

  defp answer("key", _params, state), do: {{:result, %{}}, state}
  defp answer("device", _params, state), do: {{:result, %{}}, state}
  defp answer("resize", %{"width" => width, "height" => height}, state), do: {{:result, %{"width" => width, "height" => height}}, state}
  defp answer("appearance", %{"mode" => mode}, state), do: {{:result, %{"mode" => mode}}, state}
  defp answer("catalog_list", _params, state), do: {{:result, %{"entries" => [%{"component" => "Button", "states" => ["default", "pressed"]}]}}, state}
  defp answer("requests", _params, state), do: {{:result, %{"requests" => [%{"method" => "GET", "url" => "http://fixture.test/api/items", "status" => 200}]}}, state}
  defp answer("logs", _params, state), do: {{:result, %{"entries" => [%{"level" => "info", "text" => "fixture ready", "source" => "console"}]}}, state}
  defp answer("install", %{"build" => build}, state), do: {{:result, %{"installed" => build}}, state}
  defp answer("menu_bar", _params, state), do: {{:result, %{"items" => [element(state, "status-item", "menuitem", "Fixture")]}}, state}

  defp answer("sample", _params, state) do
    {report, state} = write_file(state, "sample", "txt")
    {{:result, %{"report" => report}}, state}
  end

  defp reply({{_kind, _body}, _state} = answer, _previous), do: answer
  defp reply({:error, code, detail}, state), do: {{:error, code, detail}, state}

  defp next_view(state, view), do: %{state | view: view, generation: state.generation + 1, revealed: MapSet.new()}

  defp write_file(state, prefix, extension) do
    name = "#{prefix}-#{System.unique_integer([:positive])}.#{extension}"
    File.mkdir_p!(state.evidence_directory)
    File.write!(Path.join(state.evidence_directory, name), "fixture")
    {name, %{state | files: state.files + 1}}
  end

  defp picture_size(%{"crop" => %{"width" => width, "height" => height}}), do: {max(round(width), 1), max(round(height), 1)}
  defp picture_size(_params), do: {1280, 800}

  defp subtree(%{"within" => handle}, state) do
    with {:ok, key} <- handle_key(handle, state), do: {:ok, Enum.find(flatten(elements(state)), &(&1["handle"] == handle(state, key)))}
  end

  defp subtree(_params, state), do: {:ok, Map.put(element(state, "window", "window", "Fixture"), "children", elements(state))}

  defp target_key(%{"handle" => handle}, state), do: handle_key(handle, state)
  defp target_key(%{"point" => _point}, _state), do: {:ok, nil}

  defp handle_key(handle, state) do
    case String.split(handle, ":", parts: 2) do
      [generation, key] ->
        cond do
          generation != Integer.to_string(state.generation) and state.stale_handles -> {:error, :stale, "the view changed"}
          # A broken adapter acts on whatever the old handle once named.
          generation != Integer.to_string(state.generation) -> {:ok, key}
          Enum.any?(flatten(elements(state)), &(&1["handle"] == handle(state, key))) -> {:ok, key}
          true -> {:error, :not_found, "no element #{key} in this view"}
        end

      _other ->
        {:error, :not_found, "#{handle} is not a handle"}
    end
  end

  defp elements(%{view: "home"} = state) do
    items =
      for index <- 1..30 do
        key = "item-#{index}"
        visible? = index <= 10 or MapSet.member?(state.revealed, key)
        element(state, key, "listitem", "Item #{index}", visible: visible?)
      end

    [
      element(state, "save", "button", "Save"),
      element(state, "name", "textbox", "Name", value: state.name_value),
      element(state, "status", "text", nil, text: state.status_text),
      state |> element("items", "list", "Items") |> Map.put("children", items),
      element(state, "hang", "button", "Hang")
    ]
  end

  defp elements(state), do: [element(state, "title", "heading", state.view)]

  defp element(state, key, role, name, opts \\ []) do
    states = if Keyword.get(opts, :visible, true), do: ["enabled", "visible"], else: ["enabled"]

    %{
      "role" => role,
      "name" => name,
      "test_id" => if(state.attribute == @marked_with, do: key, else: nil),
      "text" => Keyword.get(opts, :text),
      "value" => Keyword.get(opts, :value),
      "states" => states,
      "frame" => %{"x" => 0, "y" => 0, "width" => 100, "height" => 20},
      "handle" => handle(state, key)
    }
  end

  defp handle(state, key), do: "#{state.generation}:#{key}"

  defp flatten(elements), do: Enum.flat_map(elements, &[&1 | flatten(Map.get(&1, "children", []))])

  defp matches?(element, locator), do: Enum.all?(locator, fn {field, value} -> element[field] == value end)
end
