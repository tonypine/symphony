defmodule SymphonyElixir.UiAdapterConformance do
  @moduledoc """
  The UI driver conformance cases, written against the protocol through
  `SymphonyElixir.UiDriver.Session`, the client the QA tools use. `test/ui_adapters/conformance`
  runs them against a real adapter (`mix ui_adapters.conformance <adapter>`); the ordinary test
  run runs them against the fake adapter's fixture app.

  Every adapter's fixture provides the same app (see
  `SymphonyElixir.UiDriver.FakeAdapter.FixtureApp`): at the `home` view a button Save (test id
  `save`), a textbox Name (`name`), a text `status` reading Ready, then Saved once Save is
  clicked, a list `items` of Item 1 to Item 30 taller than the view, and a button Hang (`hang`)
  that blocks the app for longer than two seconds; and an `other` view. A web fixture marks its
  elements with `data-cy`. A fixture whose adapter declares `ui_install` names a `build`, and one
  whose adapter declares `ui_open.catalog` names a `catalog_entry` (`component`, `state`).

  Each case raises `ExUnit.AssertionError` when the adapter does not conform.
  """

  import ExUnit.Assertions

  alias SymphonyElixir.UiDriver.{Adapter, Capabilities, Element, Protocol, Session}

  @call_timeout_ms 30_000
  @bounded_timeout_ms 2_000
  @settle_ms 5_000

  @type context :: %{
          adapter: String.t(),
          platform: String.t(),
          connect: Session.connect(),
          fixture: map(),
          capabilities: Capabilities.t(),
          evidence_directory: Path.t()
        }

  @doc "The context `mix ui_adapters.conformance` hands the suite through the environment."
  def context_from_environment do
    adapter = System.get_env("UI_ADAPTER") || raise "run the conformance suite with mix ui_adapters.conformance <adapter>"
    folder = System.fetch_env!("UI_ADAPTER_DIRECTORY")
    {:ok, fixture} = Adapter.fixture(folder, System.get_env("UI_ADAPTER_FIXTURE", Adapter.default_fixture()))
    {:ok, capabilities} = Capabilities.load(Adapter.capabilities_path(folder))
    evidence_directory = Path.join(System.tmp_dir!(), "ui-conformance-#{adapter}-#{System.unique_integer([:positive])}")
    File.mkdir_p!(evidence_directory)

    %{
      adapter: adapter,
      platform: Adapter.platform(adapter),
      connect: Adapter.connect(folder, evidence_directory),
      fixture: fixture,
      capabilities: capabilities,
      evidence_directory: evidence_directory
    }
  end

  @doc "The groups after core, in the order the suite runs them."
  def groups, do: Protocol.groups() -- ["core"]

  @doc "The core verbs on the home view, from `start` to `stop`."
  def core_verbs(context) do
    session = open!(context)

    try do
      assert Session.hello(session).capabilities == context.capabilities, "hello's capabilities differ from capabilities.json"
      assert %{"state" => "running"} = start!(session, context, context.fixture["target"])
      call!(session, "open", %{"location" => context.fixture["views"]["home"]})

      look = call!(session, "look", %{})
      assert File.regular?(Path.join(context.evidence_directory, look["picture"])), "look's picture is not under UI_EVIDENCE_DIR"
      element!(look["tree"])

      save = find!(session, %{"test_id" => "save"})
      assert {save.role, save.name, save.test_id} == {:button, "Save", "save"}
      assert find!(session, %{"role" => "button", "name" => "Save"}).role == :button

      status = find!(session, %{"test_id" => "status"})
      assert read!(session, status).text == "Ready"
      call!(session, "click", %{"target" => %{"handle" => save.handle}})

      settle!(fn -> read!(session, status).text == "Saved" end, "status never read Saved after Save was clicked", fn ->
        click_diagnosis(session, context, save, status)
      end)

      name = find!(session, %{"test_id" => "name"})
      call!(session, "type", %{"target" => %{"handle" => name.handle}, "text" => "Ada", "replace" => true})
      settle!(fn -> read!(session, name).value == "Ada" end, "Name never held the typed text")
      call!(session, "key", %{"key" => "Tab"})

      items = find!(session, %{"test_id" => "items"})
      call!(session, "scroll", %{"target" => %{"handle" => items.handle}, "y" => 200})
      last = find!(session, %{"name" => "Item 30"})
      call!(session, "scroll", %{"reveal" => last.handle})
      settle!(fn -> :visible in read!(session, last).states end, "Item 30 was not shown after scrolling to it")
      assert element!(call!(session, "look", %{"within" => items.handle})["tree"]).role == :list

      assert %{"state" => "running"} = call!(session, "status", %{})
      assert %{"state" => "stopped"} = call!(session, "stop", %{})
      :ok
    after
      Session.close(session)
    end
  end

  @doc """
  A web adapter reads test ids from the target's `test_id_attribute`: with `data-cy` it finds the
  fixture's Save by test id; with the default attribute it finds nothing. Other platforms have one
  test id attribute, checked by the core verbs.
  """
  def test_id_attribute(%{platform: "web"} = context) do
    target = Map.put(context.fixture["target"], "test_id_attribute", "data-cy")

    with_app(context, target, fn session ->
      assert find!(session, %{"test_id" => "save"}).test_id == "save"
    end)

    with_app(context, Map.delete(target, "test_id_attribute"), fn session ->
      assert {:error, %{code: :not_found}} = Session.call(session, "find", %{"test_id" => "save"}, @call_timeout_ms)
    end)
  end

  def test_id_attribute(_context), do: :ok

  @doc "Every tool of one group: what the adapter supports works, what it declares unsupported answers `gap`."
  def group(context, group) do
    with_app(context, fn session ->
      for tool <- Capabilities.group_tools(group), do: conform(session, context, tool)
    end)
  end

  defp conform(session, context, tool) do
    result = exercise(session, context, tool)

    case Capabilities.status(context.capabilities, tool) do
      {:unsupported, _reason} -> assert_gap(tool, result)
      status -> check(tool, status, ok!(tool, result), context)
    end
  end

  @doc "A handle from before a view change is `stale`, never quietly found again."
  def stale_handle(context) do
    with_app(context, fn session ->
      save = find!(session, %{"test_id" => "save"})
      call!(session, "open", %{"location" => context.fixture["views"]["other"]})

      result = Session.call(session, "click", %{"target" => %{"handle" => save.handle}}, @call_timeout_ms)
      assert match?({:error, %{code: :stale}}, result), "a handle from before the view changed was not stale: #{inspect(result)}"
    end)
  end

  @doc "A call to a hung app ends within its bound as a `timeout`, and the session lives on."
  def bounded_timeout(context) do
    with_app(context, fn session ->
      call!(session, "click", %{"target" => %{"handle" => find!(session, %{"test_id" => "hang"}).handle}})
      started = System.monotonic_time(:millisecond)
      assert {:error, %{code: :timeout}} = Session.call(session, "look", %{}, @bounded_timeout_ms)
      assert System.monotonic_time(:millisecond) - started < @bounded_timeout_ms + 1_000, "the timeout was not bounded"
      assert Process.alive?(session), "the session ended at a timeout"
    end)
  end

  @doc "Every tool the adapter declares unsupported answers `gap` with its reason."
  def declared_gaps(context) do
    unsupported = for %{tool: tool, status: :unsupported} <- Capabilities.gaps(context.capabilities), do: tool

    with_app(context, fn session ->
      for tool <- unsupported, do: assert_gap(tool, exercise(session, context, tool))
    end)
  end

  defp exercise(session, context, tool) do
    {method, params} = request(session, context, tool)
    Session.call(session, method, params, @call_timeout_ms)
  end

  defp request(session, _context, "ui_drag") do
    [from, to] = Enum.map(["Item 1", "Item 3"], &find!(session, %{"name" => &1}))
    {"drag", %{"from" => %{"handle" => from.handle}, "to" => %{"handle" => to.handle}, "hold_ms" => 200, "steps" => 10}}
  end

  defp request(session, _context, "ui_hover"), do: {"hover", %{"target" => save_target(session), "hold_ms" => 100}}
  defp request(session, _context, "ui_context_menu"), do: {"context_menu", %{"target" => save_target(session)}}
  defp request(_session, _context, "ui_resize"), do: {"resize", %{"width" => 800, "height" => 600}}
  defp request(_session, _context, "ui_appearance"), do: {"appearance", %{"mode" => "dark"}}
  defp request(_session, _context, "ui_device"), do: {"device", %{"appearance" => "dark"}}
  defp request(_session, context, "ui_install"), do: {"install", %{"build" => Map.get(context.fixture, "build", "main")}}
  defp request(_session, _context, "ui_look.crop"), do: {"look", %{"crop" => %{"x" => 0, "y" => 0, "width" => 100, "height" => 100}}}
  defp request(_session, _context, "ui_look.app_report"), do: {"look", %{"app_report" => true}}
  defp request(_session, _context, "ui_sample"), do: {"sample", %{"seconds" => 1}}

  defp request(_session, context, "ui_open.catalog") do
    {"open", Map.get(context.fixture, "catalog_entry", %{"component" => "Button", "state" => "default"})}
  end

  defp request(_session, _context, tool) when tool in ~w(ui_catalog_list ui_requests ui_logs ui_relaunch ui_menu_bar) do
    {Enum.find(Protocol.methods(), &(Protocol.tool(&1) == tool)), %{}}
  end

  defp check("ui_resize", :supported, result, _context), do: assert(result == %{"width" => 800, "height" => 600})
  defp check("ui_appearance", _status, result, _context), do: assert(result["mode"] == "dark")
  defp check("ui_catalog_list", _status, result, _context), do: assert(result["entries"] != [], "the fixture's catalog is empty")
  defp check("ui_relaunch", _status, result, _context), do: assert(result["state"] == "running")
  defp check("ui_install", _status, result, context), do: assert(result["installed"] == context.fixture["build"])
  defp check("ui_look.app_report", _status, result, _context), do: element!(result["tree"])
  defp check("ui_look.crop", _status, result, context), do: assert_file(context, result["picture"])
  defp check("ui_sample", _status, result, context), do: assert_file(context, result["report"])
  defp check(tool, _status, result, _context) when tool in ~w(ui_context_menu ui_menu_bar), do: Enum.each(result["items"], &element!/1)
  defp check(_tool, _status, _result, _context), do: :ok

  defp assert_file(context, path), do: assert(File.regular?(Path.join(context.evidence_directory, path)), "#{path} is not under UI_EVIDENCE_DIR")

  defp assert_gap(tool, result) do
    assert match?({:error, %{code: :gap}}, result), "#{tool} is declared unsupported but did not answer gap: #{inspect(result)}"
    {:error, %{detail: detail}} = result
    assert detail != "", "#{tool}'s gap gives no reason"
  end

  defp ok!(_tool, {:ok, answer}), do: answer
  defp ok!(tool, result), do: flunk("#{tool} is declared but failed: #{inspect(result)}")

  defp with_app(context, target \\ nil, fun) do
    session = open!(context)

    try do
      start!(session, context, target || context.fixture["target"])
      call!(session, "open", %{"location" => context.fixture["views"]["home"]})
      fun.(session)
      :ok
    after
      Session.call(session, "stop", %{}, @call_timeout_ms)
      Session.close(session)
    end
  end

  defp open!(context) do
    assert {:ok, session} = Session.open(context.connect), "the adapter did not open a session"
    assert Session.hello(session).adapter == context.adapter
    session
  end

  # A start that times out names where the adapter got to: the last lines of each log it keeps
  # under the evidence directory (adapters/macos-appium: its stages, xcodebuild's and the runner's
  # output, the Appium server's log).
  defp start!(session, context, target) do
    params = %{"target" => target}

    case Session.call(session, "start", params, @call_timeout_ms) do
      {:ok, result} -> result
      {:error, %{code: :timeout} = error} -> flunk(Enum.join(["start #{inspect(params)} failed: #{inspect(error)}" | adapter_log_tails(context.evidence_directory)], "\n"))
      {:error, error} -> flunk("start #{inspect(params)} failed: #{inspect(error)}")
    end
  end

  @log_tail_lines 25

  @doc """
  The last lines of each log the newest adapter process kept under `evidence_directory/adapter-logs`
  (its `.log` files and the `.txt` output in its result bundles), one block per file, oldest first.
  """
  @spec adapter_log_tails(Path.t()) :: [String.t()]
  def adapter_log_tails(evidence_directory) do
    case evidence_directory |> Path.join("adapter-logs/*") |> Path.wildcard() |> Enum.max(fn -> nil end) do
      nil ->
        ["the adapter kept no logs under #{evidence_directory}/adapter-logs"]

      newest ->
        for file <- Path.wildcard(Path.join(newest, "**/*.{log,txt}")) |> Enum.sort_by(&File.stat!(&1, time: :posix).mtime) do
          lines = file |> File.read!() |> String.split("\n", trim: true) |> Enum.take(-@log_tail_lines)
          Enum.join(["--- #{Path.relative_to(file, evidence_directory)} (last #{length(lines)} lines)" | lines], "\n")
        end
    end
  end

  defp call!(session, method, params) do
    case Session.call(session, method, params, @call_timeout_ms) do
      {:ok, result} -> result
      {:error, error} -> flunk("#{method} #{inspect(params)} failed: #{inspect(error)}")
    end
  end

  defp find!(session, locator) do
    %{"elements" => [first | _rest]} = call!(session, "find", locator)
    element!(first)
  end

  defp read!(session, %Element{handle: handle}), do: element!(call!(session, "read", %{"handle" => handle})["element"])

  defp save_target(session), do: %{"handle" => find!(session, %{"test_id" => "save"}).handle}

  defp element!(wire) do
    case Element.from_wire(wire) do
      {:ok, element} -> element
      {:error, {:invalid, message}} -> flunk("not a protocol element: #{message}")
    end
  end

  defp settle!(check, message, diagnosis \\ fn -> nil end, waited \\ 0) do
    cond do
      check.() ->
        :ok

      waited >= @settle_ms ->
        flunk(Enum.join(Enum.reject([message, diagnosis.()], &is_nil/1), "\n"))

      true ->
        Process.sleep(100)
        settle!(check, message, diagnosis, waited + 100)
    end
  end

  # Where a click that changed nothing went: Save's frame against the screen and the status as it
  # reads now, with a picture of the screen under UI_EVIDENCE_DIR.
  defp click_diagnosis(session, context, save, status) do
    status_now = Session.call(session, "read", %{"handle" => status.handle}, @call_timeout_ms)

    screen =
      case Session.call(session, "look", %{}, @call_timeout_ms) do
        {:ok, look} ->
          under = look["tree"] |> element!() |> elements_at(center(save.frame)) |> Enum.map_join(", ", &"#{&1.role} #{&1.test_id || &1.name} #{inspect(&1.frame)}")
          "the screen #{look["width"]}x#{look["height"]}, its picture #{Path.join(context.evidence_directory, look["picture"])}, at Save's center: #{under}"

        error ->
          "look failed: #{inspect(error)}"
      end

    "Save's frame #{inspect(save.frame)}, the status now #{inspect(status_now)}, #{screen}"
  end

  defp center({x, y, width, height}), do: {x + width / 2, y + height / 2}

  # Every element whose frame holds the point, outermost first.
  defp elements_at(%Element{frame: {x, y, width, height}} = element, {px, py} = point) do
    inside = px >= x and px <= x + width and py >= y and py <= y + height
    if(inside, do: [element], else: []) ++ Enum.flat_map(element.children, &elements_at(&1, point))
  end
end
