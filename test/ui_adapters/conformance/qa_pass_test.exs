defmodule SymphonyElixir.UiAdapters.QaPassHelpers do
  def say(line), do: IO.puts("QA-PASS #{DateTime.to_iso8601(DateTime.utc_now())} #{line}")

  def appearance do
    case System.cmd("defaults", ["read", "-g", "AppleInterfaceStyle"], stderr_to_stdout: true) do
      {"Dark" <> _rest, 0} -> "dark"
      _unset -> "light"
    end
  end
end

defmodule SymphonyElixir.UiAdapters.QaPassTest do
  # Scratch, never merged: a whole stepped QA pass of the Mac app on ci-macos, through the real steps, driver,
  # sessions and adapter. Only the agent's turns are scripted.
  use SymphonyElixir.TestSupport

  import SymphonyElixir.UiAdapters.QaPassHelpers

  alias SymphonyElixir.Config.Runs.Run
  alias SymphonyElixir.Config.Schema.Phases
  alias SymphonyElixir.QaAgent.Steps
  alias SymphonyElixir.RepoManifest
  alias SymphonyElixir.RepoManifest.Product
  alias SymphonyElixir.Runner.{QaStepDriver, QaSteps, QaTarget, UiSessions, UiTools}
  alias SymphonyElixir.StorePassServices
  alias SymphonyElixir.TicketEvents
  alias SymphonyElixir.UiAdapterConformance
  alias SymphonyElixir.UiDriver.{Adapter, Session}
  alias SymphonyElixir.UiDriver.FakeAdapter.FixtureApp

  @moduletag :ui_tools_exercise
  @moduletag timeout: 7_200_000
  @issue_id "issue-qa-pass"

  defmodule ScriptedAgent do
    alias SymphonyElixir.Runner.UiSessions
    import SymphonyElixir.UiAdapters.QaPassHelpers

    def start_session(_worktree, opts), do: {:ok, opts}
    def stop_session(_session), do: :ok

    def run_turn(opts, prompt, _issue, _turn) do
      [_, id] = Regex.run(~r/This turn is the `([a-z0-9_]+)` step/, prompt)
      started = System.monotonic_time(:millisecond)
      handed = Regex.scan(~r/[^\n]*(?:PID|stays? open|launched the app anew)[^\n]*/, prompt) |> Enum.map_join(" | ", &hd/1) |> String.slice(0, 700)
      say("turn #{id} begins; told: #{handed}")

      answer =
        try do
          turn(id, opts[:pass])
        rescue
          error -> judged([{:error, Exception.message(error)}], "the turn's script runs")
        end

      say("turn #{id} ends after #{System.monotonic_time(:millisecond) - started} ms: #{inspect(answer, limit: :infinity, printable_limit: 600)}")
      give(id, answer, opts)
      {:ok, %{session_id: "session-#{id}"}}
    end

    defp give("review", verdict, opts) do
      %{"success" => true} = UiSessions.call_tool(opts[:pass], "qa_verdict", verdict)
      send(opts[:qa_verdict_sink], {:qa_verdict, UiSessions.take_verdict(opts[:pass])})
    end

    defp give(id, answer, opts), do: File.write!(Path.join(opts[:agent_tmp_dir], "symphony-step-answer-#{id}.json"), Jason.encode!(answer))

    defp turn("plan", _pass) do
      walk = for step <- 1..9, do: %{step: step, where: "the app", do: "see the step", expect: "it shows", screenshots: ["step-#{step}"]}
      %{needs_app: true, walk: walk, screens: [%{screen: "Home", where: "the main window", why: "scratch"}]}
    end

    defp turn("review", _pass) do
      steps = for step <- 1..9, do: %{"name" => "Step #{step}", "status" => "pass", "details" => "scripted"}
      %{"verdict" => "pass", "summary" => "The scripted pass ended.", "steps" => steps}
    end

    defp turn("walk_1" <> _run, pass), do: both(pass, "home", fn -> [wait(pass, %{"test_id" => "slot-card-1"}), pulses(pass, %{"test_id" => "slot-card-1"})] end)

    defp turn("walk_2" <> _run, pass) do
      both(pass, "ticket", fn ->
        [click(pass, %{"test_id" => "queue-row-TP-1590"}), wait(pass, %{"test_id" => "breadcrumb"}), names(pass, "ticket-page")]
      end)
    end

    defp turn("walk_3" <> _run, pass), do: both(pass, "settings", fn -> [click(pass, %{"test_id" => "sidebar-settings"}), selected(pass, "sidebar-settings")] end)

    defp turn("walk_4" <> _run, pass) do
      answer =
        both(pass, "sheet", fn ->
          [
            click(pass, %{"test_id" => "sidebar-repos"}),
            selected(pass, "sidebar-repos"),
            names(pass, "repos"),
            click(pass, %{"role" => "button", "name" => "Add Repo…"}),
            wait(pass, %{"role" => "dialog"})
          ]
        end)

      call(pass, "ui_key", %{"key" => "Escape"})
      answer
    end

    defp turn("walk_5" <> _run, pass) do
      answer =
        both(pass, "status-menu", "screen", fn ->
          {_ok, %{"items" => items}} = with {:error, _why} <- call(pass, "ui_menu_bar", %{}), do: {:error, %{"items" => []}}
          item = Enum.find(items, &String.starts_with?(to_string(&1["name"]), "Symphony"))
          [if(item, do: click(pass, %{"handle" => item["handle"]}), else: {:error, "no status item among #{inspect(Enum.map(items, & &1["name"]))}"})]
        end)

      call(pass, "ui_key", %{"key" => "Escape"})
      answer
    end

    # Home is where a launch opens the app, and not where the steps before left it.
    defp turn("walk_6" <> _run, pass) do
      look(pass, "home-without-going-there-#{System.unique_integer([:positive])}")
      judged([wait(pass, %{"test_id" => "slot-card-1", "timeout_ms" => 3_000})], "Home shows without going there")
    end

    # SY-46's clicks: Home, then the Journal, at once and once Home's help shows under the pointer.
    defp turn("walk_7" <> _run, pass) do
      results =
        for rest <- [0, 2_500], number <- 1..15 do
          home = click(pass, %{"test_id" => "sidebar-home"})
          at_home = selected(pass, "sidebar-home")
          Process.sleep(rest)
          if rest > 0 and number == 1, do: look(pass, "help-under-the-pointer", "screen")
          started = System.monotonic_time(:millisecond)
          journal = click(pass, %{"test_id" => "sidebar-journal"})
          took = System.monotonic_time(:millisecond) - started
          there = selected(pass, "sidebar-journal")
          say("click rest=#{rest} n=#{number} home=#{inspect(home)} shown=#{inspect(at_home)} journal=#{inspect(journal)} in #{took} ms shown=#{inspect(there)}")
          there
        end

      judged(results, "each click on the Journal opens it")
    end

    defp turn("walk_8" <> _run, pass) do
      open = fn appearance -> call(pass, "ui_open", %{"component" => "button", "state" => "button-primary", "window" => %{"width" => 900, "height" => 600}, "appearance" => appearance}) end

      results =
        for appearance <- ["light", "dark"] do
          opened = open.(appearance)
          say("running beside each other: #{processes()}")
          [opened, look(pass, "gallery-#{appearance}"), look(pass, "gallery-beside-the-app-#{appearance}", "screen")]
        end

      judged(List.flatten(results), "the Gallery opens beside the app")
    end

    defp turn("walk_9" <> _run, pass), do: both(pass, "home-after-the-gallery", fn -> [click(pass, %{"test_id" => "sidebar-home"}), wait(pass, %{"test_id" => "slot-card-1"})] end)
    defp turn(_design_check, pass), do: judged([look(pass, "design")], "the design")

    # What `show` brings up, then the other appearance and back, with it open.
    defp both(pass, name, picture \\ "window", show) do
      shown = show.()
      first = appearance()
      other = if first == "dark", do: "light", else: "dark"
      pictures = [look(pass, "#{name}-#{first}", picture)]

      switched =
        for mode <- [other, first] do
          asked = call(pass, "ui_appearance", %{"mode" => mode})
          [asked, look(pass, "#{name}-switched-to-#{mode}", picture), if(appearance() == mode, do: :ok, else: {:error, "the Mac is not #{mode}"})]
        end

      judged(List.flatten([shown, pictures, switched]), "#{name} shows, and is drawn again in both appearances")
    end

    defp judged(results, expected) do
      wrong = for {:error, why} <- results, do: inspect(why, printable_limit: 400)

      %{
        status: if(wrong == [], do: "pass", else: "fail"),
        expected: expected,
        actual: if(wrong == [], do: "it does", else: Enum.join(wrong, "; ")),
        details: "fixture: home-queue-drag; #{processes()}",
        evidence: []
      }
    end

    defp click(pass, target), do: pass |> call("ui_click", %{"target" => target}) |> brief()
    defp wait(pass, element), do: pass |> call("ui_wait_for", element) |> brief()

    defp brief({:ok, _answer}), do: :ok
    defp brief(error), do: error

    defp selected(pass, test_id, tries \\ 12) do
      states = states(call(pass, "ui_find", %{"test_id" => test_id}))

      cond do
        "selected" in states -> :ok
        tries > 0 -> Process.sleep(250) && selected(pass, test_id, tries - 1)
        true -> {:error, "#{test_id} is not selected: #{inspect(states)}"}
      end
    end

    defp states({:ok, answer}), do: answer |> element() |> Map.get("states") |> List.wrap()
    defp states({:error, why}), do: [why]
    defp element(answer), do: List.first(answer["elements"] || []) || answer["element"] || %{}

    defp pulses(pass, element) do
      {:ok, found} = call(pass, "ui_find", element)
      frame = element(found)["frame"]

      bytes =
        for number <- 1..4 do
          picture = look(pass, "pulse-#{number}", "crop", frame)
          Process.sleep(300)
          with {:ok, path} <- picture, do: File.read!(path)
        end

      say("pulse: #{bytes |> Enum.uniq() |> length()} different pictures of 4")
      if bytes |> Enum.uniq() |> length() > 1, do: :ok, else: {:error, "nothing moves in #{inspect(element)}"}
    end

    defp names(pass, name) do
      with {:ok, answer} <- call(pass, "ui_look", %{"target" => "window"}) do
        File.write!(Path.join(kept(), "#{name}.json"), Jason.encode!(answer["tree"] || answer, pretty: true))
        :ok
      end
    end

    # A picture kept under a name of its own, beside the pass's evidence.
    defp look(pass, name, target \\ "window", crop \\ nil) do
      with {:ok, answer} <- call(pass, "ui_look", Map.reject(%{"target" => target, "crop" => crop}, &is_nil(elem(&1, 1)))) do
        from = Path.join(UiSessions.evidence_directory(pass), answer["picture"])
        to = Path.join(kept(), "#{name}.png")
        File.cp!(from, to)
        {:ok, to}
      end
    end

    defp kept, do: System.fetch_env!("QA_PASS_KEPT")

    defp call(pass, tool, arguments) do
      %{"output" => output, "success" => success} = UiSessions.call_tool(pass, tool, arguments)

      case Jason.decode(output) do
        {:ok, answer} when success -> {:ok, answer}
        _failed -> {:error, "#{tool} #{inspect(arguments)}: #{String.slice(output, 0, 500)}"}
      end
    end

    # What the whole pass did not show: a ticket page with its chips, and the menu bar item's own menu.
    def shows_the_rest(pass) do
      settings = %{"environment" => "fixture", "api_fixtures" => "ticket-page", "appearance" => "light", "ticket" => "TP-1244"}
      opened = call(pass, "ui_start_app", %{"product" => "mac-app", "window" => "minimum", "settings" => settings})

      ticket =
        both(pass, "ticket-with-chips", fn ->
          [wait(pass, %{"test_id" => "breadcrumb"}), names(pass, "ticket-with-chips")]
        end)

      menu = both(pass, "status-item-menu", "screen", fn -> [open_status_menu(pass)] end)
      call(pass, "ui_key", %{"key" => "Escape"})

      anew =
        for mode <- ["dark", "light"] do
          asked = call(pass, "ui_appearance", %{"mode" => mode})
          results = [asked, open_status_menu(pass), look(pass, "status-item-menu-opened-in-#{mode}", "screen")]
          call(pass, "ui_key", %{"key" => "Escape"})
          results
        end

      [judged([opened], "the app opens"), ticket, menu, judged(List.flatten(anew), "the menu opened after a switch")]
    end

    # The item furthest right: the app's menus are at the menu bar's left.
    defp open_status_menu(pass) do
      with {:ok, %{"items" => items}} <- call(pass, "ui_menu_bar", %{}) do
        say("menu bar: #{inspect(for item <- items, do: {item["name"], round(item["frame"]["x"])})}")
        item = Enum.max_by(items, & &1["frame"]["x"])
        click(pass, %{"handle" => item["handle"]})
      end
    end

    def processes do
      {list, _status} = System.cmd("pgrep", ["-lx", "SymphonyBar|SymphonyGallery"])
      "processes: " <> (list |> String.split("\n", trim: true) |> Enum.join(", "))
    end
  end

  @tag :the_rest
  test "what the whole pass did not show" do
    adapter = UiAdapterConformance.context_from_environment()
    workspace = File.cwd!()
    before = appearance()
    evidence = System.get_env("QA_PASS_DRY", adapter.evidence_directory)
    {:ok, pass} = UiSessions.start_link(sessions(manifest(workspace), workspace, evidence, adapter.connect))
    answers = ScriptedAgent.shows_the_rest(pass)
    for answer <- answers, do: say("the rest: #{inspect(answer, printable_limit: 900)}")
    closed = UiSessions.close(pass)
    say("closed: faults #{inspect(closed.faults)}; #{ScriptedAgent.processes()}; the Mac is #{appearance()}, was #{before}")
    assert appearance() == before
    assert Enum.all?(answers, &(&1.status == "pass"))
  end

  test "a whole pass" do
    adapter = UiAdapterConformance.context_from_environment()
    workspace = File.cwd!()
    manifest = manifest(workspace)
    before = appearance()
    say("the Mac is #{before}; the clone: #{inspect(clone(workspace))}")
    evidence = System.get_env("QA_PASS_DRY", adapter.evidence_directory)
    {:ok, pass} = UiSessions.start_link(sessions(manifest, workspace, evidence, adapter.connect))

    product = Enum.find(manifest.products, &(&1.name == "mac-app"))
    job = QaTarget.read(job(), product)
    say("target #{inspect(job.qa_target)}")

    context = %{
      ui_sessions: pass,
      manifest: manifest,
      workspace: workspace,
      host: :macos,
      base_branch: "main",
      spec: %{},
      run_id: "qa-pass",
      evidence_folder: evidence,
      agent_socket: nil,
      walker: self()
    }

    base_evidence = evidence <> ".qa-base"
    File.mkdir_p!(Path.join(base_evidence, "adapter-logs"))
    kept_tmp_dir = Application.fetch_env!(:symphony_elixir, :kept_tmp_dir)
    base_connect = Adapter.connect(System.fetch_env!("UI_ADAPTER_DIRECTORY"), base_evidence, kept_tmp_dir)

    open_base = fn checkout, base_manifest ->
      say("the base opens at #{checkout}; #{ScriptedAgent.processes()}")

      UiSessions.start([owner: self()] ++ sessions(on_mac(base_manifest || manifest), checkout, base_evidence, base_connect))
    end

    options = context |> QaSteps.driver_options(job, "mac-app") |> Keyword.merge(open_base: open_base, close_base: &UiSessions.close/1)
    {:ok, driver} = QaStepDriver.start_link(options)
    tmp_dir = Path.join(System.tmp_dir!(), "qa-pass-steps")
    File.mkdir_p!(tmp_dir)

    result =
      Steps.run(ScriptedAgent, job, workspace, Config.settings!(), Phases.default_qa_steps("macos_app"),
        qa_tmp_dir: tmp_dir,
        qa_evidence_folder: evidence,
        qa_driver: driver,
        qa_driver_module: QaStepDriver,
        qa_tools: UiTools.tool_names(),
        qa_pass_services: StorePassServices,
        qa_parent: nil,
        qa_session_options: [pass: pass]
      )

    say("the pass: #{inspect(result, limit: :infinity, printable_limit: 1_500)}")

    for event <- @issue_id |> TicketEvents.query(types: ["step.started", "step.completed"], limit: 500) |> Enum.sort_by(& &1.seq) do
      payload = Map.take(event.payload, [:step_id, :outcome, :duration_ms, :reason, :reason_detail])
      say("event #{event.at} #{event.type} #{inspect(payload, limit: :infinity, printable_limit: 800)}")
    end

    fresh_launches(pass)
    closed = UiSessions.close(pass)
    say("closed: faults #{inspect(closed.faults)}; #{ScriptedAgent.processes()}; the Mac is #{appearance()}, was #{before}")
    say("the clone after: #{inspect(clone(workspace))}")
    assert appearance() == before
    assert ScriptedAgent.processes() == "processes: "
  end

  # A runner that dies in the middle of a pass, with the Mac switched.
  test "a pass cut off" do
    adapter = UiAdapterConformance.context_from_environment()
    workspace = File.cwd!()
    before = appearance()
    other = if before == "dark", do: "light", else: "dark"

    {:ok, pass} =
      UiSessions.start(sessions(manifest(workspace), workspace, adapter.evidence_directory, adapter.connect))

    assert %{"success" => true} = UiSessions.call_tool(pass, "ui_start_app", start(other))
    say("cut off: the Mac is #{appearance()}, was #{before}; #{ScriptedAgent.processes()}")
    assert appearance() == other
    killed = System.monotonic_time(:millisecond)
    Process.exit(pass, :kill)
    assert put_back_within(fn -> appearance() == before and ScriptedAgent.processes() == "processes: " end)
    say("cut off: put back and closed after #{System.monotonic_time(:millisecond) - killed} ms: the Mac is #{appearance()}; #{ScriptedAgent.processes()}")
  end

  defp put_back_within(holds?, tries \\ 240) do
    cond do
      holds?.() -> true
      tries > 0 -> Process.sleep(250) && put_back_within(holds?, tries - 1)
      true -> false
    end
  end

  defp start(appearance),
    do: %{"product" => "mac-app", "window" => "minimum", "settings" => %{"environment" => "fixture", "api_fixtures" => "home-queue-drag", "appearance" => appearance, "page" => "overview"}}

  # What each step would pay for a launch of its own, beside handing the open app on.
  defp fresh_launches(pass) do
    time = fn what, arguments ->
      started = System.monotonic_time(:millisecond)
      %{"success" => success} = UiSessions.call_tool(pass, "ui_start_app", arguments)
      say("#{what}: #{System.monotonic_time(:millisecond) - started} ms, #{success}")
    end

    for number <- 1..4 do
      UiSessions.call_tool(pass, "ui_stop_app", %{})
      time.("fresh launch #{number}", start("light"))
      time.("handed on #{number}, same appearance", start("light"))
      time.("handed on #{number}, other appearance", start("dark"))
    end
  end

  # A dry run beside no Mac: the fake adapter's fixture app, nothing built.
  defp dry?, do: System.get_env("QA_PASS_DRY") != nil

  defp open(connect, %Product{}) do
    connect = if dry?(), do: FixtureApp.start(evidence_directory: System.fetch_env!("QA_PASS_DRY")).connect, else: connect
    with {:ok, session} <- Session.open(connect), do: {:ok, %{session: session, adapter: "macos-appium", capabilities: Session.hello(session).capabilities}}
  end

  defp sessions(manifest, workspace, evidence, connect) do
    [
      manifest: manifest,
      workspace: workspace,
      evidence_directory: evidence,
      open_session: &open(connect, &1),
      keep_evidence: &kept/1
    ]
  end

  defp kept(evidence) do
    for %{kind: kind, label: label} when kind in [:fault, :note] <- evidence, do: say("#{kind}: #{label}")
    Enum.map(evidence, fn _one -> "artifact-#{System.unique_integer([:positive])}" end)
  end

  defp manifest(workspace) do
    {:ok, manifest} = workspace |> Path.join(".symphony/manifest.yml") |> File.read!() |> RepoManifest.parse()
    manifest = on_mac(manifest)
    if dry?(), do: %{manifest | products: for(%{name: "mac-app"} = app <- manifest.products, do: %{app | app: nil, catalogs: [], ui: %{app.ui | target: %{bundle_id: "x"}}})}, else: manifest
  end

  defp on_mac(manifest), do: %{manifest | products: for(product <- manifest.products, do: if(is_map_key(product.ui_by_platform, :macos), do: Product.get_on_platform(product, :macos), else: product))}

  defp clone(workspace) do
    {list, 0} = System.cmd("git", ["status", "--porcelain", "--ignored"], cd: workspace)
    String.split(list, "\n", trim: true)
  end

  defp job do
    steps =
      for number <- 1..9 do
        # Each step in the other appearance than the one before, but the one that judges where the app stands.
        appearance = if rem(number, 2) == 1, do: "dark", else: "light"
        setting = %{source: "fixture", fixture: "home-queue-drag", page: "overview", appearance: appearance, window: %{width: 1440, height: 900}}
        %{number: number, text: "Step #{number}", proof: %{by: :qa}, setting: setting}
      end

    %{
      issue: %Issue{id: @issue_id, identifier: "TP-77", title: "A scripted pass", description: "", state: "QA"},
      sha: "head",
      repo_key: "default",
      run_id: "qa-pass",
      playbooks: [%{kind: "macos_app", prompt: "Intro.\nServers the app talks to: stand-ins.\nScreen rules here.\nQA does three things.\nSteps."}],
      journey: %{source: "the ticket", text: "Steps", steps: steps},
      proofs: [],
      token_limit: nil,
      run_profile: %Run{kind: :qa, harness: "claude", command: "claude", provider: "anthropic", model: "claude-big", effort: "medium", small_model: "claude-small"}
    }
  end
end
