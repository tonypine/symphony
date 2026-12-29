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
    {:ok, log} = Agent.start_link(fn -> %{calls: [], cancels: [], connections: []} end)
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

  @doc "The ids of the requests Symphony cancelled (`$/cancel`), in order."
  def cancels(%{log: log}), do: log |> Agent.get(& &1.cancels) |> Enum.reverse()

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
        case Jason.decode!(line) do
          %{"id" => id, "method" => method, "params" => params} ->
            Agent.update(connection.log, &%{&1 | calls: [{method, params} | &1.calls]})
            {reply, state} = connection.handler.(method, params, connection.state)
            connection = %{connection | state: state}
            if send_reply(connection, id, reply) == :closed, do: :ok, else: serve(connection)

          %{"method" => "$/cancel", "params" => %{"id" => id}} ->
            Agent.update(connection.log, &%{&1 | cancels: [id | &1.cancels]})
            serve(connection)
        end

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
  handles are stale. Save's context menu (Copy) stays open until the key Escape or a view change,
  and while it is open the view shows only the menu, as an Android app's does behind its modal
  menu.

  Home also holds a file input Attach (`attach`) and a drop zone (`drop`), whose files a text
  (`attached`) names with their sizes; a button Delete (`delete`) that opens a confirm dialog,
  answered in a text (`answer`: Answer: confirmed or Answer: cancelled); a select (`size`) of Small
  (`s`) and Large (`l`); and a link (`other-tab`) that opens `/other` in a new tab. An open of a
  location is kept in the tab's history, which `open` with `back` goes back through.

  Home also holds the crowd (`crowd`): 1,800 lines, then a button Collapse crowd (`crowd-button`)
  that reads Expand crowd once clicked.

  Home also holds a button (`rebuild`) it builds again at each click, reading how many times it did
  (Rebuilt 0); and a button (`ask`) that opens a modal dialog, answered with OK, and one (`options`)
  that opens a menu of Large, whose pick the status then reads.

  The app says its path and title in `status` (`report`), reads a request for `home` or `other`
  (`open` with a request of `view`), and tells whether an action changed it.

  Options: `tells_changes` (false leaves out whether an action changed the app), `tells_page` (false leaves out the page a click or back leads to), `link_fields` (what its link says besides its name), `scrolls_page` (false answers a scroll with no target and shows nothing more), `capabilities` (a document; a tool declared unsupported answers `gap`),
  `evidence_directory` (where pictures go), `stale_handles` (false makes old handles keep
  working, a broken adapter), `honour_gaps` (false makes unsupported tools work anyway),
  `theme_key` (the key of its page's local storage the app keeps its light or dark under, whatever the system's), `follows_appearance` (false keeps the app's look through an appearance switch, as an app that
  stored its own), `clicks_rebuilt` (false answers that it clicked a button built again and does
  nothing, a broken adapter), `desktop` (an Agent that holds the appearance, shared by the adapters of one Mac), `crowd_limit` (a find sees only that many children of one element, as XCTest's snapshot keeps
  1,000), `find_limit` (the most elements a find describes; nil describes them all, a broken
  adapter), `textbox_named_by_value` (true names Name by its typed text, a broken adapter) and
  `match` (`:prefix` makes a find match the start of a value, a broken adapter).
  """

  alias SymphonyElixir.UiDriver.{FakeAdapter, Protocol}

  @marked_with "data-cy"
  @hang_ms 2_500
  # Save's frame, apart from the others' (all at the origin), so a point on it clicks it.
  @outside_url "http://outside.invalid/"
  @save_frame %{"x" => 40, "y" => 100, "width" => 80, "height" => 24}
  @requests [
    %{"method" => "GET", "url" => "http://fixture.test/api/items?page=1", "status" => 200},
    %{"method" => "POST", "url" => "http://fixture.test/api/saves", "status" => 201, "body" => %{"name" => "Draft"}}
  ]

  @doc "The fixture, as a `conformance.json` fixture."
  def fixture do
    %{
      "target" => %{"base_url" => "http://fixture.test", "test_id_attribute" => @marked_with},
      "views" => %{"home" => "/", "other" => "/other"},
      "places" => %{
        "home" => %{"description" => "The home view", "open" => %{"url" => "/"}, "proof" => %{"role" => "button", "name" => "Save"}},
        "other" => %{"description" => "The other view", "open" => %{"url" => "/other"}, "proof" => %{"test_id" => "title", "report" => %{"path" => "/other"}}},
        "saved" => %{
          "description" => "The home view, saved",
          "open" => %{"steps" => [%{"open" => "home"}, %{"click" => %{"test_id" => "save"}}]},
          "over" => "home",
          "proof" => %{"test_id" => "status", "text" => "Saved"}
        }
      },
      "open_request" => %{"view" => "other"},
      "missing_request" => %{"view" => "nowhere"},
      "build" => "main",
      "request" => %{"method" => "GET", "path" => "/api/items"},
      "move" => %{"method" => "POST", "path" => "/api/saves", "body" => %{"name" => "Draft"}},
      "catalog_entry" => %{"component" => "Button", "state" => "default"},
      "files" => %{"input" => "attach", "drop" => "drop", "shows" => "attached"},
      "dialog" => %{"opens" => "delete", "shows" => "answer"},
      "select" => %{"target" => "size", "option" => "Large", "value" => "l"},
      "choices" => [%{"control" => %{"test_id" => "size"}, "shows" => "Small", "select" => "Large", "then" => "Large"}],
      "tab_link" => "other-tab",
      "failing_link" => %{"link" => "outside", "url" => @outside_url},
      "long_page" => %{"location" => "/other", "end" => "end"},
      "optional_fields" => [
        %{"element" => %{"test_id" => "other-tab"}, "says" => %{"url" => "http://app.test/other", "opens_new_tab" => true}},
        %{"element" => %{"test_id" => "save"}, "says" => %{}}
      ],
      "rebuilt" => "rebuild",
      "opens" => %{"menu" => %{"button" => "options", "item" => "Large"}, "modal" => %{"button" => "ask", "answers" => "OK"}},
      "motion" => "motion",
      "update" => %{
        "build" => "pair",
        "feed" => "feed",
        "check" => "check-update",
        "status" => "update-status",
        "version" => "version",
        "from" => "1.0",
        "to" => "2.0"
      }
    }
  end

  @doc "Starts a fake adapter serving the fixture app."
  def start(opts \\ []), do: FakeAdapter.start(&handle/3, initial_state(opts))

  @doc "The fixture app's state before its first request, for a fake that answers some requests its own way."
  def initial_state(opts) do
    {:ok, own_desktop} = Agent.start_link(fn -> "light" end)

    state = %{
      capabilities: Keyword.get(opts, :capabilities, FakeAdapter.capabilities()),
      evidence_directory: Keyword.fetch!(opts, :evidence_directory),
      stale_handles: Keyword.get(opts, :stale_handles, true),
      honour_gaps: Keyword.get(opts, :honour_gaps, true),
      follows_appearance: Keyword.get(opts, :follows_appearance, true),
      clicks_rebuilt: Keyword.get(opts, :clicks_rebuilt, true),
      tells_changes: Keyword.get(opts, :tells_changes, true),
      scrolls_page: Keyword.get(opts, :scrolls_page, true),
      tells_page: Keyword.get(opts, :tells_page, true),
      link_fields: Keyword.get(opts, :link_fields, %{"url" => "http://app.test/other", "opens_new_tab" => true}),
      desktop: Keyword.get(opts, :desktop, own_desktop),
      drawn_appearance: "light",
      theme_key: Keyword.get(opts, :theme_key),
      local_storage: %{},
      crowd_limit: Keyword.get(opts, :crowd_limit),
      find_limit: Keyword.get(opts, :find_limit, Protocol.find_limit()),
      textbox_named_by_value: Keyword.get(opts, :textbox_named_by_value, false),
      match: Keyword.get(opts, :match, :exact),
      running: false,
      generation: 0,
      attribute: "data-testid",
      files: 0,
      updater: nil
    }

    Map.merge(state, fresh_app())
  end

  # The app as a start launches it: every start, as a real adapter's, begins from it.
  defp fresh_app do
    %{
      crowd_folded: false,
      rebuilds: 0,
      opened: nil,
      view: "home",
      status_text: "Ready",
      scrolled: false,
      name_value: "",
      revealed: MapSet.new(),
      menu_open: false,
      hung_until: nil,
      requests: @requests,
      attached_text: "Attached: none",
      answer_text: "Answer: none",
      size: "Small",
      motion_text: "Motion: full",
      dialog_open: false,
      tabs: ["/"],
      tab: 0,
      history: []
    }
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

  defp variants(method, params) do
    SymphonyElixir.UiDriver.Protocol.asked_variants(method, params)
  end

  defp answer("start", %{"target" => target} = params, state) do
    if mode = params["appearance"], do: switch(state, mode)
    state = %{state | local_storage: Map.get(target, "local_storage", %{})}
    state = %{state | drawn_appearance: effective_appearance(state)}
    started = state |> Map.merge(fresh_app()) |> Map.merge(%{running: true, generation: state.generation + 1, attribute: Map.get(target, "test_id_attribute", "data-testid")})
    {{:result, %{"state" => "running", "appearance" => system_appearance(state)}}, started}
  end

  defp answer("stop", _params, state), do: {{:result, %{"state" => "stopped"}}, %{state | running: false}}
  defp answer("status", _params, %{running: false} = state), do: {{:result, %{"state" => "stopped"}}, state}

  defp answer("status", _params, state) do
    status = %{"state" => "running", "report" => %{"path" => path_of(state.view), "title" => "Fixture"}}
    {{:result, Map.merge(status, page_answer(state, page_shown(state)))}, state}
  end

  defp answer("relaunch", %{"follow_update" => true}, %{updater: %{pending: version} = updater} = state) when is_binary(version) do
    result = %{"state" => "running", "app" => "/fixture/Fixture.app", "version" => version, "build" => "2"}
    {{:result, result}, next_view(%{state | updater: %{updater | version: version, pending: nil, status: nil}}, "home")}
  end

  defp answer("relaunch", %{"follow_update" => true}, state), do: {{:error, :timeout, "the app's updater asked for no relaunch"}, state}
  defp answer("relaunch", _params, state), do: {{:result, %{"state" => "running"}}, next_view(state, "home")}

  defp answer("open", %{"location" => location}, state) when location in ["/", "/other"] do
    opened = %{next_view(state, view_at(location)) | history: [state.view | state.history]}
    {{:result, page_answer(state, page_shown(opened))}, opened}
  end

  defp answer("open", %{"location" => location}, state), do: {{:error, :not_found, "no page at #{location}"}, state}
  defp answer("open", %{"request" => %{"view" => view}}, state) when view in ["home", "other"], do: {{:result, %{}}, next_view(state, view)}
  defp answer("open", %{"request" => request}, state), do: {{:error, :not_found, "no view is named #{request["view"]}"}, state}
  defp answer("open", %{"back" => true}, %{history: []} = state), do: {{:error, :not_found, "there is no earlier page in this tab's history"}, state}

  defp answer("open", %{"back" => true}, %{history: [previous | earlier]} = state) do
    landed = %{next_view(state, previous) | history: earlier}
    {{:result, page_answer(state, page_shown(landed))}, landed}
  end

  defp answer("open", %{"component" => component, "state" => entry} = params, state) do
    if mode = params["appearance"], do: switch(state, mode)
    {{:result, %{}}, next_view(state, "catalog #{component} #{entry}")}
  end

  # Every other tool waits for the dialog's answer; the look stands for them.
  defp answer("look", _params, %{dialog_open: open} = state) when open != false,
    do: {{:error, :invalid_params, "a dialog is open: answer it with dialog first"}, state}

  defp answer("look", params, state) do
    with {:ok, tree} <- subtree(params, state) do
      frame = Map.get(params, "crop", %{"x" => 0, "y" => 0, "width" => 1280, "height" => 800})
      {width, height} = {max(round(frame["width"]), 1), max(round(frame["height"]), 1)}
      drawn_in = if state.follows_appearance, do: effective_appearance(state), else: state.drawn_appearance
      # Only a page with a storage of its own is drawn as scrolled: a load puts it back at its top.
      drawn_in = if state.theme_key && state.scrolled, do: "scrolled", else: drawn_in
      {picture, state} = write_file(state, "look", "png", blank_picture(width, height, drawn_in))
      {{:result, %{"picture" => picture, "picture_size" => %{"width" => width, "height" => height}, "pixel_density" => 1, "frame" => frame, "tree" => tree}}, state}
    end
    |> reply(state)
  end

  defp answer("find", params, state) do
    locator = Map.take(params, ~w(role name test_id text))
    matcher = {state.match, params["whole_text_only"] == true}

    with {:ok, scope} <- subtree(params, state) do
      case found_by_text_or_name(flatten([scope], state.crowd_limit), locator, matcher) do
        [] -> {:error, :not_found, "nothing matches #{inspect(locator)}"}
        found -> {{:result, found |> whole_text_first(locator["text"]) |> described(state.find_limit)}, state}
      end
    end
    |> reply(state)
  end

  defp answer("click", %{"target" => target}, state) do
    case target_key(target, state) do
      {:ok, "outside"} ->
        left = %{next_view(state, "error") | history: [state.view | state.history]}
        {{:result, state |> page_answer(page_shown(left)) |> Map.put("changed", true)}, left}

      {:ok, key} ->
        acted(clicked(key, state), state)

      refused ->
        refused
    end
    |> reply(state)
  end

  defp answer("type", %{"text" => text} = params, state) do
    with {:ok, _key} <- target_key(Map.get(params, "target", %{"point" => %{"x" => 0, "y" => 0}}), state) do
      value = if params["replace"], do: text, else: state.name_value <> text
      acted(%{state | name_value: value}, state)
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

  defp answer("scroll", %{"to" => edge} = params, state) do
    with {:ok, _key} <- scrolled_key(params, state) do
      {first, last} = if edge == "bottom", do: {"Item 21", "Item 30"}, else: {"Item 1", "Item 10"}
      revealed = Enum.reduce(21..30, state.revealed, &MapSet.put(&2, "item-#{&1}"))
      # The page's end, which a scroll of the page alone reaches.
      revealed = if edge == "bottom" and state.scrolls_page and not is_map_key(params, "target"), do: MapSet.put(revealed, "end"), else: MapSet.delete(revealed, "end")
      area = %{"x" => 0, "y" => 0, "width" => 100, "height" => 200}
      {{:result, %{"at_edge" => true, "rounds" => 2, "scroll_area" => area, "visible" => %{"first" => first, "last" => last}}}, %{state | revealed: revealed}}
    end
    |> reply(state)
  end

  defp answer("scroll", %{"lines" => lines} = params, state) do
    with {:ok, _key} <- scrolled_key(params, state) do
      {{:result, %{"moved" => %{"x" => 0, "y" => lines * 16}}}, state}
    end
    |> reply(state)
  end

  defp answer("scroll", %{"by" => distance} = params, state) do
    with {:ok, _key} <- scrolled_key(params, state) do
      {{:result, %{"moved" => Map.merge(%{"x" => 0, "y" => 0}, distance)}}, %{state | scrolled: true}}
    end
    |> reply(state)
  end

  defp answer("drag", params, state) do
    case Enum.find([target_key(params["from"], state), target_key(params["to"], state)], &match?({:error, _code, _detail}, &1)) do
      nil -> {{:result, %{"via" => "hid", "moves" => Map.get(params, "steps", 10)}}, state}
      error -> {error, state}
    end
  end

  defp answer(method, params, state) when method in ~w(scroll hover context_menu) do
    targets = for key <- ~w(target from to), Map.has_key?(params, key), do: params[key]

    keys = Enum.map(targets, &target_key(&1, state))

    case Enum.find(keys, &match?({:error, _code, _detail}, &1)) do
      nil when method == "context_menu" and keys == [{:ok, "items"}] -> {{:error, :not_found, "the right click opened no menu"}, state}
      nil when method == "context_menu" -> {{:result, %{"items" => [menu_item(state)]}}, %{state | menu_open: true}}
      nil -> {{:result, %{}}, state}
      error -> {error, state}
    end
  end

  defp answer("key", %{"key" => "Escape"}, state), do: acted(%{state | menu_open: false}, state)
  defp answer("key", _params, state), do: acted(state, state)
  defp answer("device", _params, state), do: {{:result, %{}}, state}
  defp answer("resize", %{"width" => width, "height" => height}, state), do: {{:result, %{"width" => width, "height" => height}}, state}

  defp answer("appearance", %{"mode" => mode, "local_storage" => entries}, state) do
    before = Map.new(entries, fn {key, _value} -> {key, state.local_storage[key]} end)
    stored = state.local_storage |> Map.merge(entries) |> Map.reject(fn {_key, value} -> is_nil(value) end)
    # A page whose storage changed is loaded again, at its top.
    scrolled = state.scrolled and before == entries
    {{:result, %{"mode" => mode, "stored_before" => before}}, %{state | local_storage: stored, scrolled: scrolled}}
  end

  defp answer("appearance", %{"mode" => mode} = params, state) do
    result = %{"mode" => mode, "was" => system_appearance(state)}
    switch(state, mode)
    motion = if params["reduced_motion"], do: "Motion: reduced", else: "Motion: full"
    motion = if is_map_key(params, "reduced_motion"), do: motion, else: state.motion_text
    {{:result, result}, %{state | motion_text: motion}}
  end

  defp answer("catalog_list", _params, state), do: {{:result, %{"entries" => [%{"component" => "Button", "states" => ["default", "pressed"], "sources_sha256" => String.duplicate("a", 64)}]}}, state}
  defp answer("requests", %{"root" => root}, state) when root != 1, do: {{:error, :invalid_params, "the session has 1 root, not #{root}"}, state}

  defp answer("requests", params, state) do
    {taken, held} = Enum.split_with(state.requests, &request_matches?(&1, params))
    {{:result, %{"requests" => taken, "dropped" => 0, "root" => 1}}, %{state | requests: held}}
  end

  defp answer("catalog_draw", %{"entries" => entries}, state) do
    {drawn, state} = Enum.map_reduce(entries, state, &draw_entry/2)
    {{:result, %{"drawn" => drawn}}, state}
  end

  defp answer("install", %{"build" => build, "feed" => feed}, state) do
    updater = %{version: "1.0", mode: "publish", requests: [], pending: nil, status: nil}
    {{:result, %{"installed" => build, "feed" => feed_status(updater, feed)}}, next_view(%{state | updater: updater}, "home")}
  end

  defp answer("update_feed", _params, %{updater: nil} = state), do: {{:error, :invalid_params, "no update feed is served: install with a feed first"}, state}

  defp answer("update_feed", params, %{updater: updater} = state) do
    updater = %{updater | mode: Map.get(params, "mode", updater.mode)}
    {{:result, Map.put(feed_status(updater, "feed"), "requests", Enum.reverse(updater.requests))}, %{state | updater: updater}}
  end

  defp answer("logs", _params, state), do: {{:result, %{"entries" => [%{"level" => "info", "text" => "fixture ready", "source" => "console"}]}}, state}
  defp answer("install", %{"build" => build}, state), do: {{:result, %{"installed" => build}}, state}
  defp answer("menu_bar", _params, state), do: {{:result, %{"items" => [element(state, "status-item", "menuitem", "Fixture")]}}, state}

  defp answer("upload", %{"to" => "downloads", "files" => files}, state) do
    uploaded = Enum.map(files, &%{"name" => &1["name"], "size" => byte_size(Base.decode64!(&1["content_base64"])), "path" => "Download/" <> &1["name"]})
    {{:result, %{"uploaded" => uploaded}}, state}
  end

  defp answer("upload", %{"target" => target, "files" => files}, state) do
    case target_key(target, state) do
      {:ok, key} when key in ["attach", "drop"] ->
        uploaded = Enum.map(files, &%{"name" => &1["name"], "size" => byte_size(Base.decode64!(&1["content_base64"]))})
        shown = Enum.map_join(uploaded, ", ", &"#{&1["name"]} (#{&1["size"]} bytes)")
        {{:result, %{"uploaded" => uploaded}}, %{state | attached_text: "Attached: " <> shown}}

      {:ok, key} ->
        {{:error, :invalid_params, "#{key} is not a file input or a drop zone"}, state}

      error ->
        {error, state}
    end
  end

  defp answer("dialog", _params, %{dialog_open: false} = state), do: {{:error, :not_found, "no dialog is open"}, state}

  defp answer("dialog", params, %{dialog_open: :alert} = state) do
    described = %{"type" => "alert", "message" => "Deleted"}

    case params["accept"] do
      nil -> {{:result, described}, state}
      accept -> {{:result, Map.put(described, "handled", if(accept, do: "accepted", else: "dismissed"))}, %{state | dialog_open: false, answer_text: "Answer: confirmed"}}
    end
  end

  # Confirming the delete opens an alert telling it is done, as the fixture page does.
  defp answer("dialog", params, state) do
    described = %{"type" => "confirm", "message" => "Delete the draft?"}

    case params["accept"] do
      nil -> {{:result, described}, state}
      true -> {{:result, Map.put(described, "handled", "accepted")}, %{state | dialog_open: :alert}}
      false -> {{:result, Map.put(described, "handled", "dismissed")}, %{state | dialog_open: false, answer_text: "Answer: cancelled"}}
    end
  end

  defp answer("select", %{"target" => target, "values" => values}, state) do
    options = %{"s" => "Small", "Small" => "Small", "l" => "Large", "Large" => "Large"}

    with {:ok, "size"} <- target_key(target, state),
         [] <- Enum.reject(values, &Map.has_key?(options, &1)) do
      labels = Enum.map(values, &options[&1])
      {{:result, %{"selected" => Enum.map(labels, &String.downcase(String.first(&1)))}}, %{state | size: List.last(labels)}}
    else
      {:ok, key} -> {{:error, :not_found, "#{key} is not a select"}, state}
      [_ | _] = missing -> {{:error, :not_found, "size has no option #{Enum.join(missing, ", ")}"}, state}
      error -> {error, state}
    end
  end

  defp answer("tabs", %{"action" => "select", "index" => index}, state) when index < length(state.tabs) do
    tabs_answer(%{next_view(state, view_at(Enum.at(state.tabs, index))) | tab: index})
  end

  defp answer("tabs", %{"action" => "close"} = params, %{tabs: [_one, _more | _rest]} = state) do
    tabs = List.delete_at(state.tabs, Map.get(params, "index", state.tab))
    tabs_answer(%{next_view(state, view_at(List.last(tabs))) | tabs: tabs, tab: length(tabs) - 1})
  end

  defp answer("tabs", %{"action" => "close"}, state), do: {{:error, :invalid_params, "the last tab is the app"}, state}
  defp answer("tabs", %{"action" => "select", "index" => index}, state), do: {{:error, :not_found, "there is no tab #{index}"}, state}

  defp answer("tabs", %{"action" => "new", "url" => url}, state),
    do: tabs_answer(%{next_view(state, view_at(url)) | tabs: state.tabs ++ [url], tab: length(state.tabs)})

  defp answer("tabs", _params, state), do: tabs_answer(state)

  defp answer("sample", _params, state) do
    {report, state} = write_file(state, "sample", "txt", "fixture")
    {{:result, %{"report" => report}}, state}
  end

  # What the app draws: the theme its page stores under `theme_key`, light without one, else the system's.
  defp effective_appearance(%{theme_key: nil} = state), do: system_appearance(state)
  defp effective_appearance(%{theme_key: key, local_storage: stored}), do: Map.get(stored, key, "light")

  defp system_appearance(%{desktop: desktop}), do: Agent.get(desktop, & &1)
  defp switch(%{desktop: desktop}, mode), do: Agent.update(desktop, fn _was -> mode end)

  defp request_matches?(request, params) do
    String.upcase(Map.get(params, "method", request["method"])) == request["method"] and
      Map.get(params, "path", URI.parse(request["url"]).path) == URI.parse(request["url"]).path
  end

  defp draw_entry(%{"component" => "Button", "state" => entry, "appearance" => appearance}, state) when entry in ~w(default pressed) do
    {picture, state} = write_file(state, "Button-#{entry}-#{appearance}", "png", blank_picture(20, 10, appearance))
    {%{"pictures" => [picture]}, state}
  end

  defp draw_entry(%{"component" => component, "state" => entry}, state),
    do: {%{"error" => %{"code" => "not_found", "detail" => "the catalog has no #{component} in #{entry}"}}, state}

  defp feed_status(updater, _feed), do: %{"mode" => updater.mode, "url" => "http://127.0.0.1:1/releases/latest"}

  # The fixture app's own updater: it asks the feed for the latest release and, offered a newer
  # one, installs it and asks for a relaunch.
  defp check_update(%{updater: nil} = state), do: state

  defp check_update(%{updater: updater} = state) do
    {code, status, pending} =
      case updater.mode do
        "forbidden" -> {403, "Update: forbidden", nil}
        "none" -> {200, "Update: up to date", nil}
        "publish" -> {200, "Update: installing 2.0", "2.0"}
      end

    request = %{"method" => "GET", "path" => "/releases/latest", "status" => code, "at" => "2026-12-08T00:00:00Z"}
    %{state | updater: %{updater | requests: [request | updater.requests], status: status, pending: pending}}
  end

  defp reply({{_kind, _body}, _state} = answer, _previous), do: answer
  defp reply({:error, code, detail}, state), do: {{:error, code, detail}, state}

  defp acted(now, %{tells_changes: false}), do: {{:result, %{}}, now}
  defp acted(now, before), do: {{:result, %{"changed" => now != before}}, now}

  defp page_shown(%{view: "error"}), do: %{"url" => @outside_url, "outside_app" => true, "error" => "net::ERR_NAME_NOT_RESOLVED"}
  defp page_shown(%{view: view}), do: %{"url" => "http://app.test" <> path_of(view), "title" => "Fixture"}

  defp page_answer(%{tells_page: true}, page), do: %{"page" => page}
  defp page_answer(_state, _page), do: %{}

  defp clicked("save", state), do: %{state | status_text: "Saved"}
  defp clicked("check-update", state), do: check_update(state)
  defp clicked("hang", state), do: %{state | hung_until: System.monotonic_time(:millisecond) + @hang_ms}
  defp clicked("delete", state), do: %{state | dialog_open: true}
  defp clicked("other-tab", state), do: %{state | tabs: state.tabs ++ ["/other"]}
  defp clicked("rebuild", state), do: rebuild(state)
  defp clicked("options", state), do: %{state | opened: :menu}
  defp clicked("large", state), do: %{state | opened: nil, status_text: "Large"}
  defp clicked("ask", state), do: %{state | opened: :modal}
  defp clicked("ok", state), do: %{state | opened: nil}
  defp clicked("crowd-button", state), do: %{state | crowd_folded: not state.crowd_folded}
  defp clicked(_other, state), do: state

  defp rebuild(%{clicks_rebuilt: false, rebuilds: 1} = state), do: state
  defp rebuild(state), do: %{state | rebuilds: state.rebuilds + 1}

  defp path_of("other"), do: "/other"
  defp path_of(_home_or_catalog), do: "/"

  defp view_at("/"), do: "home"
  defp view_at("/other"), do: "other"

  defp tabs_answer(state) do
    tabs = for {url, index} <- Enum.with_index(state.tabs), do: %{"index" => index, "url" => "http://fixture.test" <> url, "title" => "Fixture", "current" => index == state.tab}
    {{:result, %{"tabs" => tabs}}, state}
  end

  defp next_view(state, view), do: %{state | view: view, generation: state.generation + 1, revealed: MapSet.new(), menu_open: false}

  # One colour, the appearance's.
  defp blank_picture(width, height, appearance) do
    pixel = Map.get(%{"dark" => <<0, 0, 0, 255>>, "scrolled" => <<128, 128, 128, 255>>}, appearance, <<255, 255, 255, 255>>)
    SymphonyElixir.PngFixture.encode(width, height, :binary.copy(pixel, width * height), 1)
  end

  defp write_file(state, prefix, extension, contents) do
    name = "#{prefix}-#{System.unique_integer([:positive])}.#{extension}"
    File.mkdir_p!(state.evidence_directory)
    File.write!(Path.join(state.evidence_directory, name), contents)
    {name, %{state | files: state.files + 1}}
  end

  defp subtree(%{"within" => handle}, state) do
    with {:ok, key} <- handle_key(handle, state), do: {:ok, Enum.find(flatten(elements(state)), &(&1["handle"] == handle(state, key)))}
  end

  defp subtree(_params, state), do: {:ok, Map.put(element(state, "window", "window", "Fixture"), "children", elements(state))}

  # A scroll with no target is the page's.
  defp scrolled_key(%{"target" => target}, state), do: target_key(target, state)
  defp scrolled_key(_params, _state), do: {:ok, nil}

  defp target_key(%{"handle" => handle}, state), do: handle_key(handle, state)
  # A point on Save's frame is Save; any other point, no element of the fixture's.
  defp target_key(%{"point" => %{"x" => x, "y" => y}}, _state) do
    %{"x" => left, "y" => top, "width" => width, "height" => height} = @save_frame
    if x >= left and x <= left + width and y >= top and y <= top + height, do: {:ok, "save"}, else: {:ok, nil}
  end

  defp handle_key(handle, state) do
    case String.split(handle, ":", parts: 2) do
      [generation, key] ->
        cond do
          generation != Integer.to_string(state.generation) and state.stale_handles -> {:error, :stale, "the view changed"}
          # A broken adapter acts on whatever the old handle once named.
          generation != Integer.to_string(state.generation) -> {:ok, key}
          Enum.any?(flatten(elements(state)), &(&1["handle"] == handle(state, key))) -> {:ok, key}
          true -> {:error, :stale, "#{key} is no longer in the view"}
        end

      _other ->
        {:error, :not_found, "#{handle} is not a handle"}
    end
  end

  defp elements(%{menu_open: true} = state), do: [menu_item(state)]

  defp elements(%{view: "home"} = state) do
    items =
      for index <- 1..30 do
        key = "item-#{index}"
        visible? = index <= 10 or MapSet.member?(state.revealed, key)
        element(state, key, "listitem", "Item #{index}", visible: visible?)
      end

    [
      element(state, "save", "button", "Save", frame: @save_frame),
      element(state, "name", "textbox", textbox_name(state), value: state.name_value),
      element(state, "status", "text", nil, text: state.status_text),
      state |> element("items", "list", "Items") |> Map.put("children", items),
      element(state, "hang", "button", "Hang"),
      element(state, "attach", "other", "Attach"),
      element(state, "drop", "group", "Drop files"),
      element(state, "attached", "text", nil, text: state.attached_text),
      element(state, "delete", "button", "Delete"),
      element(state, "answer", "text", nil, text: state.answer_text),
      element(state, "size", "other", "Size", value: state.size),
      state |> element("other-tab", "link", "Other in a new tab") |> Map.merge(state.link_fields),
      state |> element("outside", "link", "Outside") |> Map.put("url", @outside_url),
      element(state, "motion", "text", nil, text: state.motion_text),
      element(state, "rebuild", "button", "Rebuilt #{state.rebuilds}"),
      element(state, "options", "button", "Options"),
      element(state, "ask", "button", "Ask"),
      crowd(state)
    ] ++ opened_elements(state) ++ updater_elements(state)
  end

  defp elements(state) do
    [
      element(state, "title", "heading", state.view),
      element(state, "end", "text", nil, text: "The end", view_state: if(MapSet.member?(state.revealed, "end"), do: "visible", else: "out_of_view"))
    ]
  end

  defp opened_elements(%{opened: :menu} = state), do: [element(state, "large", "menuitem", "Large")]
  defp opened_elements(%{opened: :modal} = state), do: [element(state, "ok", "button", "OK")]
  defp opened_elements(%{opened: nil}), do: []

  defp crowd(state) do
    lines = for index <- 1..1_800, do: element(state, "line-#{index}", "text", nil, text: "Line #{index}")
    button = element(state, "crowd-button", "button", if(state.crowd_folded, do: "Expand crowd", else: "Collapse crowd"))
    state |> element("crowd", "group", "Crowd") |> Map.put("children", lines ++ [button])
  end

  defp textbox_name(%{textbox_named_by_value: true, name_value: value}) when value != "", do: value
  defp textbox_name(_state), do: "Name"

  defp menu_item(state), do: element(state, "copy", "menuitem", "Copy")

  defp updater_elements(%{updater: nil}), do: []

  defp updater_elements(%{updater: updater} = state) do
    [
      element(state, "version", "text", nil, text: "version #{updater.version} build #{if updater.version == "1.0", do: 1, else: 2}"),
      element(state, "check-update", "button", "Check for updates"),
      element(state, "update-status", "text", nil, text: updater.status)
    ]
  end

  defp element(state, key, role, name, opts \\ []) do
    view_state = Keyword.get(opts, :view_state, if(Keyword.get(opts, :visible, true), do: "visible"))
    states = ["enabled" | List.wrap(view_state)]

    %{
      "role" => role,
      "name" => name,
      "test_id" => if(state.attribute == @marked_with, do: key, else: nil),
      "text" => Keyword.get(opts, :text, if(role in ["button", "listitem"], do: name)),
      "value" => Keyword.get(opts, :value),
      "states" => states,
      "frame" => Keyword.get(opts, :frame, %{"x" => 0, "y" => 0, "width" => 100, "height" => 20}),
      "handle" => handle(state, key)
    }
  end

  # The first limit elements found, and more when others matched too; limit nil describes them
  # all, a broken adapter.
  defp described(found, nil), do: %{"elements" => found}

  defp described(found, limit) do
    case Enum.split(found, limit) do
      {elements, []} -> %{"elements" => elements}
      {elements, _others} -> %{"elements" => elements, "more" => true}
    end
  end

  defp handle(state, key), do: "#{state.generation}:#{key}"

  defp flatten(elements, limit \\ nil), do: Enum.flat_map(elements, &[&1 | flatten(children(&1, limit), limit)])

  defp children(element, nil), do: Map.get(element, "children", [])
  defp children(element, limit), do: element |> Map.get("children", []) |> Enum.take(limit)

  defp matches?(element, locator, {match, whole_text_only?}) do
    Enum.all?(locator, fn
      {"text", text} when not whole_text_only? -> contains?(element["text"], text)
      {field, value} -> same?(element[field], value, match)
    end)
  end

  # A text no element has is a name's: the whole one, else a part of it.
  defp found_by_text_or_name(elements, locator, {match, whole_text_only?} = matcher) do
    by_name = Map.delete(locator, "text")
    named = fn same? -> Enum.filter(elements, &(matches?(&1, by_name, matcher) and same?.(&1["name"]))) end

    case Enum.filter(elements, &matches?(&1, locator, matcher)) do
      [] when is_map_key(locator, "text") and not is_map_key(locator, "name") and not whole_text_only? ->
        with [] <- named.(&same?(&1, locator["text"], match)), do: named.(&contains?(&1, locator["text"]))

      found ->
        found
    end
  end

  defp contains?(said, text), do: is_binary(said) and String.contains?(as_read(said), as_read(text))

  defp whole_text_first(found, nil), do: found
  defp whole_text_first(found, text), do: Enum.sort_by(found, &{&1["text"] != text, as_read(&1["text"] || "") != as_read(text), String.length(&1["text"] || "")})

  defp as_read(text), do: text |> String.downcase() |> String.split() |> Enum.join(" ")

  defp same?(found, wanted, :exact), do: found == wanted
  defp same?(found, wanted, :prefix), do: is_binary(found) and String.starts_with?(found, wanted)
end
