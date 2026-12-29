defmodule SymphonyElixir.Runner.QaStepDriver do
  @moduledoc """
  The QA driver of a stepped QA pass (`SymphonyElixir.QaAgent.Steps`) in a host's sandbox: the
  pass's machine steps call the `qa_*` tools of Symphony's retired Mac driver, and this answers
  them with the runner's `ui_*` tools (`SymphonyElixir.Runner.UiSessions`) on the pass's product.

    * `qa_build`: `ui_start_app` at the QA target, which builds the change
      once per tree, then `ui_stop_app`; a start that fails is the build's failure, its answer the
      output, and is stopped too (`ui_stop_app`), so nothing it started outlives the step.
    * `qa_launch_app`: `ui_start_app`, which hands on an app that runs on the same build in the same
      launch settings (`reused` in the answer); one that does not run, runs in others, or could not be
      handed on (`not_reused` says why, `app_failure` what the app did not do: draw the appearance it was
      switched to) is stopped, whoever started it, and started anew, and so is any
      with `fresh: true`. It starts with the arguments the product declares as launch settings (`environment`, `api_fixtures`,
      `appearance`, `page`, `ticket`: `SymphonyElixir.RepoManifest.LaunchSettings`); any other is refused
      (`setting_not_declared`), since an app started without it would show something else than asked. Its `product` names a catalog
      served beside the pass's product (`catalog_apps`), started in that product's place. Its `pid` is the driver's count of the starts, so a session is told which start it
      drives, and `root` is always 1.
    * `qa_check_app`: `ui_app_status`, healthy when the app's state is `running`, its `detail`
      and crash reports as the problems.
    * `qa_quit_app`: `ui_stop_app`.
    * `qa_open_place`: `UiSessions.open_place/2`, the place a step's check starts from, opened and proved
      before its session: `opened`, or `failed` with its `code`, its `detail` and the `picture` of what shows.
    * `qa_check_places`: the places the change reaches (`places_reached`), opened and proved with no agent
      (`UiSessions.check_places/2`) at the QA target, on starts of its own, stopped after: `checked`, each with its
      `problem` when it has one.
    * `qa_reached_places`: the names of the places the change reaches (`places`), with no app started.
    * `qa_desktop_controlled`: whether a person held the VM's desktop from a Watch window at any time `since` (an ISO
      8601 time), as the host agent's socket tells (`GET /run/desktop/controlled`): `controlled`. A sandbox with no
      agent socket, or a host with no desktop to hold (it answers 404), says no.
    * `qa_gallery`: `ui_catalog_list`, as the plan's facts read the Gallery: one entry per component
      with its states as `variations`.

  A pass's agents start and stop the app themselves with the `ui_*` tools, so what they leave is
  never known here: no session at all, or an app in any settings. Whatever reads the catalog
  therefore stops what runs, starts the product at the QA target and stops it once
  it is done; no app runs after it. A catalog whose built program lists and draws it
  (`SymphonyElixir.Runner.UiTools.catalog_needs_no_app?/2`) is asked with no app started.

  `gallery_changes/1` compares the catalog of the change with its base's, as the Mac driver does:
  the base is the merge-base of the base branch on `origin` with `HEAD`, checked out beside the
  workspace; a second pass of `ui_*` sessions (`open_base`) asks the base's catalog there, as its own manifest
  says, so its dependencies are installed and its own build is made as the change's are. The change's app is stopped before: the two passes are two
  holders of one desktop, and the base's would wait for it. Each side first says what its catalog lists
  (`UiSessions.list_entries/2`); an entry both list as drawn from the same (`sources_sha256`) is drawn on neither
  (`left_out`, how many pictures that saves a side), and of a catalog that does not tell every entry is drawn. The others are drawn, each state, at the QA
  target's width and appearance, or, where no check names a size, at the width of each of the app's own
  (`gallery_windows`), each side's in one run of its gallery a size (`UiSessions.draw_entries/2`),
  without keeping a picture as evidence; an entry that is not drawn fails the comparison, counted under its reason. Each side's
  gallery is drawn with its own manifest's `draw_args`, so a change of them is compared like any other; a base whose
  manifest declares no gallery for the product, or names no `{list}` in them, is never run, and all the change's pictures are then new, the answer saying why
  (`no_base`, which `qa_gallery` answers too, for the plan). A change whose own name none is refused before anything
  starts, told to merge the base branch or to change its manifest. A base is drawn once at each width: the pictures of
  each are a set of their own, read from `base_store` when a pass drew the same before (the same tree, width, appearances
  and all else they are drawn from, `SymphonyElixir.Runner.GalleryBasePictures`), whatever other sizes that pass drew. A
  set holds what the base's catalog lists too, so a pass that finds one opens no base to know what to draw. The
  base is drawn at the widths with none there, damaged ones, or without a picture this pass compares, alone, and those are kept there, beside what the set had. The change's pictures are kept there too, once drawn, as a base's are, by the tree of its commit: once it is
  merged up to date with its base branch, that tree is the base of the next ticket. They are not when the workspace is not what `HEAD` holds, or
  when the manifest the pass goes by (`run_manifest`) is not the commit's own, since no base would be drawn so. The answer says
  where the base's came from (`base_pictures`: those `read` from the store and those `drawn`, each when there are, with how many
  `pictures` and the `seconds`; for the drawn what the store was asked for and why it had none, `missed`, and why they were
  not kept if they were not, `not_kept`), how long the change's took to list, draw and keep (`change_seconds`) and why they were not kept if they were not
  (`change_not_kept`). The pairs are compared by
  bytes, then by pixels (`SymphonyElixir.Png`), and the change's pictures that
  changed or are new are copied into the pass's evidence folder (`gallery/`), for the design check.

  Options of `start_link/1`: `ui_sessions` (the pass's), `product` (the product the pass drives,
  `SymphonyElixir.Runner.QaSteps.pass_product/2`: the client the change reaches, or the
  manifest's one app with a UI that is no catalog; nil for none), `launch_settings` (the names the product declares), `target`
  (`{width, height}`, the size its window opens at; nil for a product with no window of its own), `gallery_windows` (the windows whose widths its catalog is drawn at, each
  with the name the app declares it by; the target's by default), `appearance`, `places_reached` (the places to check, by name: a function of the files the change changed and the base's
  manifest, nil when it has none Symphony reads), `catalog_draw_args` (its catalog's `draw_args`), `catalog_apps` (the catalogs an app of their own serves beside it, by name,
  each with its `launch_settings` and `left_to_app`), `catalog_needs_no_app?` (whether its built program draws it), `workspace`, `base_branch`, `open_base` (a function of the
  base's checkout and its manifest, nil for the change's, answering `{:ok, sessions}` or `{:error, reason}`), `close_base` (ends them; `UiSessions.close/1` by default) and `command` (a function of
  a program, its arguments and the directory, answering `{output, status}`; `System.cmd/3` by
  default), `base_store` (`t:SymphonyElixir.Runner.GalleryBasePictures.store/0`, nil for none), `judged_head` (the commit an earlier pass's design
  check judged, whose pictures that are the same now are not handed over again), `run_manifest` (the document of the manifest the run goes by) and `agent_socket` (the host agent's, which tells whether a person held the desktop).
  """

  use Agent

  alias SymphonyElixir.FailureCause
  alias SymphonyElixir.GitConfigCommands
  alias SymphonyElixir.Png
  alias SymphonyElixir.RepoManifest
  alias SymphonyElixir.RepoManifest.Product.Catalog
  alias SymphonyElixir.Runner.{AgentSocket, Prepare, SecretRedaction}
  alias SymphonyElixir.Runner.UiSessions
  alias SymphonyElixir.Runner.UiTools
  alias SymphonyElixir.ToolNames

  # Where in the pass's evidence folder the Gallery pictures to judge are.
  @gallery_folder "gallery"
  # The file a kept set of pictures says in what its gallery lists.
  @entries_file "entries.json"
  # Where the name a picture is kept by leaves room for its size's.
  @size_mark "@"
  @manifest_path ".symphony/manifest.yml"
  # What a comparison names of the entries that were not drawn: under the 2,000 characters a failed
  # step keeps of its output.
  @undrawn_reasons_shown 3
  @undrawn_names_shown 3
  @undrawn_reason_max 200
  # Of the output of a command the base's checkout is prepared with: its end.
  @unprepared_output_max 2_000
  @launch_arguments ~w(environment api_fixtures appearance page ticket)
  @left_to_app_words %{window: "a window size", appearance: "an appearance"}

  @type t :: pid()

  @doc "Starts the driver (see the moduledoc for the options)."
  @spec start_link(keyword()) :: Agent.on_start()
  def start_link(options) do
    Agent.start_link(fn ->
      %{
        ui_sessions: Keyword.fetch!(options, :ui_sessions),
        product: Keyword.get(options, :product),
        launch_settings: Keyword.get(options, :launch_settings, @launch_arguments),
        target: Keyword.fetch!(options, :target),
        gallery_windows: Keyword.get_lazy(options, :gallery_windows, fn -> target_windows(options[:target]) end),
        appearance: Keyword.fetch!(options, :appearance),
        left_to_app: Keyword.get(options, :left_to_app, []),
        catalog_draw_args: Keyword.get(options, :catalog_draw_args, []),
        catalog_apps: Keyword.get(options, :catalog_apps, %{}),
        places_reached: Keyword.get(options, :places_reached, fn _files, _base -> [] end),
        catalog_needs_no_app?: Keyword.get(options, :catalog_needs_no_app?, false),
        catalog_appearances: Keyword.get_lazy(options, :catalog_appearances, fn -> List.wrap(options[:appearance]) end),
        workspace: Keyword.fetch!(options, :workspace),
        base_branch: Keyword.get(options, :base_branch, "main"),
        open_base: Keyword.fetch!(options, :open_base),
        close_base: Keyword.get(options, :close_base, &UiSessions.close/1),
        base_store: Keyword.get(options, :base_store),
        judged_head: Keyword.get(options, :judged_head),
        run_manifest: Keyword.get(options, :run_manifest),
        command: Keyword.get(options, :command, &command/3),
        agent_socket: Keyword.get(options, :agent_socket),
        starts: 0,
        running: nil
      }
    end)
  end

  defp target_windows(nil), do: []
  defp target_windows({width, height}), do: [%{width: width, height: height}]

  @doc "Answers the Mac driver's tool `name` with `arguments` (see the moduledoc)."
  @spec call_tool(t(), String.t(), map()) :: {:ok, map()} | {:error, {:qa_tool, String.t(), String.t()}}
  def call_tool(driver, name, arguments) do
    state = Agent.get(driver, & &1)
    {answer, state} = tool(name, arguments || %{}, state)
    Agent.update(driver, fn _old -> state end)
    answer
  end

  @doc "Keeps on the ticket the files `entries` name (`UiSessions.keep_files/2`): the entries the ticket has, and the files it could not keep, each with why."
  @spec keep_files(t(), [String.t()]) :: %{kept: [String.t()], refused: [UiSessions.refused_file()]}
  def keep_files(driver, entries), do: driver |> Agent.get(& &1.ui_sessions) |> UiSessions.keep_files(entries)

  @doc "The evidence `entries` that name no file of the pass (`UiSessions.entries_without_file/2`)."
  @spec entries_without_file(t(), [term()]) :: [term()]
  def entries_without_file(driver, entries), do: driver |> Agent.get(& &1.ui_sessions) |> UiSessions.entries_without_file(entries)

  @doc "The app the pass started and has not stopped, by its start's number."
  @spec launched_pids(t()) :: [pos_integer()]
  def launched_pids(driver), do: driver |> Agent.get(& &1.running) |> List.wrap()

  @doc "The app running at this moment: the one the pass started, while it is running."
  @spec running_pids(t()) :: [pos_integer()]
  def running_pids(driver) do
    case launched_pids(driver) do
      [] -> []
      started -> if healthy?(status(Agent.get(driver, & &1))), do: started, else: []
    end
  end

  @doc "The catalog of the change compared with its base's (see the moduledoc)."
  @spec gallery_changes(t()) :: {:ok, map()} | {:error, {:qa_tool, String.t(), String.t()}}
  def gallery_changes(driver) do
    state = Agent.get(driver, & &1)
    # An entry is drawn at a width: two sizes of one width are one picture.
    windows = state.gallery_windows |> Enum.uniq_by(& &1.width) |> name_in_files()

    with :ok <- draws_a_list(state),
         :ok <- drawable(windows),
         {:ok, base} <- merge_base(state),
         {drawn_by, _args_or_why} = base_form when drawn_by != :error <- base_drawing(state, base),
         keys = change_keys(state, windows),
         kept_base = kept_base(state, base, base_form, windows),
         {{:ok, entries, drawn}, list_seconds} <- timed(fn -> change_gallery(driver, state, windows, kept_base) end),
         {:ok, base_side} <- opened_base(state, kept_base, {windows, entries}),
         to_draw = drawn_from_others(entries, base_side.entries),
         change = {entries, to_draw, drawn},
         {{:ok, head, not_kept}, draw_seconds} <- timed(fn -> change_pictures(state, windows, change, keys) end),
         {:ok, base_drawn, base_pictures} <- base_pictures(state, base_side, {windows, entries}, head),
         compared = compare(head, base_drawn),
         {:ok, saved} <- save(state, head, compared.changed ++ compared.new) do
      {files, judged} = judged_before(state, {windows, head}, saved)

      changes = %{
        "base" => base,
        "appearances" => state.catalog_appearances,
        "sizes" => Enum.map(windows, &%{"name" => &1[:name], "width" => &1.width}),
        "changed" => compared.changed,
        "new" => compared.new,
        "removed" => compared.removed,
        "same" => compared.same,
        "left_out" => (count_states(entries) - count_states(to_draw)) * length(windows) * length(state.catalog_appearances),
        "files" => files,
        "change_seconds" => list_seconds + draw_seconds
      }

      base_pictures = if base_pictures, do: %{"base_pictures" => base_pictures}, else: %{}
      {:ok, changes |> Map.merge(judged) |> Map.merge(not_kept) |> Map.merge(base_pictures) |> Map.merge(no_base(base_form))}
    else
      {{:error, _reason} = error, _seconds} -> error
      error -> error
    end
  end

  # The pictures left to judge, and those the design check of an earlier pass judged as they are now (`judged_head`,
  # whose pictures that pass kept). When they can't be read, every one is to judge.
  defp judged_before(%{judged_head: nil}, _drawn, files), do: {files, %{}}
  defp judged_before(_state, _drawn, []), do: {[], %{}}

  defp judged_before(%{judged_head: head} = state, drawn, files) do
    case judged_pictures(state, head, drawn) do
      {:ok, pictures} ->
        {same, to_judge} = Enum.split_with(files, &same_as_judged?(&1, pictures))
        {to_judge, %{"judged" => %{"head" => head, "files" => same}}}

      {_unread, why} ->
        {files, %{"judged" => %{"head" => head, "why" => why}}}
    end
  end

  defp judged_pictures(state, head, {windows, drawn}) do
    with {:ok, manifest} <- manifest_drawing_a_list(state, head) do
      keys = pictures_keys(state, {"judged", head}, manifest, windows)
      held = held(drawn)
      kept = for {width, key} <- keys, do: {width, with({:ok, key} <- key, do: state.base_store.fetch.(key, held, &String.ends_with?(&1, ".png")))}
      unread = Enum.find_value(kept, fn {_width, answer} -> match?({:error, _why}, answer) && answer end)
      unread || {:ok, in_files(Map.new(kept, fn {width, {:ok, pictures}} -> {width, pictures} end), windows)}
    end
  end

  defp same_as_judged?(file, pictures) do
    case Map.fetch(pictures, Path.basename(file)) do
      {:ok, judged} -> same?(File.read!(file), judged)
      :error -> false
    end
  end

  # What a picture's file name says of the size it is of: its name when the pass draws several, else nothing.
  defp name_in_files([window]), do: [Map.put(window, :name_in_files, nil)]
  defp name_in_files(windows), do: Enum.map(windows, &Map.put(&1, :name_in_files, &1[:name]))

  defp timed(work) do
    started = System.monotonic_time(:millisecond)
    result = work.()
    {result, div(System.monotonic_time(:millisecond) - started, 1_000)}
  end

  # -- the tools ------------------------------------------------------------------

  defp tool("qa_build", _arguments, state) do
    case start(state, start_arguments(state)) do
      {:ok, _started} ->
        _stopped = ui(state, "ui_stop_app", %{})
        {{:ok, %{"exit_status" => 0, "output" => String.trim("Symphony built the change's app and started it once. #{left_to_app_note(state, %{})}")}}, %{state | running: nil}}

      {:error, {:qa_tool, code, detail}} ->
        # A start that failed may have started the app environment or a session: they go too.
        _stopped = ui(state, "ui_stop_app", %{})
        {{:ok, %{"exit_status" => 1, "output" => "#{code}: #{detail}"}}, %{state | running: nil}}
    end
  end

  defp tool("qa_launch_app", arguments, state) do
    {product, arguments} = Map.pop(arguments, "product", state.product)
    {answer, launched} = launch_app(arguments, on_product(state, product))
    {answer, Map.merge(launched, Map.take(state, [:product, :launch_settings, :left_to_app]))}
  end

  defp tool("qa_check_app", _arguments, state) do
    case status(state) do
      {:ok, status} ->
        problems = [status["detail"] | List.wrap(status["crash_reports"])] |> Enum.reject(&(&1 in [nil, ""])) |> Enum.map(&to_string/1)
        {{:ok, %{"healthy" => healthy?({:ok, status}), "problems" => problems, "state" => status["state"]}}, state}

      {:error, _error} = error ->
        {error, state}
    end
  end

  defp tool("qa_quit_app", _arguments, state) do
    case ui(state, "ui_stop_app", %{}) do
      {:ok, stopped} -> {{:ok, %{"quit" => true, "output" => Jason.encode!(stopped)}}, %{state | running: nil}}
      {:error, _error} = error -> {error, %{state | running: nil}}
    end
  end

  defp tool("qa_open_place", arguments, state) do
    {answer(UiSessions.open_place(state.ui_sessions, Map.take(arguments, ["place", "params"]))), state}
  end

  defp tool("qa_check_places", _arguments, state) do
    answer =
      case reached_places(state) do
        {:ok, []} ->
          {:ok, %{"checked" => []}}

        {:ok, names} ->
          %{"window" => window, "settings" => settings} = Map.merge(%{"window" => nil, "settings" => %{}}, start_arguments(state))
          answer(UiSessions.check_places(state.ui_sessions, state |> product_arguments() |> Map.merge(%{"places" => names, "window" => window, "settings" => settings})))

        error ->
          error
      end

    _stopped = UiSessions.call_tool_unkept(state.ui_sessions, "ui_stop_app", %{})
    {answer, %{state | running: nil}}
  end

  defp tool("qa_reached_places", _arguments, state) do
    {with({:ok, names} <- reached_places(state), do: {:ok, %{"places" => names}}), state}
  end

  defp tool("qa_desktop_controlled", %{"since" => since}, state) when is_binary(since), do: {desktop_controlled(state.agent_socket, since), state}

  defp tool("qa_gallery", _arguments, state) do
    answer =
      with {:ok, entries} <- with_fresh_app(state, fn -> catalog(state.ui_sessions, product_arguments(state)) end) do
        listed = %{"entries" => Enum.map(entries, &%{"id" => &1.component, "variations" => &1.states, "kind" => "component"})}
        {:ok, Map.merge(listed, no_base_to_come(state))}
      end

    {answer, %{state | running: nil}}
  end

  defp tool(name, _arguments, state), do: {{:error, {:qa_tool, "qa_tool_unavailable", "#{name} is not a tool of a pass on a host"}}, state}

  defp desktop_controlled(nil, _since), do: {:ok, %{"controlled" => false}}

  defp desktop_controlled(socket, since) do
    case AgentSocket.request(socket, "GET", "/run/desktop/controlled?" <> URI.encode_query(since: since), nil, timeout_ms: 10_000) do
      {:ok, 200, body} -> read_controlled(body)
      {:ok, 404, _body} -> {:ok, %{"controlled" => false}}
      {:ok, status, body} -> {:error, {:qa_tool, "desktop_unreadable", "the host agent answered #{status}: #{String.slice(String.trim(body), 0, 200)}"}}
      {:error, reason} -> {:error, {:qa_tool, "desktop_unreadable", FailureCause.describe(reason)}}
    end
  end

  defp read_controlled(body) do
    case Jason.decode(body) do
      {:ok, %{"controlled" => controlled}} when is_boolean(controlled) -> {:ok, %{"controlled" => controlled}}
      _other -> {:error, {:qa_tool, "desktop_unreadable", "the host agent's answer is not one Symphony reads: #{String.slice(body, 0, 200)}"}}
    end
  end

  defp launch_app(arguments, state) do
    settings = arguments |> Map.drop(["window", "fresh"]) |> Map.reject(fn {_name, value} -> value in [nil, ""] end)

    case Map.keys(settings) -- state.launch_settings do
      [] -> launch(arguments, settings, state)
      undeclared -> {{:error, {:qa_tool, "setting_not_declared", undeclared_text(undeclared, state.launch_settings)}}, state}
    end
  end

  # The driver as it drives `product`: the pass's, or a catalog served beside it (`catalog_apps`).
  defp on_product(%{product: product} = state, product), do: state
  defp on_product(state, product), do: state |> Map.merge(Map.fetch!(state.catalog_apps, product)) |> Map.put(:product, product)

  defp launch(arguments, settings, state) do
    start_arguments = start_arguments(state, settings, arguments["window"])

    # One whose window or appearance is left to the app has to open by itself to have its own.
    fresh? = arguments["fresh"] == true or left_to_app_note(state, start_arguments) != ""

    case if(fresh?, do: :start_anew, else: hand_on(state, start_arguments)) do
      {:ok, started} ->
        launched(state, settings, start_arguments, {:ok, started})

      :start_anew ->
        state = stop_running(state)
        launched(state, settings, start_arguments, start(state, start_arguments))

      {told, why} ->
        state = stop_running(state)
        launched(state, settings, start_arguments, state |> start(start_arguments) |> after_hand_on(told, why))
    end
  end

  defp undeclared_text(undeclared, declared) do
    names = &Enum.map_join(Enum.sort(&1), ", ", fn name -> "`#{name}`" end)
    "the app declares no launch setting #{names.(undeclared)}, so it was not started#{if declared == [], do: "", else: ": it takes #{names.(declared)}"}"
  end

  # The app that runs, set to this start's window and appearance, when it is the one asked for.
  defp hand_on(state, start_arguments) do
    if healthy?(status(state)) do
      case start(state, start_arguments) do
        {:ok, started} -> {:ok, started}
        {:error, {:qa_tool, "app_running", _other_settings_or_build}} -> :start_anew
        {:error, {:qa_tool, "app_not_redrawn", detail}} -> {"app_failure", detail}
        {:error, {:qa_tool, code, detail}} -> {"not_reused", "#{code}: #{detail}"}
      end
    else
      :start_anew
    end
  end

  defp after_hand_on({:ok, started}, told, why), do: {:ok, Map.put(started, told, why)}
  defp after_hand_on({:error, {:qa_tool, code, detail}}, _told, why), do: {:error, {:qa_tool, code, "#{detail} (the app that ran before it: #{why})"}}

  # What `qa_launch_app` answers of the app `started`: the one that ran, handed on, or a new start,
  # with why the one that ran was not handed on when it should have been.
  defp launched(state, settings, start_arguments, {:ok, %{"reused" => true} = started}) do
    start = state.running || state.starts + 1
    answer = state |> launch_answer(start, settings, start_arguments, started) |> Map.put("reused", true)
    {{:ok, answer}, %{state | starts: max(start, state.starts), running: start}}
  end

  defp launched(state, settings, start_arguments, {:ok, started}) do
    start = state.starts + 1
    {{:ok, launch_answer(state, start, settings, start_arguments, started)}, %{state | starts: start, running: start}}
  end

  defp launched(state, _settings, _start_arguments, {:error, _error} = error), do: {error, state}

  defp launch_answer(state, start, settings, start_arguments, started) do
    %{"pid" => start, "root" => 1}
    |> Map.merge(Map.take(settings, ["environment"]))
    |> Map.merge(Map.take(started, ["window", "window_note", "not_reused", "app_failure"]))
    |> Map.merge(for(note <- [left_to_app_note(state, start_arguments)], note != "", into: %{}, do: {"opening_note", note}))
  end

  # Asked whether or not this driver started an app: an agent may have left one of its own.
  defp stop_running(state) do
    _stopped = ui(state, "ui_stop_app", %{})
    %{state | running: nil}
  end

  defp status(state), do: ui(state, "ui_app_status", %{})

  defp healthy?({:ok, %{"state" => "running"}}), do: true
  defp healthy?(_status), do: false

  # A start names its window's size and its appearance, as `ui_start_app` requires of a product that
  # has them: what the step asks for, else the QA target's. One nothing names is left out, and left
  # to the app (`start/2`).
  defp start_arguments(state, settings \\ %{}, window \\ nil) do
    window = window || with({width, height} <- state.target, do: %{"width" => width, "height" => height})
    appearance = if state.appearance && "appearance" in state.launch_settings, do: %{"appearance" => state.appearance}, else: %{}

    state
    |> product_arguments()
    |> Map.merge(%{"window" => window, "settings" => Map.merge(appearance, settings)})
    |> Map.reject(fn {_name, value} -> value == nil end)
  end

  defp start(%{left_to_app: []} = state, arguments), do: ui(state, "ui_start_app", arguments)
  defp start(state, arguments), do: answer(UiSessions.start_app(state.ui_sessions, arguments))

  # What answers of a catalog: its built program by itself, else the product's app, started at the QA
  # target (unkept, as the catalog's own start is).
  defp start_for_catalog(%{catalog_needs_no_app?: true}, _sessions), do: {:ok, :no_app_needed}
  defp start_for_catalog(%{left_to_app: []} = state, sessions), do: answer(UiSessions.call_tool_unkept(sessions, "ui_start_app", start_arguments(state)))
  defp start_for_catalog(state, sessions), do: answer(UiSessions.start_app(sessions, start_arguments(state)))

  # What the start named for neither its window nor its appearance, for the start's record.
  defp left_to_app_note(state, arguments) do
    named = %{window: arguments["window"], appearance: get_in(arguments, ["settings", "appearance"])}

    case for key <- state.left_to_app, is_nil(named[key]), do: Map.fetch!(@left_to_app_words, key) do
      [] -> ""
      left -> "No check of the plan names #{Enum.join(left, " or ")}, so the app opened as it does by itself."
    end
  end

  defp product_arguments(%{product: nil}), do: %{}
  defp product_arguments(%{product: product}), do: %{"product" => product}

  defp ui(state, name, arguments), do: answer(UiSessions.call_tool(state.ui_sessions, name, arguments))

  # A `ui_*` result as the Mac driver answers: the decoded output, or a tool error with the code
  # and detail it gave (a gap and an environment fault are errors here: Symphony's own steps cannot
  # go on without the tool).
  # Symphony's own call of a QA tool: what the answer says of another tool names it by its marker,
  # which reads here as its source name, for the pass's record (`SymphonyElixir.ToolNames`).
  defp answer(%{"output" => output, "success" => success}) do
    case {output |> ToolNames.fill_markers(nil) |> Jason.decode(), success} do
      {{:ok, %{"error" => %{"code" => code, "detail" => detail}}}, _success} -> {:error, {:qa_tool, code, detail}}
      {{:ok, %{"environment_fault" => fault}}, _success} -> {:error, {:qa_tool, "environment_fault", fault_text(fault)}}
      {{:ok, %{"gap" => tool} = gap}, _success} -> {:error, {:qa_tool, "gap", "#{tool}: #{gap["reason"]}"}}
      {{:ok, %{} = decoded}, true} -> {:ok, decoded}
      _other -> {:error, {:qa_tool, "tool_failed", output}}
    end
  end

  defp fault_text(%{"detail" => detail}), do: to_string(detail)
  defp fault_text(fault), do: Jason.encode!(fault)

  # -- the catalog ----------------------------------------------------------------

  # What the plan is told of a comparison that will have no base. One that cannot be read fails the
  # comparison itself, by name.
  defp no_base_to_come(state) do
    case merge_base(state) do
      {:ok, base} -> state |> base_drawing(base) |> no_base()
      _unread -> %{}
    end
  end

  defp no_base({:no_list, why}), do: %{"no_base" => why}
  defp no_base(_base_form), do: %{}

  # Runs `read` with what answers of the catalog just started, after what ran was stopped, and stops it after.
  defp with_fresh_app(state, read) do
    _stopped = UiSessions.call_tool_unkept(state.ui_sessions, "ui_stop_app", %{})

    try do
      with {:ok, _started} <- start_for_catalog(state, state.ui_sessions), do: read.()
    after
      _stopped = UiSessions.call_tool_unkept(state.ui_sessions, "ui_stop_app", %{})
    end
  end

  # What the change's gallery lists and, once the base's entries are known, its pictures of those that may differ from
  # them, in one start of it: a start may build it again. Its app is stopped after, since the base's holds the same
  # desktop.
  defp change_gallery(driver, state, windows, kept_base) do
    Agent.update(driver, &%{&1 | running: nil})

    with_fresh_app(state, fn ->
      with {:ok, entries} <- catalog(state.ui_sessions, product_arguments(state)),
           {:ok, drawn} <- drawn_beside(state, windows, entries, kept_base),
           do: {:ok, entries, drawn}
    end)
  end

  defp drawn_beside(_state, _windows, _entries, %{entries: :not_kept}), do: {:ok, nil}
  defp drawn_beside(state, windows, entries, base), do: draw_change(state, windows, drawn_from_others(entries, base.entries))

  defp draw_change(state, windows, to_draw) do
    draw_all(state.ui_sessions, product_arguments(state), to_draw, {windows, state.catalog_appearances})
  end

  # The change's pictures of the entries `to_draw`, unless they are drawn, and why they were not kept for the pass whose
  # base this commit's tree will be. They are kept beside all the `entries` its gallery lists.
  defp change_pictures(state, windows, {entries, to_draw, drawn}, keys) do
    with {:ok, head} <- change_drawn(state, windows, to_draw, drawn),
         read = read_all(head),
         :ok <- all_read("change", in_files(read, windows)) do
      pictures = Map.new(read, fn {width, pictures} -> {width, bytes(pictures)} end)
      not_kept = keep_each(state, pictures, entries, {keys, change_keys(state, windows)})
      {:ok, in_files(head, windows), put_not_kept(%{}, "change_not_kept", not_kept, read)}
    end
  end

  defp change_drawn(state, windows, [], nil), do: draw_change(state, windows, [])

  defp change_drawn(state, windows, to_draw, nil),
    do: with_fresh_app(state, fn -> draw_change(state, windows, to_draw) end)

  defp change_drawn(_state, _windows, _to_draw, drawn), do: {:ok, drawn}

  # The keys, by width, a later pass asks for when its base's tree is this commit's. None when something else than
  # that tree draws the change.
  defp change_keys(%{base_store: store, product: product} = state, windows) when is_nil(store) or is_nil(product),
    do: pictures_keys(state, {"change", "HEAD"}, nil, windows)

  defp change_keys(state, windows) do
    with {:ok, manifest} <- manifest_drawing_a_list(state, "HEAD"),
         :ok <- run_manifest_committed(state, manifest),
         :ok <- workspace_committed(state) do
      pictures_keys(state, {"change", "HEAD"}, manifest, windows)
    else
      {_no_key, why} -> Map.new(windows, &{&1.width, {:error, why}})
    end
  end

  defp run_manifest_committed(%{run_manifest: raw}, %RepoManifest{raw: raw}), do: :ok
  defp run_manifest_committed(_state, _manifest), do: {:error, "this branch's #{@manifest_path} is not in every part the one this pass goes by"}

  defp workspace_committed(state) do
    case git(state, ["status", "--porcelain"]) do
      {"", 0} -> :ok
      {_changed, 0} -> {:error, "the workspace holds changes that are not in the commit"}
      {output, _status} -> {:error, "whether the workspace is the commit's could not be read: #{String.trim(output)}"}
    end
  end

  defp catalog(sessions, arguments) do
    listed = answer(UiSessions.list_entries(sessions, arguments))
    with {:ok, %{"entries" => entries}} <- listed, do: {:ok, read_entries(entries)}
  end

  defp read_entries(entries) do
    for %{"component" => name} = entry <- entries, is_binary(name) do
      %{component: name, states: states(entry), sources: entry["sources_sha256"]}
    end
  end

  # The entries of one side that the other's may be another picture of: each one the other side does not list as drawn
  # from the same, and so every one of a gallery that does not tell what its entries are drawn from.
  defp drawn_from_others(entries, nil), do: entries

  defp drawn_from_others(entries, of_other_side) do
    told = for %{sources: "" <> sources} = entry <- of_other_side, do: {entry.component, sources}
    Enum.reject(entries, &({&1.component, &1.sources} in told))
  end

  defp count_states(entries), do: Enum.sum_by(entries, &length(&1.states))

  defp states(%{"states" => [_ | _] = states}), do: Enum.filter(states, &is_binary/1)
  defp states(_entry), do: ["default"]

  # A gallery that draws one entry a run is not started: Symphony hands it a list, which it would not
  # know. The refusal says what to do, from whether the base branch's gallery takes one.
  defp draws_a_list(%{catalog_draw_args: draw_args, base_branch: base_branch} = state) do
    if Catalog.draws_one_entry_a_run?(draw_args) do
      gallery_failed(
        "this branch's #{@manifest_path} draws one entry a run (its catalog's draw_args have no {list}), and Symphony draws them all in one. " <>
          to_draw_a_list(manifest_drawing_a_list(state, "origin/#{base_branch}"), base_branch)
      )
    else
      :ok
    end
  end

  defp to_draw_a_list({:ok, _draw_args}, base_branch), do: "Merge #{base_branch} into this branch and push: its gallery takes the list"

  defp to_draw_a_list({:no_list, _why}, base_branch) do
    "Merging #{base_branch} does not bring that: change the manifest itself. Give the gallery's program an argument that takes a JSON file " <>
      "listing the entries and draws them all in one run (the manifest check tool describes it, asked with `sections: [\"catalog-fields\"]`), and name it in draw_args, as " <>
      ~s(["--shot-list", "{list}"])
  end

  defp to_draw_a_list({:error, why}, base_branch), do: "Whether merging #{base_branch} brings that could not be read: #{why}"

  # What draws the base's gallery: its own manifest, whatever the change's says. One whose manifest declares
  # no catalog for the product has none. One whose manifest names no `{list}` in its `draw_args` is never run
  # (it would open its window and wait). With either there is no base to compare with, and every picture of the
  # change is new.
  defp base_drawing(%{product: nil}, _base), do: {:ok, nil}

  defp base_drawing(state, base) do
    with {:error, why} <- manifest_drawing_a_list(state, base), do: gallery_failed("the base #{short(base)}'s manifest could not be read: #{why}")
  end

  # The manifest at `ref` when the `draw_args` it gives the product's catalog take a list, or why it
  # draws none; an error only when git could not say.
  defp manifest_drawing_a_list(state, ref) do
    case git(state, ["ls-tree", "--name-only", ref, "--", @manifest_path]) do
      {"", 0} -> {:no_list, "it has no #{@manifest_path}"}
      {_listed, 0} -> shown_manifest(state, git(state, ["show", "#{ref}:#{@manifest_path}"]))
      {output, _status} -> {:error, String.trim(output)}
    end
  end

  defp shown_manifest(%{product: product} = state, {yaml, 0}) do
    case RepoManifest.parse(yaml) do
      {:ok, %RepoManifest{products: products} = manifest} ->
        catalogs = Enum.concat(for %{name: ^product, catalogs: catalogs} <- products, do: catalogs)
        draw_args = Enum.flat_map(catalogs, & &1.draw_args)

        cond do
          catalogs == [] -> {:no_list, "its #{@manifest_path} declares no gallery"}
          # A Storybook takes none, on either side.
          draw_args == [] and state.catalog_draw_args != [] -> {:no_list, "its #{@manifest_path} names no arguments that draw its gallery"}
          Catalog.draws_one_entry_a_run?(draw_args) -> {:no_list, "its #{@manifest_path} draws its gallery one entry a run (#{inspect(draw_args)})"}
          true -> {:ok, manifest}
        end

      {:error, {:invalid, problems}} ->
        {:no_list, "Symphony refuses its #{@manifest_path}: #{Enum.join(problems, "; ")}"}
    end
  end

  defp shown_manifest(_state, {output, _status}), do: {:error, String.trim(output)}

  # No width is ever picked for the pictures: a check names it, or the app declares it.
  defp drawable([]) do
    gallery_failed(
      "no check of the plan names a window size and the app declares none, so there is no width to draw its entries at: " <>
        "declare the sizes its window is made for in #{@manifest_path} (its part's `ui.<platform>.window_sizes`, each a name with its `width` and `height` in px)"
    )
  end

  defp drawable(_windows), do: :ok

  # Every entry and state drawn in each appearance, all in one run of the gallery for each size: the pictures of each
  # width by the names they are kept by (`picture_label/2`). An entry that was not drawn fails the comparison, named
  # with its reason.
  defp draw_all(_sessions, _product, [], {windows, _appearances}), do: {:ok, Map.new(windows, &{&1.width, %{}})}

  defp draw_all(sessions, product, entries, {windows, appearances}) do
    Enum.reduce_while(windows, {:ok, %{}}, fn %{name_in_files: name, width: width}, {:ok, drawn} ->
      case draw_at_width(sessions, product, entries, {width, appearances}) do
        {:ok, pictures} -> {:cont, {:ok, Map.put(drawn, width, pictures)}}
        {:error, {:qa_tool, code, detail}} when is_binary(name) -> {:halt, {:error, {:qa_tool, code, "#{detail} (drawn at `#{name}`, #{width} px wide)"}}}
        error -> {:halt, error}
      end
    end)
  end

  defp draw_at_width(sessions, product, entries, {width, appearances}) do
    directory = UiSessions.evidence_directory(sessions)
    asked = asked_entries(entries, appearances)

    with {:ok, %{"drawn" => drawn}} <- answer(UiSessions.draw_entries(sessions, Map.merge(product, %{"width" => width, "entries" => asked}))),
         answered = Enum.zip(asked, drawn),
         :ok <- all_drawn(answered) do
      named =
        for {entry, %{"pictures" => pictures}} <- answered do
          named_pictures(directory, picture_label(entry, appearances), pictures)
        end

      {:ok, Enum.reduce(named, %{}, &Map.merge(&2, &1))}
    end
  end

  defp asked_entries(entries, appearances) do
    for entry <- entries, entry_state <- entry.states, appearance <- appearances do
      %{"component" => entry.component, "state" => entry_state, "appearance" => appearance}
    end
  end

  defp all_drawn(answered) do
    undrawn =
      for {entry, %{"error" => error}} <- answered do
        {error["detail"], "#{entry["component"]}/#{entry["state"]} in #{entry["appearance"]}"}
      end

    if undrawn == [],
      do: :ok,
      else: {:error, {:qa_tool, "catalog_not_drawn", undrawn_text(undrawn, length(answered))}}
  end

  # One line per reason, the most frequent first, with how many entries it is of and the first of them
  # by name. A step keeps the end of its output, so the count of all of them is the last line.
  defp undrawn_text(undrawn, asked) do
    by_reason = Enum.group_by(undrawn, &elem(&1, 0), &elem(&1, 1))
    reasons = Enum.sort_by(by_reason, fn {reason, names} -> {-length(names), reason} end)
    {shown, rest} = Enum.split(reasons, @undrawn_reasons_shown)

    lines = for {reason, names} <- shown, do: "#{length(names)} (#{named_first(names)}): #{reason |> to_string() |> SecretRedaction.first_characters(@undrawn_reason_max)}"
    left_out = for _some <- Enum.take(rest, 1), do: "#{rest |> Enum.map(&length(elem(&1, 1))) |> Enum.sum()} for #{length(rest)} other reasons"
    Enum.join(lines ++ left_out ++ ["#{length(undrawn)} of #{asked} entries were not drawn"], "\n")
  end

  defp named_first(names) do
    case Enum.split(names, @undrawn_names_shown) do
      {shown, []} -> Enum.join(shown, ", ")
      {shown, rest} -> "#{Enum.join(shown, ", ")} and #{length(rest)} more"
    end
  end

  # The name a picture is kept by never depends on how many sizes its pass draws: it holds `@size_mark` where a file
  # of a pass that draws several says which (`in_files/2`). No slug holds the mark. The appearance is named when there
  # are several, which the key is made of too.
  defp picture_label(entry, appearances) do
    appearance = if match?([_only], appearances), do: nil, else: entry["appearance"]
    [slug(entry["component"]), slug(entry["state"]) <> @size_mark, appearance] |> Enum.reject(&is_nil/1) |> Enum.join("-")
  end

  # The pictures of every width by the file names the comparison and the design check know them by, which pair the
  # change's with its base's: `<component>-<state>-<n>.png`, `n` counting the pictures of one entry, with the size's
  # name and then the appearance before `n`, each when there are several. A size's name holds no hyphen, so as it is
  # written it is never taken for the end of a state's.
  defp in_files(pictures, windows) do
    for %{width: width, name_in_files: size} <- windows, {name, picture} <- Map.get(pictures, width, %{}), into: %{} do
      {String.replace(name, @size_mark, if(size, do: "-" <> size, else: ""), global: false), picture}
    end
  end

  defp named_pictures(directory, label, pictures) do
    pictures |> Enum.with_index(1) |> Map.new(fn {path, n} -> {"#{label}-#{n}.png", Path.join(directory, path)} end)
  end

  defp slug(text), do: text |> String.downcase() |> String.replace(~r/[^a-z0-9]+/, "-") |> String.trim("-")

  # The base as the store knows it: the `entries` its gallery lists, which a set holds beside the pictures, nil for a
  # base with no gallery to compare with. When no width's set tells them (`asked`, why), only its own gallery can.
  defp kept_base(_state, _base, {:no_list, _why}, _windows), do: %{entries: nil}

  defp kept_base(state, base, {:ok, manifest}, windows) do
    keys = pictures_keys(state, {"base", base}, manifest, windows)
    asked = for {width, {:ok, key}} <- keys, into: %{}, do: {width, kept_entries(state, key)}
    entries = List.first(for({_width, {:ok, entries}} <- asked, do: entries), :not_kept)
    %{commit: base, manifest: manifest, keys: keys, asked: asked, entries: entries}
  end

  defp kept_entries(state, key) do
    with {:ok, %{@entries_file => json}} <- state.base_store.fetch.(key, [], &(&1 == @entries_file)) do
      {:ok, json |> Jason.decode!() |> read_entries()}
    end
  end

  # The base with the entries its own gallery lists, when the store did not tell them, and the pictures of those the
  # change's may differ from (`drawn`), in the one start that takes.
  defp opened_base(state, %{entries: :not_kept} = base, {windows, entries}) do
    with {:ok, entries, drawn} <- draw_and_keep_base(state, base, {windows, &drawn_from_others(&1, entries)}, base.asked) do
      {:ok, Map.merge(base, %{entries: entries, drawn: drawn})}
    end
  end

  defp opened_base(_state, base, _change), do: {:ok, base}

  # The base's pictures of the entries the change's may differ from, and where they came from: from the store, those
  # that passes drew before, and the others, all in one go, drawn now and kept there.
  defp base_pictures(_state, %{entries: nil}, _change, _head), do: {:ok, %{}, nil}
  defp base_pictures(_state, %{drawn: {pictures, told}}, {windows, _entries}, _head), do: {:ok, in_files(pictures, windows), %{"drawn" => told}}

  defp base_pictures(state, side, {windows, entries}, head) do
    compared = drawn_from_others(side.entries, entries)
    held = held(head)
    ask = fn -> for {width, {:ok, key}} <- side.keys, into: %{}, do: {width, kept_pictures(state, key, held, compared)} end
    {asked, read_seconds} = timed(ask)
    missing = Enum.filter(windows, &(not_kept_at(asked, &1.width, compared) != []))
    not_kept = Enum.flat_map(missing, &not_kept_at(asked, &1.width, compared))

    drawing = {missing, &of_entries(&1, not_kept)}

    with {:ok, _entries, {drawn, drawn_told}} <- draw_and_keep_base(state, side, drawing, told_missed(asked)) do
      read =
        for {width, {:ok, pictures, not_kept}} <- asked, pictures != %{} or not_kept == [], into: %{} do
          # An entry one width lacks is drawn at each that lacks any.
          {width, Map.drop(pictures, Map.keys(drawn[width] || %{}))}
        end

      sides = [{"read", read, %{"pictures" => count(read), "seconds" => read_seconds}}, {"drawn", drawn, drawn_told}]
      pictures = Map.merge(read, drawn, fn _width, read, drawn -> Map.merge(read, drawn) end)
      told = for {from, of_side, facts} <- sides, of_side != %{}, into: %{}, do: {from, facts}
      {:ok, in_files(pictures, windows), told}
    end
  end

  # The pictures of the `compared` entries the set kept by `key` holds, and the entry and state of each it lacks: a pass
  # draws the entries its own change may differ in, so a base's set holds those that passes asked for so far.
  defp kept_pictures(state, key, held, compared) do
    appearances = state.catalog_appearances
    named = &{picture_label(&1, appearances), {&1["component"], &1["state"]}}
    asked = compared |> asked_entries(appearances) |> Map.new(named)

    with {:ok, pictures} <- state.base_store.fetch.(key, held, &is_map_key(asked, String.replace(&1, ~r/-\d+\.png\z/, ""))) do
      not_kept = for {label, entry} <- asked, not is_map_key(pictures, "#{label}-1.png"), do: entry
      {:ok, Map.new(pictures, fn {name, bytes} -> {name, {:ok, bytes}} end), not_kept}
    end
  end

  # The entry and state of each picture the store lacks at `width`: all of them when it has no set of that width.
  defp not_kept_at(asked, width, compared) do
    case asked[width] do
      {:ok, _pictures, not_kept} -> not_kept
      _none -> for entry <- compared, entry_state <- entry.states, do: {entry.component, entry_state}
    end
  end

  # `entries` with only the states `wanted` names.
  defp of_entries(entries, wanted) do
    for entry <- entries, states = Enum.filter(entry.states, &({entry.component, &1} in wanted)), states != [], do: %{entry | states: states}
  end

  # Why each width has pictures to draw, as `put_missed/3` tells it.
  defp told_missed(asked) do
    Map.new(asked, fn
      {width, {:ok, pictures, [_ | _]}} when pictures == %{} -> {width, {:error, "the ones kept are of other entries"}}
      {width, {:ok, pictures, [_ | _]}} -> {width, {:error, "of those to compare it keeps #{map_size(pictures)}"}}
      answer -> answer
    end)
  end

  # The bytes of the pictures the change was drawn as, which the store needs not send: most of the base's are the same.
  defp held(head), do: for({_name, path} <- head, {:ok, bytes} <- [File.read(path)], do: bytes)

  defp count(pictures), do: pictures |> Map.values() |> Enum.sum_by(&map_size/1)

  defp draw_and_keep_base(_state, side, {[], _choose}, _asked), do: {:ok, side.entries, {%{}, %{}}}

  # The entries `choose` picks of those the base lists, drawn at `windows` from its own checkout, and kept with what the
  # store holds of it at each width: the entries it lists, its pictures and what is told of them, which names what the
  # store was `asked` and had not.
  defp draw_and_keep_base(state, side, {windows, choose}, asked) do
    {result, seconds} =
      timed(fn ->
        with {:ok, listed, drawn} <- draw_checked_out_base(state, side, {windows, choose}),
             :ok <- all_read("base", in_files(drawn, windows)),
             do: {:ok, listed, drawn, keep_base(state, side, windows, {listed, drawn})}
      end)

    with {:ok, listed, drawn, not_kept} <- result do
      told = %{"pictures" => count(drawn), "seconds" => seconds} |> put_missed(side.commit, asked) |> put_not_kept("not_kept", not_kept, drawn)
      {:ok, listed, {drawn, told}}
    end
  end

  defp keep_base(state, side, windows, {listed, drawn}) do
    sets = Map.new(drawn, fn {width, pictures} -> {width, Map.merge(kept_so_far(state, side, width), bytes(pictures))} end)
    keep_each(state, sets, listed, {side.keys, pictures_keys(state, {"base", side.commit}, side.manifest, windows)})
  end

  # The pictures the base's set holds at `width`, of entries this pass does not compare: the ones drawn now are kept
  # beside them.
  defp kept_so_far(_state, %{entries: :not_kept}, _width), do: %{}

  defp kept_so_far(state, side, width) do
    with {:ok, key} <- side.keys[width],
         {:ok, pictures} <- state.base_store.fetch.(key, [], &String.ends_with?(&1, ".png")) do
      pictures
    else
      {:error, _why} -> %{}
    end
  end

  defp bytes(pictures), do: Map.new(pictures, fn {name, {:ok, bytes}} -> {name, bytes} end)

  # Keeps the pictures of each width as a set of its own, with the entries the gallery they are of lists, and answers
  # the widths whose were not, each with why.
  defp keep_each(state, pictures, entries, {keys, keys_after}) do
    listed = Jason.encode!(for entry <- entries, do: %{"component" => entry.component, "states" => entry.states, "sources_sha256" => entry.sources})

    for {width, pictures} <- pictures,
        {:error, why} <- [keep(state, keys[width], keys_after[width], Map.put(pictures, @entries_file, listed))],
        do: {width, why}
  end

  defp keep(_state, {:error, _why} = no_key, _after, _pictures), do: no_key

  # What they are drawn from may have changed while they were, as the day does: the key before is then not the
  # one after.
  defp keep(state, {:ok, key} = same, same, pictures), do: state.base_store.keep.(key, pictures)
  defp keep(_state, _before, _after, _pictures), do: {:error, "what they are drawn from changed meanwhile"}

  # What the store was asked for and did not have.
  defp put_missed(told, base, asked) do
    case for {width, {:error, why}} <- asked, do: {width, why} do
      [] -> told
      missed -> Map.put(told, "missed", Enum.map_join(by_reason(missed), "; ", fn {why, widths} -> "base #{short(base)} at #{widths} px wide: #{why}" end))
    end
  end

  # Why the pictures of some widths were not kept, naming the widths when others were, or for another reason.
  defp put_not_kept(told, _name, [], _drawn), do: told

  defp put_not_kept(told, name, not_kept, drawn) do
    case by_reason(not_kept) do
      [{why, _widths}] when length(not_kept) == map_size(drawn) -> Map.put(told, name, why)
      reasons -> Map.put(told, name, Enum.map_join(reasons, "; ", fn {why, widths} -> "those #{widths} px wide: #{why}" end))
    end
  end

  defp by_reason(widths) do
    widths
    |> Enum.sort(:desc)
    |> Enum.group_by(&elem(&1, 1), &elem(&1, 0))
    |> Enum.sort_by(fn {_why, widths} -> widths end, :desc)
    |> Enum.map(fn {why, widths} -> {why, Enum.join(widths, " and ")} end)
  end

  # What the driver itself knows of what the pictures of a side, the change or the base, are drawn from, at each
  # width; the store's key adds the rest.
  defp pictures_keys(state, side, manifest, windows), do: Map.new(windows, &{&1.width, pictures_key(state, side, manifest, &1.width)})

  defp pictures_key(%{base_store: nil}, _side, _manifest, _width), do: {:error, "this pass has no store of them"}
  defp pictures_key(_state, _side, nil, _width), do: {:error, "the pass drives no product, and those are kept by product"}

  defp pictures_key(state, {side, commit}, manifest, width) do
    case git(state, ["rev-parse", "--verify", commit <> "^{tree}"]) do
      {tree, 0} ->
        drawing = %{
          tree: String.trim(tree),
          product: state.product,
          # All a gallery is told of the size: its name and its height change no picture.
          width: width,
          appearances: state.catalog_appearances,
          # Settings of an app that is not started draw nothing, and differ by ticket.
          started_with: gallery_start_arguments(state, manifest)
        }

        state.base_store.key.(drawing, manifest)

      {output, _status} ->
        {:error, "the #{side}'s tree could not be read: #{String.trim(output)}"}
    end
  end

  defp gallery_start_arguments(state, manifest) do
    if UiTools.catalog_needs_no_app?(manifest, state.product), do: nil, else: start_arguments(state)
  end

  # Drawn from its own checkout and build by a pass of sessions of its own, which is stopped and whose
  # checkout is removed once drawn.
  defp draw_checked_out_base(state, %{commit: base, manifest: manifest}, drawing) do
    checkout = Prepare.beside_workspace(state.workspace, Path.basename(state.workspace) <> ".qa-base")
    _removed = git(state, ["worktree", "remove", "--force", checkout])
    File.rm_rf(checkout)

    case git(state, ["worktree", "add", "--force", "--detach", checkout, base]) do
      {_output, 0} ->
        try do
          draw_base(state, {checkout, manifest}, drawing)
        after
          _removed = git(state, ["worktree", "remove", "--force", checkout])
        end

      {output, _status} ->
        gallery_failed("the base #{short(base)} could not be checked out: #{String.trim(output)}")
    end
  end

  defp draw_base(state, {checkout, manifest}, {windows, choose}) do
    alone? = if manifest, do: UiTools.catalog_needs_no_app?(manifest, state.product), else: state.catalog_needs_no_app?
    state = %{state | catalog_needs_no_app?: alone?}

    case state.open_base.(checkout, manifest) do
      {:ok, sessions} ->
        try do
          product = product_arguments(state)
          drawn_at = {windows, state.catalog_appearances}

          with {:ok, _started} <- start_for_catalog(state, sessions),
               {:ok, entries} <- catalog(sessions, product),
               {:ok, drawn} <- draw_all(sessions, product, choose.(entries), drawn_at) do
            {:ok, entries, read_all(drawn)}
          else
            {:error, {:qa_tool, code, detail}} -> gallery_failed("the base's catalog could not be drawn (#{code}: #{detail})")
          end
        after
          # What it could not close is kept by the pass's own note (`QaSteps.driver_options/3`).
          _result = state.close_base.(sessions)
        end

      {:error, {:not_prepared, part, output}} ->
        kept = SecretRedaction.last_characters(output, @unprepared_output_max)
        gallery_failed("the base's checkout could not be prepared (#{part}):\n#{kept}")

      {:error, reason} ->
        gallery_failed("the base's app could not be started: #{FailureCause.describe(reason)}")
    end
  end

  # The base's pictures are read before its sessions stop, as its directory goes with them.
  defp read_all(drawn) do
    Map.new(drawn, fn {width, pictures} -> {width, Map.new(pictures, fn {name, path} -> {name, File.read(path)} end)} end)
  end

  # A picture that was drawn and can't be read, as one that never came back from the host, would
  # leave the comparison with nobody told: the step fails and names it.
  defp all_read(side, pictures), do: none_lost("the #{side}'s", for({name, {:error, reason}} <- pictures, do: {name, reason}))

  defp none_lost(_whose, []), do: :ok

  defp none_lost(whose, lost) do
    reasons = lost |> Enum.map(fn {_name, reason} -> to_string(:file.format_error(reason)) end) |> Enum.uniq() |> Enum.join(", ")
    names = lost |> Enum.map(&elem(&1, 0)) |> Enum.sort() |> named_first()
    gallery_failed("#{length(lost)} of #{whose} pictures were drawn and could not be read or kept (#{reasons}): #{names}")
  end

  defp compare(head, base) do
    common = head |> Map.keys() |> Enum.filter(&Map.has_key?(base, &1)) |> Enum.sort()
    changed = Enum.reject(common, &same?(File.read!(Map.fetch!(head, &1)), elem(Map.fetch!(base, &1), 1)))

    %{
      changed: changed,
      new: head |> Map.keys() |> Enum.reject(&Map.has_key?(base, &1)) |> Enum.sort(),
      removed: base |> Map.keys() |> Enum.reject(&Map.has_key?(head, &1)) |> Enum.sort(),
      same: common -- changed
    }
  end

  # The same bytes, or else the same decoded pixels, is the same picture.
  defp same?(bytes, bytes), do: true

  defp same?(head, base) do
    with {:ok, head} <- Png.decode(head),
         {:ok, base} <- Png.decode(base) do
      Map.take(head, [:width, :height, :rgba]) == Map.take(base, [:width, :height, :rgba])
    else
      _undecoded -> false
    end
  end

  defp save(state, head, names) do
    directory = state.ui_sessions |> UiSessions.evidence_directory() |> Path.join(@gallery_folder)
    File.mkdir_p!(directory)

    copied = for name <- names, do: {name, File.cp(Map.fetch!(head, name), Path.join(directory, name))}

    with :ok <- all_read("change", copied), do: {:ok, Enum.map(names, &Path.join(directory, &1))}
  end

  defp reached_places(state) do
    with {:ok, base} <- read_git(state, ["merge-base", "origin/#{state.base_branch}", "HEAD"]),
         {:ok, changed} <- read_git(state, ["diff", "--name-only", "#{base}...HEAD"]) do
      base_manifest =
        with {:ok, yaml} <- read_git(state, ["show", "#{base}:#{@manifest_path}"]), {:ok, manifest} <- RepoManifest.parse(yaml), do: manifest, else: (_unread -> nil)

      {:ok, state.places_reached.(String.split(changed, "\n", trim: true), base_manifest)}
    end
  end

  defp read_git(state, arguments) do
    case git(state, arguments) do
      {output, 0} -> {:ok, String.trim(output)}
      {output, _status} -> {:error, {:qa_tool, "qa_places_failed", "what the change reaches could not be read (git #{hd(arguments)}): #{String.trim(output)}"}}
    end
  end

  defp merge_base(state) do
    case git(state, ["merge-base", "origin/#{state.base_branch}", "HEAD"]) do
      {output, 0} -> {:ok, String.trim(output)}
      {output, _status} -> gallery_failed("the merge-base of origin/#{state.base_branch} and HEAD could not be read: #{String.trim(output)}")
    end
  end

  defp short(sha), do: String.slice(sha, 0, 12)

  defp gallery_failed(detail), do: {:error, {:qa_tool, "qa_gallery_failed", "The Component Gallery could not be compared: #{detail}."}}

  # Every git call goes through the helper that keeps a diff driver from running.
  defp git(state, arguments), do: state.command.("git", GitConfigCommands.subcommand_args(arguments), state.workspace)

  defp command(program, arguments, directory), do: System.cmd(program, arguments, cd: directory, stderr_to_stdout: true)
end
