defmodule SymphonyElixir.Runner.UiTools do
  @moduledoc """
  The QA tools (`ui_*`) a QA run's agent drives apps with, answered by the runner in the run's
  sandbox. Each tool validates its arguments, calls the current target's UI adapter through its
  session (`SymphonyElixir.UiDriver.Session`), keeps what it shows as evidence, and turns a known
  gap into a reported result.

  A pass has one primary target: the product `ui_start_app` starts (its app environment,
  `SymphonyElixir.Runner.AppEnvironment`, then the adapter's `start`): with no
  product named it is the manifest's one app with a UI that is no catalog, and the call is refused
  when there are several. A catalog is one only by name, when an `app` of its own serves it
  (`served_catalogs/2`, a Storybook used as the page it is): it is started in place of the product it
  shows once that one is stopped, and that product in its place again the same way. `ui_open {component, state}`
  opens the product's catalog: on the catalog's own product (`catalog.product`) a second session
  is opened and started and becomes current; `ui_open {route}` and `ui_open {place, params}` make the
  primary current again. A place (`SymphonyElixir.RepoManifest.Places`) opens as its manifest says and
  answers once its proof is on screen (`SymphonyElixir.UiDriver.PlaceOpening`): the app stays open,
  unless the place needs other `launch_settings`, when it is started again in them and the answer says
  so (`restarted`). `ui_places` lists them, with the one `showing`,
  and what a start of the product takes (`start`: the window's sizes, the launch settings, which of them must be
  named, and an example call); with no app started it does so for each product the pass drives, which the manifest alone says.
  `ui_appearance` waits until the app drew the switch: the system's, or, for an app whose manifest says
  its appearance is kept in its page's local storage (`LaunchSettings.get_appearance_storage/2`), that
  storage, with the page loaded again (`reloaded`); on a catalog entry whose address carries its
  appearance (`{appearance}` in the catalog's `url_template`), which no switch of the system draws again, it
  opens the entry again in the one asked for (`opened_again`).
  `ui_catalog_list` and `ui_catalog_draw` ask the catalog's product too, and leave the current
  product as it was; a catalog with `draw_args` of a desktop app QA builds answers them by its built
  program, with no app started (`catalog_needs_no_app?/2`). A product whose `ui.target` names a `build` starts that build's artifact, built
  once per tree before the session starts; `ui_install` builds the build it installs (and the
  `feed` it serves) the same way. A
  session on a product whose app runs on another host is refused (`cross_host`): a pass does not
  span hosts.

  Results:

    * an adapter's answer as the protocol defines it, never with a field it does not name;
    * `{gap, adapter, reason}` for a tool the adapter declares `unsupported`, without calling the
      adapter (or when the adapter answers `gap`); the gap is added to the pass's gap list;
    * `{environment_fault: {detail, grant}}` when the host lacks what the adapter needs, such as an
      OS grant or an unlocked desktop session. It is answered once from the adapter, then from the
      pass for every later call on that product, so a missing grant never hangs, loops or fails QA;
    * `{error: {code, detail}}` otherwise, as a failed tool call.

  `ui_wait_for`, `ui_measure` and `ui_write_workspace_file` are the runner's own: built from `find` and `read`
  and file writes, every wait bounded here. So is `ui_keep_file`, which keeps a file the agent wrote
  in the pass's evidence folder, the workspace or under `$TMPDIR` (a command-line transcript, say) as the pass's evidence, as a
  picture or a report, by the path it answers. `ui_write_workspace_file` writes in the evidence folder
  (`SymphonyElixir.Runner.QaEvidence`), never in the clone. `ui_upload` reads the files of both
  they hand the app here, as `SymphonyElixir.WorkspaceFile` checks them (a regular file of at most
  1 MB, with no symlink on the way and no other hard link, read through one descriptor), and send
  their bytes and MIME type, as the adapter may run on another host.

  A name that matches nothing (`ui_find`, a target, `ui_wait_for`) answers with the names on the
  screen most like it, and the place it names when it names one (`SymphonyElixir.UiDriver.NearestNames`).
  For `ui_find` that is a result, `elements` empty and `none` saying so: whether an element is there is what
  it is asked. For a target and a wait it is an error, as what they were asked for was not done. An adapter
  answers no match as `not_found` to all three.

  A tool's target may be a locator, as `ui_find` takes it: Symphony finds it and acts on the one
  match, else the one visible match (more is `invalid_params`, none `not_found`). Every picture says
  what it shows, with no default (`SymphonyElixir.Runner.UiPictureTarget`): `ui_look` takes a
  `target`, and an action given `look`, the same choice, answers the view it left too (`view`, a
  shallow `ui_look`, kept as evidence). Arguments no schema would explain (a picture with no target,
  a `ui_find` or `ui_wait_for` that names no element, a handle written as a number,
  `SymphonyElixir.Runner.UiElementArguments`) are refused in words, with a call that works. A key is read in
  any of its usual spellings and sent by one name to every adapter (`SymphonyElixir.UiDriver.KeyPress`).
  A tool that raises answers a failed call
  (`tool_failed`); it never ends the run.

  A product the pass cannot give what it declares is refused with an `environment_fault` naming
  why, before anything starts: one of its `app.services` the host could not start (`services_faults`, why
  each did not, `SymphonyElixir.Runner.RunServices.start_before_walk/4`, or what `start_services`
  answers as the app starts, which names the service), or `app.secrets` on a desktop app
  (`symphony-desktop` holds no secret). Services the host started are on the sandbox's network,
  each at its name, and every command of a product's app gets their connection variables
  (`service_env`: `DATABASE_URL`, `REDIS_URL`, ...).

  The pass keeps what its host could not give it (`faults/1`), every kind a product met, each
  `kind` saying whose it is: `app` (the product's own app did not build or start, its log in the
  detail; the project's to fix, and cleared once the app starts), `secret` (the run holds no value
  for secrets its app names, listed in `secrets`; only a person gives them, and cleared once the
  app starts), `grant` (an OS grant only a person gives, named), `adapter` (the adapter's own
  environment), `place` (Symphony could not put the app on the place a check starts from, cleared once
  that place opens), `services` (the app services the host did not start) or `host` (what the host
  never gives, such as secrets on a desktop app). The run reports them when it ends, so Symphony
  can name the fix.
  """

  require Logger

  alias SymphonyElixir.AgentTools.{ArgumentShape, FailureAnswer}
  alias SymphonyElixir.FailureCause
  alias SymphonyElixir.MachinePlatform
  alias SymphonyElixir.RepoManifest
  alias SymphonyElixir.RepoManifest.{LaunchSettings, Places, Product, WindowSizes}
  alias SymphonyElixir.Runner.{AppEnvironment, AppServices, QaEvidence, SecretRedaction}
  alias SymphonyElixir.Runner.{UiElementArguments, UiLogs, UiPictureTarget, UiRedraw}
  alias SymphonyElixir.ToolNames
  alias SymphonyElixir.UiDriver.{Capabilities, CatalogEntries, Element, KeyPress, NearestNames}
  alias SymphonyElixir.UiDriver.{PlaceCheck, PlaceOpening, Protocol, Session}
  alias SymphonyElixir.Workspace
  alias SymphonyElixir.WorkspaceFile

  @tool_names ~w(ui_start_app ui_stop_app ui_app_status ui_open ui_places ui_look ui_find ui_click ui_type ui_key ui_scroll ui_read
                 ui_wait_for ui_measure ui_drag ui_hover ui_context_menu ui_resize ui_appearance ui_catalog_list
                 ui_catalog_draw ui_requests ui_logs ui_relaunch ui_install ui_update_feed ui_menu_bar ui_write_workspace_file
                 ui_device ui_sample ui_keep_file ui_upload ui_dialog ui_select ui_tabs)
  @methods_by_tool Map.new(Protocol.methods(), &{Protocol.tool(&1), &1})
  @passed_through ~w(ui_find ui_click ui_type ui_key ui_scroll ui_read ui_drag ui_hover ui_context_menu ui_resize
                     ui_appearance ui_requests ui_menu_bar ui_device ui_sample ui_update_feed ui_dialog ui_select ui_tabs)
  @locator_fields ~w(role name test_id text within)
  # The pixels the longer side of a crop's picture should have, for a detail of a few px to be read in it, and
  # the most pixels a px is drawn with for that.
  @readable_crop_pixels 400
  @most_crop_density 16
  @element_states ~w(enabled selected current focused expanded checked visible)
  @wait_fields ~w(state absent timeout_ms)
  # The roles that say no kind of element: whoever asks for one sees the words and not what holds them.
  @kindless_roles ~w(other text)
  # The params a passed-through tool takes a target in, and the tools that act on the app, which
  # answer the view they leave when asked (look: what its picture shows).
  @target_params ~w(target from to)
  @acting_tools ~w(ui_click ui_type ui_key ui_scroll ui_drag ui_hover ui_context_menu ui_resize ui_appearance ui_device ui_dialog ui_select ui_tabs)
  # The ways ui_scroll scrolls, one a call, each with the fields that ask for it.
  @scroll_ways [["by"], ["lines"], ["to"], ["reveal"]]
  @scroll_usage "Give one of: `lines`, a mouse wheel's steps, down when positive; `by`, a distance {x, y} in px; `to`, top or bottom. " <>
                  "With `target` (a locator, a handle or a point) it scrolls there, with none the page. " <>
                  "Or `target` alone, or `reveal` with a handle, to bring that element into view. " <>
                  ~s|For example {{tool:ui_scroll}} {"target":{"test_id":"items"},"lines":5}, or {{tool:ui_scroll}} {"to":"bottom"}.|
  @target_revealed "No distance was given, so the element was brought into view. To scroll inside it, give `lines`, `by` or `to`."
  @target_not_needed "`reveal` brings its element into view by itself: `target` was not needed and not used."
  @reloaded_for_appearance "the app keeps its appearance in its page's local storage, so what its manifest declares was stored and the page loaded again, in the other appearance too, to compare the two as freshly loaded: what was done on it since it opened is gone, and {{tool:ui_requests}} has what each load asked for"
  @appearance_missing "`settings` names no `appearance`: the app declares it, and there is no default."
  @shallow_depth 4
  # The longest side, in pixels, of a picture a model is shown as it is: a longer one is shown scaled down.
  @shown_whole_side 1_568
  # The longest side a window or a drawing is asked at (protocol.schema.json, resize_params).
  @max_side 16_384
  # The matches an ambiguous locator's answer names.
  @most_matches_said 5
  # The largest file Symphony keeps by default (`ledger.artifact_max_bytes`): a picture of a whole
  # 5120 by 2880 screen is 14 to 19 MB. What the ledger's own limit refuses is set aside with its
  # reason (`SymphonyElixir.PhaseSteps.RemoteSink`).
  @kept_file_max_bytes 52_428_800
  # The kinds of catalog another product's `app` can serve.
  @served_kinds [:storybook, :url]
  @picture_extensions ~w(.png .jpg .jpeg .gif)
  @call_timeout_ms 30_000
  # Each adapter's stop when the pass closes, all at once: within the closer's bound for them
  # (`SymphonyElixir.Runner.UiSessions`).
  @close_stop_timeout_ms 20_000
  # An install copies and registers an app (and may start a feed); a followed relaunch waits for
  # the app's updater, up to its wait_seconds.
  @install_timeout_ms 180_000
  # A gallery draw has the adapter's 120 s and 1 s per entry, and a little more for its answer to come back.
  @catalog_draw_timeout_ms 125_000
  @catalog_draw_entry_timeout_ms 1_000
  @catalog_argument %{"type" => "string", "description" => "The catalog to use, by its part id, when the app is shown by several (the pass names them)."}
  # A file ui_upload hands the app: its most bytes, how many files one upload gives,
  # and the name it takes on the device (protocol.schema.json, file_name).
  @max_file_bytes 1_048_576
  @max_upload_files 10
  @file_name ~r/^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$/
  @follow_wait_default_s 60
  @follow_slack_ms 30_000
  @wait_default_ms 10_000
  @wait_max_ms 60_000
  @wait_poll_ms 250
  @appearances ~w(light dark)
  # How long a started app has to show the window it is sized by.
  @window_wait_ms 15_000
  # How long an app has to draw the appearance it was switched to.
  @redraw_wait_ms 10_000
  # How long a place's proof has to show once its way was taken.
  @place_shown_ms 15_000
  # How long the screen may take to be read for the names nearest to one that matched nothing.
  @nearest_names_ms 10_000
  @log_lines 200

  @typedoc """
  What the MCP server takes from a tool: its JSON `output`, whether it `success`ed, and the paths of the
  `pictures` the agent is shown with it, when it has some.
  """
  @type tool_result :: %{String.t() => term()}

  @typedoc """
  An open session of the pass: its product, the session, the adapter's name and capabilities, and
  for an adapter that writes its evidence on the host, how to read a file of it back
  (`fetch_evidence`, given its path relative to the evidence directory).
  """
  @type entry :: %{
          required(:product) => Product.t(),
          required(:session) => pid(),
          required(:adapter) => String.t(),
          required(:capabilities) => Capabilities.t(),
          optional(:fetch_evidence) => evidence_fetch()
        }

  @typedoc "Reads one file of a session's evidence kept on the host, by its path relative to the evidence directory."
  @type evidence_fetch :: (String.t() -> {:ok, binary()} | {:error, term()})

  @typedoc "How `open_session` answers: an entry's session, adapter and capabilities, or why it could not open."
  @type opened ::
          {:ok,
           %{
             required(:session) => pid(),
             required(:adapter) => String.t(),
             required(:capabilities) => Capabilities.t(),
             optional(:fetch_evidence) => evidence_fetch()
           }}
          | {:error, {:environment_fault, map()}}
          | {:error, {String.t(), String.t()}}

  @typedoc """
  What the pass keeps as evidence (`SymphonyElixir.PhaseSteps.RemoteSink.keep_ui_evidence/2`): a
  `picture`, a `tree` or a `report` file, the `gaps` list so far, an environment `fault`,
  or a `note` the ticket should hold that is no fault. A file the adapter wrote on its host that did
  not come back is `lost`, with why. A file the agent wrote names its `source`, the file kept, and the
  hash of what was read there (`contents`).
  """
  @type evidence :: %{
          required(:kind) => :picture | :tree | :report | :gaps | :fault | :note,
          required(:label) => String.t(),
          optional(:path) => Path.t(),
          optional(:lost) => String.t(),
          optional(:bytes) => binary(),
          optional(:source) => Path.t(),
          optional(:contents) => binary()
        }

  defstruct manifest: nil,
            host: nil,
            subjects: [],
            workspace: nil,
            evidence_directory: nil,
            open_session: nil,
            app_options: [],
            # `faults`: why each of a QA run's services the host could not start before its walk did not;
            # `start`: what starts the ones an app needs.
            services: %{faults: %{}, start: nil},
            head_tree: nil,
            # Told a tool whose own code failed: its name, the reference its answer gives, and the error.
            on_crash: nil,
            # A coding run's: the tree its app started from, the arguments it started with, and what reads the
            # workspace's own manifest as it is now (nil: a QA pass's).
            rebuild: nil,
            timeouts: %{
              call_ms: @call_timeout_ms,
              catalog_draw_ms: {@catalog_draw_timeout_ms, @catalog_draw_entry_timeout_ms}
            },
            # How often a wait looks, and how long a window has to open, a switched appearance to be drawn
            # and a place's proof to show.
            waits: %{
              poll_ms: @wait_poll_ms,
              window_ms: @window_wait_ms,
              redraw_ms: @redraw_wait_ms,
              place_ms: @place_shown_ms
            },
            # The place opened last, by product, and what failed to open, by product and place.
            places: %{opened: %{}, failures: %{}, opening: false},
            sessions: %{},
            windows: %{},
            appearances: %{},
            altered: %{},
            earlier_logs: %{},
            current: nil,
            primary: nil,
            environments: %{},
            gaps: [],
            faults: %{},
            app_failures: %{},
            built: MapSet.new(),
            launched: %{},
            installed: MapSet.new(),
            relayed?: false,
            unstopped: %{},
            evidence: []

  @type t :: %__MODULE__{}

  @doc """
  The pass's state. Options: `manifest` (`t:SymphonyElixir.RepoManifest.t/0`), `host` (the platform
  the pass is on, `SymphonyElixir.MachinePlatform`, this machine's by default), `workspace`,
  `evidence_directory` (where adapters write pictures and the app environment its logs),
  `open_session` (`Product.t() -> opened()`, `SymphonyElixir.Runner.UiSessions.open_session/2`),
  `secrets` (the run's secret reader), `toolchain`, `head_tree` (the workspace's HEAD tree, git by
  default), `on_crash` (told a tool whose own code failed: its name, the reference its answer gives and the error), `built` (the `run` lines of the `app.builds` already made in the workspace from that tree, none by default: they are not made again), `call_timeout_ms`, `catalog_draw_timeout_ms` (`{base, per_entry}`: how long a draw of a list may take), `wait_poll_ms`, `window_wait_ms`, `redraw_wait_ms` (how long an app has to draw a switched appearance), `place_shown_ms` (how long a place's proof has to show), `app_options` (more options for
  `AppEnvironment.start/2`), `service_env` (the connection variables of the services the run
  started, `SymphonyElixir.Runner.AppServices.connection_env/2`: every app command gets them),
  `services_faults` (why each of the run's services the host could not start did not, by its name on the
  network; none by default), `start_services` (given the pass's manifest and the
  name of the product whose app environment is about to start, it starts the services they need that do not
  run yet and answers `{:ok, service_env}`, which stands in for that option, or `{:error, why}`,
  `SymphonyElixir.Runner.RunServices.start_for_app/5`; without it none is started), `read_software` (a coding run's: answers the
  workspace's own `%{manifest:, subjects:}` as it is now, `:unchanged` to keep the pass's, or
  `{:error, detail}` when its manifest is refused), `rebuild_on_change` (a coding run's: the app
  is stopped and started again, built from the workspace as it is, when `ui_start_app` or `ui_open`
  finds the workspace's tree (`head_tree`) changed since the app started) and `subjects` (the
  products the change reaches that the pass drives, `SymphonyElixir.Runner.QaSteps.subjects/1`; none:
  any the manifest has). The evidence directory is made here, before any adapter writes to it.
  """
  @spec new(keyword()) :: t()
  def new(options) do
    workspace = Keyword.fetch!(options, :workspace)
    evidence_directory = Keyword.fetch!(options, :evidence_directory)
    File.mkdir_p!(evidence_directory)

    app_options =
      [
        workspace: workspace,
        log_directory: QaEvidence.log_folder(evidence_directory),
        secrets: Keyword.get(options, :secrets, fn _name -> nil end),
        toolchain: Keyword.get(options, :toolchain),
        service_env: Keyword.get(options, :service_env, %{})
      ] ++
        Keyword.get(options, :app_options, [])

    head_tree = Keyword.get(options, :head_tree, &read_head_tree/1)

    %__MODULE__{
      manifest: Keyword.fetch!(options, :manifest),
      host: Keyword.get_lazy(options, :host, &MachinePlatform.current/0),
      subjects: Keyword.get(options, :subjects, []),
      workspace: workspace,
      evidence_directory: evidence_directory,
      open_session: Keyword.fetch!(options, :open_session),
      app_options: app_options,
      services: %{
        faults: Keyword.get(options, :services_faults, %{}),
        start: Keyword.get(options, :start_services) || fn _manifest, _product -> {:ok, app_options[:service_env]} end
      },
      head_tree: head_tree,
      on_crash: options[:on_crash] || (&unrecorded_crash/3),
      rebuild: rebuild(options),
      built: already_built(Keyword.get(options, :built, []), head_tree, workspace),
      timeouts: %{
        call_ms: Keyword.get(options, :call_timeout_ms, @call_timeout_ms),
        catalog_draw_ms: Keyword.get(options, :catalog_draw_timeout_ms, {@catalog_draw_timeout_ms, @catalog_draw_entry_timeout_ms})
      },
      waits: %{
        poll_ms: Keyword.get(options, :wait_poll_ms, @wait_poll_ms),
        window_ms: Keyword.get(options, :window_wait_ms, @window_wait_ms),
        redraw_ms: Keyword.get(options, :redraw_wait_ms, @redraw_wait_ms),
        place_ms: Keyword.get(options, :place_shown_ms, @place_shown_ms)
      }
    }
  end

  defp rebuild(options) do
    if Keyword.get(options, :rebuild_on_change, false),
      do: %{tree: nil, start: nil, read_software: Keyword.get(options, :read_software, fn _workspace -> :unchanged end)}
  end

  # A tree that can't be read has nothing made from it: the build says so when it is asked for.
  defp already_built([], _head_tree, _workspace), do: MapSet.new()

  defp already_built(lines, head_tree, workspace) do
    case head_tree.(workspace) do
      {:ok, tree} -> MapSet.new(lines, &{&1, tree})
      {:error, _detail} -> MapSet.new()
    end
  end

  @doc """
  The QA tools, as MCP tool specs. The pictures and reports the adapters write are paths relative
  to the pass's `evidence_directory`, which the descriptions of `ui_look` and `ui_sample` name, so
  the agent can name and read them, as do those of the tools that write, keep or send a file of it.
  """
  @spec tools(Path.t()) :: [map()]
  def tools(evidence_directory) do
    for name <- @tool_names do
      name |> tool_spec() |> name_evidence_directory(evidence_directory) |> QaEvidence.fill_prompt(evidence_directory)
    end
  end

  defp name_evidence_directory(%{"name" => "ui_look"} = spec, directory) do
    Map.update!(
      spec,
      "description",
      &(&1 <>
          " The picture comes with the answer. `picture` is its file, for a step's evidence: a path relative to #{directory}. " <>
          "When an answer comes with no picture, read #{directory}/<path>.")
    )
  end

  defp name_evidence_directory(%{"name" => "ui_sample"} = spec, directory),
    do: Map.update!(spec, "description", &(&1 <> " Its file is a path relative to #{directory}: read #{directory}/<path>."))

  defp name_evidence_directory(spec, _directory), do: spec

  @doc "The QA tools' names."
  @spec tool_names() :: [String.t()]
  def tool_names, do: @tool_names

  @doc "Runs the QA tool `name` with `arguments` (see the moduledoc)."
  @spec call(String.t(), map() | nil, t()) :: {tool_result(), t()}
  def call(name, arguments, state) do
    {body, state} =
      if name in @tool_names,
        do: run_on_current_build(name, arguments || %{}, state),
        else: {{:error, "not_found", "#{ToolNames.marker_or_given(name)} is not a QA tool"}, state}

    {body, pictures} = pictures_apart(body, state.evidence_directory)
    {body |> tool_result() |> put_present("pictures", pictures), state}
  end

  # The picture an agent is shown with a look, its own or an action's `view`: the look's `preview`, else its
  # picture when it is small enough to be shown as it is, else none (nil). The preview is no evidence, so
  # the answer does not name it.
  defp pictures_apart({:ok, %{"view" => %{"picture" => _picture} = look} = result}, directory),
    do: {{:ok, %{result | "view" => Map.delete(look, "preview")}}, shown_pictures(look, directory)}

  defp pictures_apart({:ok, %{"picture" => _picture, "picture_size" => _size} = look}, directory),
    do: {{:ok, Map.delete(look, "preview")}, shown_pictures(look, directory)}

  defp pictures_apart(body, _directory), do: {body, nil}

  defp shown_pictures(%{"preview" => preview}, directory), do: [Path.expand(preview, directory)]

  defp shown_pictures(%{"picture" => picture, "picture_size" => %{"width" => width, "height" => height}}, directory),
    do: if(max(width, height) <= @shown_whole_side, do: [Path.expand(picture, directory)])

  # A coding run's app is the one its workspace builds now: when the workspace changed since the app
  # started, `ui_start_app`, `ui_open` and the catalog's tools stop it, with its environment, and start
  # it again with the last start's arguments, so its `prepare` and its builds run again on what the
  # agent changed. A catalog opened with no app started is built again by the call itself.
  # Which app that is, and how it starts, is the workspace's manifest's to say as it is now
  # (`read_software`): one the agent just added is one it can open.
  defp run_on_current_build("ui_stop_app", arguments, %{rebuild: %{}} = state), do: remembering_start("ui_stop_app", arguments, state)

  defp run_on_current_build(name, arguments, %{rebuild: %{}} = state) when name in ["ui_start_app", "ui_open", "ui_catalog_list", "ui_catalog_draw"],
    do: with({:ok, state} <- with_current_software(state), do: run_on_build_of(state, name, arguments))

  defp run_on_current_build("ui_places", arguments, %{rebuild: %{}, sessions: sessions} = state) when sessions == %{},
    do: with({:ok, state} <- with_current_software(state), do: run_guarded("ui_places", arguments, state))

  defp run_on_current_build(name, arguments, state), do: run_guarded(name, arguments, state)

  defp with_current_software(state) do
    case state.rebuild.read_software.(state.workspace) do
      {:ok, %{manifest: _manifest, subjects: _subjects} = software} -> {:ok, Map.merge(state, software)}
      :unchanged -> {:ok, state}
      {:error, detail} -> {{:error, "invalid_params", detail}, state}
    end
  end

  defp run_on_build_of(state, name, arguments) do
    if changed_since_start?(state), do: rebuilt(name, arguments, state), else: remembering_start(name, arguments, state)
  end

  defp changed_since_start?(%{rebuild: %{tree: nil}}), do: false
  defp changed_since_start?(state), do: state.head_tree.(state.workspace) != {:ok, state.rebuild.tree}

  @rebuilt "the workspace changed since the app started, so it was built and started again"

  defp rebuilt(name, arguments, state) do
    last_start = state.rebuild.start
    {_stopped, state} = remembering_start("ui_stop_app", %{}, state)

    with {:restart, %{} = start} when name != "ui_start_app" <- {:restart, last_start},
         {{:ok, _started}, state} <- remembering_start("ui_start_app", start, state) do
      name |> remembering_start(arguments, state) |> told_rebuilt()
    else
      {:restart, _start} -> name |> remembering_start(arguments, state) |> told_rebuilt()
      failed_start -> failed_start
    end
  end

  defp told_rebuilt({{:ok, %{} = result}, state}), do: {{:ok, Map.put(result, "rebuilt", @rebuilt)}, state}
  defp told_rebuilt(answer), do: answer

  # What the app started from (the workspace's tree once it runs) and the arguments it started with.
  defp remembering_start("ui_start_app", arguments, state) do
    case run_guarded("ui_start_app", arguments, state) do
      {{:ok, _started}, state} = started ->
        {elem(started, 0), %{state | rebuild: %{state.rebuild | tree: workspace_tree(state), start: arguments}}}

      failed ->
        failed
    end
  end

  defp remembering_start("ui_stop_app", arguments, state) do
    {body, state} = run_guarded("ui_stop_app", arguments, state)
    {body, %{state | rebuild: %{state.rebuild | tree: nil, start: nil}}}
  end

  # A catalog that needs no app started starts itself here.
  defp remembering_start(name, arguments, state) do
    {body, state} = run_guarded(name, arguments, state)
    started_alone? = state.rebuild.tree == nil and state.sessions != %{}
    tree = if started_alone?, do: workspace_tree(state), else: state.rebuild.tree
    {body, %{state | rebuild: %{state.rebuild | tree: tree}}}
  end

  defp workspace_tree(state) do
    case state.head_tree.(state.workspace) do
      {:ok, tree} -> tree
      _unread -> nil
    end
  end

  @doc """
  Symphony's own start of the app (`ui_start_app`'s `arguments`), to see that it starts or to reach
  its catalog: a window or an appearance it does not name is left to the app, as when a person opens
  it. An agent opens the app to look at it, and `ui_start_app` refuses one that does not name them.
  """
  @spec start_app(map(), t()) :: {tool_result(), t()}
  def start_app(arguments, state) do
    {body, state} = run_guarded(:start_app, arguments, state)
    {tool_result(body), state}
  end

  @doc """
  Symphony's own list of the catalog: `ui_catalog_list`'s answer, each entry with its `sources_sha256` when the
  adapter tells it, one SHA-256 of all its states are drawn from. An agent's list leaves it out.
  """
  @spec list_entries(map(), t()) :: {tool_result(), t()}
  def list_entries(arguments, state) do
    {body, state} = run_guarded(:list_entries, arguments, state)
    {tool_result(body), state}
  end

  @doc """
  Symphony's own draw of catalog entries, all in one run of the gallery: `width` (px) and `entries`, each
  its `component`, `state` and `appearance`. Answers `drawn`, one per entry in their order: its
  `pictures`, or the `error` (`code`, `detail`) that kept it alone from being drawn.
  """
  @spec draw_entries(map(), t()) :: {tool_result(), t()}
  def draw_entries(arguments, state) do
    {body, state} = run_guarded(:draw_entries, arguments, state)
    {tool_result(body), state}
  end

  @doc """
  Symphony's own opening of a place, before a session walks a check there (`ui_open`'s `place` and
  `params`): `opened`, as `ui_open` answers it, or `failed`, its `code` and `detail` with the `picture`
  of what the app shows instead, kept as evidence. A failure is the pass's `place` fault (`faults/1`)
  until that place opens.
  """
  @spec open_place(map(), t()) :: {tool_result(), t()}
  def open_place(arguments, state) do
    {body, state} = run_guarded(:open_place, arguments, state)
    {tool_result(body), state}
  end

  @doc """
  Symphony's own check of `places`, by name, of the product `product`: each opened with its params'
  examples and proved, with the data that holds them, at `window` and in `appearance`
  (`SymphonyElixir.UiDriver.PlaceCheck`). Answers `checked`, one a place in their order, each with the
  `problem` that failed it when one did and `opened_ms`, how long it took to open.
  """
  @spec check_places(map(), t()) :: {tool_result(), t()}
  def check_places(arguments, state) do
    {body, state} = run_guarded(:check_places, arguments, state)
    {tool_result(body), state}
  end

  # A tool that raises or exits (arguments of a shape it does not expect, a session gone) answers a
  # failed call with the pass as it was before it.
  defp run_guarded(name, arguments, state) do
    case with_arguments_read(name, arguments) do
      {:ok, arguments} -> run(name, arguments, state)
      {:error, detail} -> {{:error, "invalid_params", detail}, state}
    end
  rescue
    exception -> {crashed(name, arguments, Exception.format(:error, exception, __STACKTRACE__), state), state}
  catch
    :exit, reason -> {crashed(name, arguments, Exception.format(:exit, reason, __STACKTRACE__), state), state}
  end

  # Each tool refuses in its own words what it knows to be wrong. An argument of a shape none foresaw is
  # refused here, never told as Symphony's fault.
  defp crashed(name, arguments, error, state) do
    schema = if name in @tool_names, do: tool_spec(name)["inputSchema"], else: %{}

    case ArgumentShape.check(schema, arguments) do
      {:error, {:argument_shape, detail}} -> {:error, "invalid_params", detail}
      :ok -> crashed(name, error, state)
    end
  end

  # The arguments may be the cause, so the agent is told to look at them too.
  defp crashed(name, error, state) do
    %{"code" => code, "reference" => reference} = FailureAnswer.crashed(ui_tool_name(name))
    Logger.error("runner.ui_tool_crashed tool=#{name} reference=#{reference} #{error}")
    state.on_crash.(to_string(name), reference, error)

    {:error, code,
     "Symphony itself failed while it ran `#{ui_tool_name(name)}`. Check that the arguments have the shape the tool describes; " <>
       "when they do, the fault is in Symphony's code: the ticket holds the error under the reference #{reference}, to quote if you report this."}
  end

  defp unrecorded_crash(_tool, _reference, _error), do: :ok

  defp ui_tool_name(name) when is_binary(name), do: ToolNames.marker_or_given(name)
  defp ui_tool_name(name), do: to_string(name)

  # An agent's call names its elements and its keys as it wrote them. Symphony's own calls name none.
  defp with_arguments_read("ui_key", arguments), do: KeyPress.read(arguments)
  defp with_arguments_read(tool, arguments) when is_binary(tool), do: UiElementArguments.read(tool, arguments)
  defp with_arguments_read(_own_call, arguments), do: {:ok, arguments}

  @doc "The gaps the pass met so far, in the order it met them."
  @spec gaps(t()) :: [map()]
  def gaps(%__MODULE__{gaps: gaps}), do: Enum.reverse(gaps)

  @typedoc "Something the pass's host could not give a product (see the moduledoc)."
  @type fault :: %{
          required(:kind) => String.t(),
          required(:product) => String.t(),
          required(:detail) => String.t(),
          optional(:grant) => String.t(),
          optional(:secrets) => [String.t()],
          optional(:command) => String.t(),
          optional(:exit_status) => non_neg_integer(),
          optional(:output) => String.t()
        }

  @fault_text_caps %{detail: 8_000, command: 2_000, output: 8_000}

  @doc "What the pass's host could not give its products (`t:fault/0`), by product name, every kind each met."
  @spec faults(t()) :: [fault()]
  def faults(%__MODULE__{faults: faults, app_failures: app_failures, places: %{failures: unopened}}) do
    unopened = Enum.group_by(unopened, fn {{product, _place, _params}, _fault} -> product end, &elem(&1, 1))
    products = [faults, app_failures, unopened] |> Enum.flat_map(&Map.keys/1) |> Enum.uniq() |> Enum.sort()

    for product <- products, fault <- Map.get(faults, product, []) ++ List.wrap(app_failures[product]) ++ Map.get(unopened, product, []) do
      named =
        fault
        |> Map.take(~w(grant secrets command exit_status output))
        |> Enum.flat_map(fn {key, value} -> reported(String.to_existing_atom(key), value) end)
        |> Map.new()

      Map.merge(%{kind: fault["kind"], product: product, detail: capped(fault["detail"], @fault_text_caps.detail)}, named)
    end
  end

  # What `run.finished` accepts of a fault's text (`SymphonyElixir.TicketEvents.Types`): a blank
  # command or output (a build that printed nothing) is left out, and a long one keeps its end
  # (the output and the detail) or its start (the command) within the cap.
  defp reported(key, value) when key in [:command, :output] and is_binary(value) do
    cond do
      String.trim(value) == "" -> []
      key == :command -> [{key, SecretRedaction.first_characters(value, @fault_text_caps.command)}]
      true -> [{key, capped(value, @fault_text_caps.output)}]
    end
  end

  defp reported(key, value), do: [{key, value}]

  defp capped(text, cap), do: if(String.length(text) > cap, do: SecretRedaction.last_characters(text, cap), else: text)

  @doc "The evidence the pass gathered since the last take, oldest first, and the state without it."
  @spec take_evidence(t()) :: {[evidence()], t()}
  def take_evidence(%__MODULE__{evidence: evidence} = state), do: {Enum.reverse(evidence), %{state | evidence: []}}

  @doc "Stops every app and closes every session of the pass: what did not stop is `settle_end/2`'s to say."
  @spec close(t()) :: t()
  def close(state) do
    {_stopped, _unstopped, state} = stop_everything(state, min(state.timeouts.call_ms, @close_stop_timeout_ms))
    state
  end

  @doc """
  The pass whose sessions were ended in the middle of what they did (`why`), no app asked to stop:
  whether each is gone is not known, and `settle_end/2`'s to say.
  """
  @spec abandon(t(), String.t()) :: t()
  def abandon(state, why) do
    open = for {name, entry} <- state.sessions, into: %{}, do: {name, unstopped(entry, why, :cut)}
    unknown = %{product: pass_name(state), detail: why, code: :cut, relayed?: state.relayed?}
    open = if open == %{}, do: %{unknown.product => unknown}, else: open
    %{state | sessions: %{}, environments: %{}, launched: %{}, installed: MapSet.new(), current: nil, unstopped: Map.merge(state.unstopped, open)}
  end

  @typedoc """
  What the host said of the pass once its sessions were closed (`SymphonyElixir.Runner.UiSessions.end_pass/2`):
  it looked and all is closed, what still runs, or why no one on the host looked. `:not_asked` when no
  session of the pass ran on the host.
  """
  @type host_end :: :closed | {:not_closed, String.t()} | {:not_checked, String.t()} | :not_asked

  @doc """
  The closed pass, settled as one of three things: closed and checked, with nothing to say but a note
  for an app that did not stop when asked and that the host then ended; still running, a `not_closed`
  fault naming the app, said by the host (`host_end`) or, when no one else looked, by its adapter; or not
  checked, a note with why, which is no fault: nothing is known to run, and nothing is said to be closed.
  """
  @spec settle_end(t(), host_end()) :: t()
  def settle_end(state, host_end) do
    settled = Enum.group_by(Map.values(state.unstopped), &settled_as(&1, host_end))
    state = %{state | unstopped: %{}}

    state =
      for %{product: product, detail: detail} <- Map.get(settled, :ended_by_host, []), reduce: state do
        state -> keep(state, %{kind: :note, label: "#{product} did not stop when asked (#{detail}); the host ended it and checked that it is gone"})
      end

    state =
      for detail <- unchecked(settled, host_end), reduce: state do
        state -> keep(state, %{kind: :note, label: "whether the app is closed was not checked: #{detail}"})
      end

    named_by_host = for {:not_closed, detail} <- [host_end], do: {pass_name(state), detail}
    details = Enum.map(Map.get(settled, :still_running, []), &{&1.product, &1.detail}) ++ named_by_host

    for {product, texts} <- Enum.group_by(details, &elem(&1, 0), &elem(&1, 1)), reduce: state do
      state -> state |> add_fault(product, "not_closed", %{detail: texts |> Enum.uniq() |> Enum.join("; ")}) |> elem(1)
    end
  end

  # An app its adapter did not stop. One on the host is the host's to say; when the host did not look,
  # or ran no session of it, the adapter's own word stands, and one that gave none (it was gone, it did
  # not answer, the call was cut short) leaves it unknown. What a stop left of the host itself (its
  # appearance, `environment_fault`) is still there whatever processes the host ended.
  defp settled_as(%{code: :environment_fault}, _host_end), do: :still_running
  defp settled_as(%{relayed?: true}, :closed), do: :ended_by_host
  defp settled_as(%{relayed?: true}, {:not_closed, _detail}), do: :still_running
  defp settled_as(%{code: code}, _host_end) when code in [:adapter_gone, :timeout, :cut], do: :not_checked
  defp settled_as(_unstopped, _host_end), do: :still_running

  defp unchecked(%{not_checked: unstopped}, {:not_checked, why}), do: Enum.map(unstopped, &"#{&1.product}: #{&1.detail}; #{why}")
  defp unchecked(%{not_checked: unstopped}, _host_end), do: Enum.map(unstopped, &"#{&1.product}: #{&1.detail}")
  defp unchecked(%{still_running: _unstopped}, {:not_checked, why}), do: [why]
  defp unchecked(_settled, {:not_checked, why}), do: [why <> ". No adapter said its app still runs"]
  defp unchecked(_settled, _host_end), do: []

  defp pass_name(state), do: state.primary || List.first(state.subjects) || "the pass"

  defp tool_result({:ok, result}), do: %{"output" => Jason.encode!(result), "success" => true}
  defp tool_result({:gap, gap}), do: %{"output" => Jason.encode!(gap), "success" => true}
  defp tool_result({:fault, fault}), do: %{"output" => Jason.encode!(%{"environment_fault" => fault}), "success" => true}
  defp tool_result({:error, code, detail, facts}), do: %{"output" => Jason.encode!(%{"error" => Map.merge(facts, %{"code" => code, "detail" => detail})}), "success" => false}
  defp tool_result({:error, code, detail}), do: %{"output" => Jason.encode!(%{"error" => %{"code" => code, "detail" => detail}}), "success" => false}

  ## The tools

  # What an app stores for its appearance is its manifest's to say, never the pass's.
  defp run("ui_appearance", arguments, state) when is_map_key(arguments, "local_storage") do
    {{:error, "invalid_params", "{{tool:ui_appearance}} takes no `local_storage`: what an app stores for its appearance is what its manifest declares. Nothing was switched."}, state}
  end

  defp run("ui_appearance", arguments, state) do
    action = Map.drop(arguments, ~w(look crop))

    case UiPictureTarget.read("ui_appearance", "look", arguments) do
      {:ok, picture} ->
        on_current(state, "ui_appearance", Protocol.asked_variants("appearance", action), fn entry, state ->
          switch_appearance(state, entry, appearance_of(state, entry.product).catalog_entry, action, picture)
        end)

      {:error, detail} ->
        {{:error, "invalid_params", detail}, state}
    end
  end

  defp run("ui_scroll", arguments, state) do
    action = arguments |> Map.drop(~w(look crop)) |> without_zero_distances()

    with {:ok, picture} <- UiPictureTarget.read("ui_scroll", "look", arguments),
         nil <- scroll_problem(action) do
      {action, note} = without_needless_target(action)
      "ui_scroll" |> pass_through(action, picture, state) |> with_note(note)
    else
      {:error, detail} -> {{:error, "invalid_params", detail}, state}
      problem -> {{:error, "invalid_params", problem}, state}
    end
  end

  defp run(tool, arguments, state) when tool in @acting_tools do
    case UiPictureTarget.read(tool, "look", arguments) do
      {:ok, picture} -> pass_through(tool, Map.drop(arguments, ~w(look crop)), picture, state)
      {:error, detail} -> {{:error, "invalid_params", detail}, state}
    end
  end

  defp run("ui_find", %{"within" => handle} = arguments, state) when is_binary(handle) and map_size(arguments) == 1,
    do: on_current(state, "ui_find", [], &elements_inside(&2, &1, handle))

  defp run("ui_find", arguments, state) do
    case locator_problem("ui_find", arguments, []) do
      nil -> on_current(state, "ui_find", [], &find_told(&2, &1, plain_text_by_text(arguments)))
      detail -> {{:error, "invalid_params", detail}, state}
    end
  end

  defp run(tool, arguments, state) when tool in @passed_through, do: pass_through(tool, arguments, nil, state)

  defp run("ui_relaunch", arguments, state) do
    timeout_ms = if arguments["follow_update"], do: (arguments["wait_seconds"] || @follow_wait_default_s) * 1_000 + @follow_slack_ms

    on_current(state, "ui_relaunch", Protocol.asked_variants("relaunch", arguments), fn entry, state ->
      # The app's own log begins again with it.
      state = %{state | earlier_logs: Map.new(state.earlier_logs, fn {name, logs} -> {name, if(name == entry.product.name, do: %{logs | entries: 0}, else: logs)} end)}
      state = with_appearance(state, entry.product, one_tab())
      state |> request(entry, "relaunch", arguments, timeout_ms) |> keep_report(entry) |> sized_again(entry)
    end)
  end

  defp run("ui_start_app", arguments, state) do
    with {{:ok, started}, state} <- start_app(arguments, state, &opening/3), do: {{:ok, Map.put(started, "app", driven(state.sessions[state.primary]))}, state}
  end

  defp run(:start_app, arguments, state), do: start_app(arguments, state, &opening_left_to_app/3)

  defp run("ui_stop_app", _arguments, state) do
    case stop_everything(state, state.timeouts.call_ms) do
      {stopped, [], state} -> {{:ok, stopped}, state}
      {_stopped, unstopped, state} -> {{:error, "app_not_stopped", Enum.map_join(unstopped, "; ", &"#{&1.product}: #{&1.detail}")}, state}
    end
  end

  defp run("ui_app_status", _arguments, state) do
    on_current(state, "ui_app_status", [], fn entry, state ->
      case request(state, entry, "status", %{}) do
        {{:ok, status}, state} -> with_environment_health(state, entry, status)
        other -> other
      end
    end)
  end

  # What it opened is pictured in the same call, as an action's view is.
  defp run("ui_open", arguments, state) when is_map_key(arguments, "look") or is_map_key(arguments, "crop") do
    case UiPictureTarget.read("ui_open", "look", arguments) do
      {:ok, picture} -> "ui_open" |> run(Map.drop(arguments, ~w(look crop)), state) |> pictured(picture)
      {:error, detail} -> {{:error, "invalid_params", detail}, state}
    end
  end

  defp run("ui_open", %{"place" => _name} = arguments, state) do
    case {Map.keys(arguments) -- ~w(place params), state.sessions[state.primary]} do
      {[_ | _] = others, _entry} ->
        {{:error, "invalid_params", "{{tool:ui_open}} takes `place` with `params` alone, not #{Enum.map_join(others, ", ", &"`#{&1}`")}. Nothing was opened."}, state}

      {[], nil} ->
        no_session(state)

      {[], entry} ->
        case Places.resolve(entry.product, arguments["place"], arguments["params"]) do
          {:ok, destination} ->
            on_session(state, entry, "ui_open", way_variants(destination), &open_place(&2, &1, destination))

          {:error, detail} ->
            {{:error, "invalid_params", "#{detail} Nothing was opened."}, state}
        end
    end
  end

  defp run(:open_place, arguments, state) do
    asked = {pass_name(state), arguments["place"], arguments["params"] || %{}}
    state = put_in(state.places.opening, false)

    case run("ui_open", Map.take(arguments, ~w(place params)), state) do
      {{:ok, opened}, state} ->
        {{:ok, %{"opened" => opened}}, %{state | places: Map.update!(state.places, :failures, &Map.delete(&1, asked))}}

      {failed, state} ->
        {code, detail} = failure_of(failed)
        opening = if state.places.opening, do: true
        {picture, state} = picture_of_what_shows(state)
        fault = %{"kind" => "place", "detail" => "#{code}: #{detail}" <> if(picture, do: " Picture of what shows: #{picture}.", else: "")}
        state = put_in(state.places.failures[asked], fault)
        {{:ok, %{"failed" => %{"code" => code, "detail" => detail} |> put_present("picture", picture) |> put_present("opening", opening)}}, state}
    end
  end

  defp run("ui_places", _arguments, state) do
    case state.sessions[state.primary] do
      nil -> {{:ok, places_before_start(state)}, state}
      entry -> on_session(state, entry, "ui_places", [], &list_places(&2, &1))
    end
  end

  defp run(:check_places, %{"product" => _product, "places" => names} = arguments, state) do
    with {:ok, product} <- primary_product(arguments, state),
         [] <- names -- Map.keys(Places.declared(product)) do
      check_groups(state, product, names, arguments)
    else
      {:error, code, detail} -> {{:error, code, detail}, state}
      unknown -> {{:error, "invalid_params", "#{product_name(arguments)} has no place named #{Enum.join(unknown, ", ")}"}, state}
    end
  end

  defp run("ui_open", %{"back" => _back} = arguments, state) when is_map_key(arguments, "window") or is_map_key(arguments, "appearance") do
    {{:error, "invalid_params", "{{tool:ui_open}} takes `window` and `appearance` with a route or a catalog entry: `back` keeps the ones the app is open in. Nothing was opened."}, state}
  end

  defp run("ui_open", %{"route" => route} = arguments, state) when is_binary(route) do
    case state.sessions[state.primary] do
      nil -> no_session(state)
      entry -> open_route_as_asked(state, entry, route, arguments)
    end
  end

  defp run("ui_open", %{"component" => component, "state" => entry_state} = arguments, state) when is_binary(component) and is_binary(entry_state) do
    case catalog_owner(state, arguments) do
      nil -> no_session(state)
      owner -> open_catalog(state, owner, arguments)
    end
  end

  defp run("ui_open", %{"back" => true}, state) do
    on_current(state, "ui_open", ["ui_open.back"], fn entry, state ->
      case request(state, entry, "open", %{"back" => true}) do
        {{:ok, back}, state} -> {{:ok, back}, left_catalog_entry(state, entry.product)}
        not_back -> not_back
      end
    end)
  end

  defp run("ui_open", _arguments, state), do: {{:error, "invalid_params", "{{tool:ui_open}} takes a place, a route, a component and a state, or back"}, state}

  defp run("ui_look", arguments, state) do
    case UiPictureTarget.read("ui_look", "target", arguments) do
      {:ok, picture} -> look(Map.merge(arguments, picture), state)
      {:error, detail} -> {{:error, "invalid_params", detail}, state}
    end
  end

  defp run("ui_keep_file", %{"path" => path}, state) when is_binary(path), do: keep_agent_file(state, path)
  defp run("ui_keep_file", _arguments, state), do: {{:error, "invalid_params", "{{tool:ui_keep_file}} takes a path"}, state}

  defp run("ui_logs", arguments, state) do
    case UiLogs.problem(arguments) do
      nil -> logs(arguments, state)
      problem -> {{:error, "invalid_params", problem}, state}
    end
  end

  defp run("ui_catalog_list", arguments, state) do
    {body, state} = run(:list_entries, arguments, state)
    {without_sources(body), state}
  end

  defp run(:list_entries, arguments, state) do
    case catalog_owner(state, arguments) do
      nil -> no_session(state)
      owner -> on_catalog(state, owner, {"ui_catalog_list", Map.get(arguments, "catalog")}, "catalog_list", %{})
    end
  end

  defp run("ui_catalog_draw", arguments, state) do
    case catalog_owner(state, arguments) do
      nil -> no_session(state)
      owner -> draw_asked(state, owner, arguments)
    end
  end

  defp run(:draw_entries, arguments, state) do
    case catalog_owner(state, arguments) do
      nil -> no_session(state)
      owner -> on_catalog(state, owner, {"ui_catalog_draw", nil}, "catalog_draw", Map.delete(arguments, "product"))
    end
  end

  defp run("ui_install", arguments, state) do
    variants = Protocol.asked_variants("install", arguments)
    on_current(state, "ui_install", variants, &install(&2, &1, arguments))
  end

  defp run("ui_wait_for", arguments, state) do
    case locator_problem("ui_wait_for", arguments, @wait_fields) do
      nil -> arguments |> plain_text_by_text() |> wait_for_element(state)
      detail -> {{:error, "invalid_params", detail}, state}
    end
  end

  defp run("ui_measure", %{"handles" => [_ | _] = handles}, state) do
    on_current(state, "ui_measure", [], fn entry, state -> measure(state, entry, handles, []) end)
  end

  defp run("ui_measure", _arguments, state), do: {{:error, "invalid_params", "{{tool:ui_measure}} takes handles: one or more element handles"}, state}

  defp run("ui_write_workspace_file", arguments, state), do: write_workspace_file(state, arguments)

  # Files to a target (a file input, a button that opens the file picker, a drop zone), else into the Downloads.
  defp run("ui_upload", %{"from" => [_ | _] = paths} = arguments, state) when length(paths) <= @max_upload_files do
    destination = if is_map(arguments["target"]), do: %{"target" => arguments["target"]}, else: %{"to" => "downloads"}

    case Enum.reduce_while(paths, {:ok, []}, &add_upload_file(state, &1, &2)) do
      {:ok, files} ->
        params = Map.put(destination, "files", Enum.reverse(files))
        on_current(state, "ui_upload", Protocol.asked_variants("upload", params), &act(&2, &1, "upload", params, nil))

      {:error, code, detail} ->
        {{:error, code, detail}, state}
    end
  end

  defp run("ui_upload", _arguments, state),
    do: {{:error, "invalid_params", "{{tool:ui_upload}} takes from: 1 to #{@max_upload_files} files in the workspace, and a target to give them to, else they go to the device's Downloads"}, state}

  # What the agent drives, and with what: told once, as the app starts.
  defp driven(%{product: product, adapter: adapter}) do
    %{"product" => product.name, "platform" => Atom.to_string(product.platform), "adapter" => adapter}
    |> put_present("places", product |> Places.list() |> present())
  end

  defp present([]), do: nil
  defp present(places), do: places

  defp pass_through(tool, arguments, picture, state) do
    method = Map.fetch!(@methods_by_tool, tool)
    on_current(state, tool, Protocol.asked_variants(method, arguments), &act(&2, &1, method, arguments, picture))
  end

  defp look(arguments, state) do
    on_current(state, "ui_look", Protocol.asked_variants("look", arguments), fn entry, state ->
      take_look(state, entry, shown_look_params(arguments))
    end)
  end

  # Why a call names no element to look for, with the calls that do; nil when it names one.
  defp locator_problem(tool, arguments, other_fields) do
    unknown = Map.keys(arguments) -- (@locator_fields ++ other_fields)
    named = Enum.filter(~w(role name test_id text), &(is_binary(arguments[&1]) and arguments[&1] != ""))

    problem =
      cond do
        unknown != [] -> "#{ToolNames.marker_or_given(tool)} takes no #{Enum.map_join(unknown, ", ", &"`#{&1}`")}."
        named == [] -> "#{ToolNames.marker_or_given(tool)} was not told which element."
        arguments["state"] not in [nil | @element_states] -> "`state` is #{Jason.encode!(arguments["state"])}, not one of #{Enum.join(@element_states, ", ")}."
        true -> nil
      end

    if problem, do: "#{problem} #{locator_usage(tool)}"
  end

  # A plain text has no name but its words, so the name asked of one is the text to find: as a name it would
  # match nothing, and a wait for it to go would end at once.
  defp plain_text_by_text(%{"role" => "text", "name" => name} = locator) when is_binary(name) and name != "" and not is_map_key(locator, "text"),
    do: locator |> Map.delete("name") |> Map.put("text", name)

  defp plain_text_by_text(locator), do: locator

  # A distance of 0 says nothing of how to scroll: it is as if it was not given.
  defp without_zero_distances(arguments) do
    distances = with %{} = by <- arguments["by"], do: Map.reject(by, fn {_way, distance} -> distance == 0 end)
    Map.reject(put_present(arguments, "by", distances), fn {field, value} -> (field == "lines" and value == 0) or (field == "by" and value == %{}) end)
  end

  # Revealing an element scrolls every container that holds it, so a target beside it adds nothing, and is
  # said to when it is not that same element's handle. A target alone is an element to reveal, which is
  # sent as one once it is found (`sent_params/2`).
  defp without_needless_target(%{"reveal" => handle, "target" => target} = action),
    do: {Map.delete(action, "target"), if(target != %{"handle" => handle}, do: @target_not_needed)}

  defp without_needless_target(action), do: {action, if(Map.keys(action) == ["target"], do: @target_revealed)}

  defp with_note({{:ok, result}, state}, note) when is_binary(note), do: {{:ok, Map.put(result, "note", note)}, state}
  defp with_note(answer, _note), do: answer

  # Why a scroll's arguments say no one way to scroll, with the calls that do; nil when they do
  # (protocol.schema.json, scroll_params). An `x` and `y` of their own could be a place or a distance, so neither is taken: both are said, with the
  # numbers given.
  defp scroll_problem(arguments) when is_map_key(arguments, "x") or is_map_key(arguments, "y") do
    given = Map.take(arguments, ~w(x y))
    pointer = if map_size(given) == 2 and arguments["target"] == nil, do: "To scroll with the pointer there: `target` #{Jason.encode!(%{"point" => given})}, with `lines`, `by` or `to`. "

    "{{tool:ui_scroll}} takes no `x` and `y` of its own. #{pointer}To scroll that far: `by` #{Jason.encode!(given)}. Nothing was scrolled."
  end

  defp scroll_problem(arguments) do
    ways = Enum.filter(@scroll_ways, fn fields -> Enum.any?(fields, &Map.has_key?(arguments, &1)) end)

    problem =
      case {Map.keys(arguments) -- ["target" | List.flatten(@scroll_ways)], ways} do
        {[_ | _] = unknown, _ways} -> "{{tool:ui_scroll}} takes no #{Enum.map_join(unknown, ", ", &"`#{&1}`")}."
        {[], []} -> unscrolled_problem(arguments["target"])
        {[], [_one, _other | _more]} -> "{{tool:ui_scroll}} takes one way to scroll a call, and was given #{length(ways)}."
        {[], [way]} -> scroll_way_problem(way, arguments)
      end

    if problem, do: "#{problem} #{@scroll_usage}"
  end

  # A point names no element to bring into view.
  defp unscrolled_problem(%{} = target) when not is_map_key(target, "point"), do: nil
  defp unscrolled_problem(_point_or_none), do: "{{tool:ui_scroll}} was not told how far to scroll."

  defp scroll_way_problem(["to"], %{"to" => edge}) when edge not in ["top", "bottom"], do: "`to` is #{Jason.encode!(edge)}, not top or bottom."
  defp scroll_way_problem(_way, _arguments), do: nil

  # `opening` reads what the app is opened in from the product, the arguments and the settings picked.
  defp start_app(arguments, state, opening) do
    with {:ok, product} <- primary_product(arguments, state),
         {:ok, picks, launch} <- launch_settings(state, product, arguments),
         {:ok, window} <- opening.(product, arguments, picks),
         :ok <- as_launched(state, product),
         catalog = catalog_in(state, product),
         {:ok, entry, result, state} <- start_session(state, product, catalog, {picks, launch, window}) do
      %{state | primary: product.name, current: product.name} |> open_at(entry, result, window) |> made_ready(entry, picks)
    else
      {:error, code, detail} -> {{:error, code, detail}, state}
      {:halt, body, state} -> {body, state}
    end
  end

  # A running app the pass changed in what a start does not set again (its size and its light or dark it
  # does) is not the one a launch gives: it is started anew, which sets all of it.
  defp as_launched(state, %{name: name}) do
    change = state.altered[name]

    # A build installed over it has its own words (`start_session/4`).
    if change == nil or state.sessions[name] == nil or name in state.installed,
      do: :ok,
      else: {:error, "app_running", "#{name} is running with #{change} since its launch: stop it with {{tool:ui_stop_app}}, then start it"}
  end

  defp altered(state, name, change), do: %{state | altered: Map.put(state.altered, name, change)}

  defp altered_by(state, %{product: %{name: name}}, "device", _arguments), do: altered(state, name, "its device's rotation or font scale changed")
  defp altered_by(state, %{product: %{name: name}}, "appearance", %{"reduced_motion" => _asked}), do: altered(state, name, "reduced motion changed")
  defp altered_by(state, _entry, _method, _arguments), do: state

  # How whoever starts the app opens it: the size of its window, when it has one of its own, and the
  # appearance, when it declares one. Neither has a default, so a call without is refused before
  # anything starts, with what to choose from.
  defp opening(product, arguments, picks) do
    window = opening_window(product, arguments)
    unnamed_appearance = LaunchSettings.appearance?(product) and not Map.has_key?(picks, "appearance")

    case {window, unnamed_appearance} do
      {{:ok, _size}, false} -> window
      {{:ok, _size}, true} -> {:error, "invalid_params", refused_opening(product, arguments, [@appearance_missing])}
      {{:error, problem}, true} -> {:error, "invalid_params", refused_opening(product, arguments, [problem, @appearance_missing])}
      {{:error, problem}, false} -> {:error, "invalid_params", refused_opening(product, arguments, [problem])}
    end
  end

  defp opening_left_to_app(_product, %{} = arguments, _picks) when not is_map_key(arguments, "window"), do: {:ok, nil}

  defp opening_left_to_app(product, arguments, _picks) do
    case opening_window(product, arguments) do
      {:error, problem} -> {:error, "invalid_params", refused_opening(product, arguments, [problem])}
      window -> window
    end
  end

  defp opening_window(product, arguments) do
    cond do
      WindowSizes.window?(product) -> WindowSizes.resolve(product, arguments["window"])
      is_nil(arguments["window"]) -> {:ok, nil}
      true -> {:error, "#{product.name} has no window of its own to size, so it takes no `window`."}
    end
  end

  defp refused_opening(product, arguments, problems) do
    sizes = if WindowSizes.window?(product) and problems != [@appearance_missing], do: [WindowSizes.choices(product)], else: []
    settings = if @appearance_missing in problems, do: ["Its launch settings: #{product |> LaunchSettings.describe() |> Enum.join("; ")}."], else: []
    Enum.join(problems ++ ["Nothing was started."] ++ sizes ++ settings ++ ["For example {{tool:ui_start_app}} #{Jason.encode!(opening_example(product, arguments))}."], " ")
  end

  @doc "The arguments of a `ui_start_app` that starts `product`: the call as it was made (`arguments`), with what it lacked or had wrong."
  @spec opening_example(Product.t(), map()) :: map()
  def opening_example(product, arguments \\ %{}) do
    window =
      case {WindowSizes.window?(product), opening_window(product, arguments)} do
        {false, _size} -> nil
        {true, {:ok, _size}} -> arguments["window"]
        {true, _wrong} -> WindowSizes.example(product)
      end

    settings =
      if LaunchSettings.appearance?(product),
        do: Map.put_new(Map.get(arguments, "settings", %{}), "appearance", "light"),
        else: Map.get(arguments, "settings")

    %{"product" => product.name} |> put_present("window", window) |> put_present("settings", settings)
  end

  # The app at the size asked, before the start answers: the answer's `window` is the size it really
  # has, beside the size asked when the app or the screen did not give it. An app may answer before it
  # shows its window, so one that cannot be sized yet is asked again.
  defp open_at(state, %{product: %{platform: :web}}, result, nil) do
    {{:ok, Map.put(result, "window_note", "no size was named, so the page has the size of the browser's own window: the browser's choice, not Symphony's")}, state}
  end

  defp open_at(state, _entry, result, nil), do: {{:ok, result}, state}

  defp open_at(state, entry, result, size) do
    case Capabilities.status(entry.capabilities, "ui_resize") do
      {:unsupported, reason} -> {{:ok, Map.put(result, "window_note", "the window has the size the app opens at: #{reason}")}, state}
      _sizes -> open_at(state, entry, result, size, System.monotonic_time(:millisecond) + state.waits.window_ms)
    end
  end

  defp open_at(state, entry, result, {width, height} = size, deadline) do
    case request(state, entry, "resize", %{"width" => width, "height" => height}) do
      {{:ok, %{"width" => ^width, "height" => ^height} = window}, state} ->
        {{:ok, Map.put(result, "window", window)}, sized(state, entry, window)}

      {{:ok, window}, state} ->
        asked = %{"width" => width, "height" => height}
        note = "the window could not take the size asked, #{width}x#{height} px: it is #{window["width"]}x#{window["height"]}"
        {{:ok, Map.merge(result, %{"window" => window, "window_asked" => asked, "window_note" => note})}, sized(state, entry, window)}

      {{:error, code, detail}, state} ->
        if code != "app_crashed" and System.monotonic_time(:millisecond) < deadline do
          Process.sleep(state.waits.poll_ms)
          open_at(state, entry, result, size, deadline)
        else
          {{:error, code, "#{entry.product.name} started, and its window could not be made #{width}x#{height} px: #{detail}"}, state}
        end

      other ->
        other
    end
  end

  defp sized(state, entry, %{"width" => width, "height" => height}), do: %{state | windows: Map.put(state.windows, entry.product.name, {width, height})}

  # An app started again opens at the size it picks itself: it is given the one it had, the last the
  # pass asked for, before anything looks at it.
  defp sized_again({{:ok, result}, state} = answer, %{product: product} = entry) do
    case state.windows[product.name] do
      nil -> answer
      size -> open_at(state, entry, result, size)
    end
  end

  defp sized_again(failed, _entry), do: failed

  # An install starts again an app that runs, and leaves a stopped one as it is. What goes wrong
  # with the app after it is answered as such, saying the install itself was done.
  defp sized_unless_stopped({{:ok, %{"installed" => build}} = answer, state}, entry) do
    case request(state, entry, "status", %{}) do
      {{:ok, %{"state" => "stopped"}}, state} -> {answer, state}
      {{:ok, %{"state" => "crashed"} = status}, state} -> {{:error, "app_crashed", crashed_after_install(build, entry, status)}, state}
      {{:ok, _running_or_not_responding}, state} -> {answer, state} |> sized_again(entry) |> after_install(build)
      failed -> after_install(failed, build)
    end
  end

  defp sized_unless_stopped(failed, _entry), do: failed

  defp crashed_after_install(build, entry, status) do
    "#{build} is installed, and #{entry.product.name} is not running: #{status["detail"]}. {{tool:ui_app_status}} gives its crash reports, {{tool:ui_relaunch}} starts it."
  end

  defp after_install({{:error, code, detail}, state}, build), do: {{:error, code, "#{build} is installed, and then: #{detail}"}, state}
  defp after_install(answer, _build), do: answer

  # The appearance is the platform's own switch (the desktop's setting, the browser's colour scheme,
  # the device's night mode), and the app goes on running. The answer waits until the app has drawn it:
  # its window's picture is another one, and then holds still. One that stays as it was does not follow
  # the system: the platform is put back, so a second call looks again, and the call fails saying so.
  # An app that keeps its appearance in its page's storage is switched there (`switch_stored/3`).
  defp set_appearance(state, entry, action, picture) do
    switch = if LaunchSettings.stores_appearance?(entry.product), do: &switch_stored/3, else: &switch_platform/3

    with {{:ok, result}, state} <- switch.(state, entry, action) do
      answer = {{:ok, result}, now_in(state, entry.product, result["mode"])}
      if picture, do: with_view(answer, entry, picture), else: answer
    end
  end

  defp switch_platform(state, entry, action) do
    with {{:ok, before}, state} <- window_picture(state, entry),
         {{:ok, result}, state} <- act(state, entry, "appearance", action, nil),
         {:ok, state} <- redrawn(state, entry, before, result) do
      {{:ok, result}, state}
    end
  end

  # Loading a page again changes more than its colours: its scroll, what was open in it. So the page is
  # compared with itself, loaded with the other appearance's storage and then with the one asked for, each
  # after a load that already dropped what was done on it. In the one it has already nothing is loaded.
  defp switch_stored(state, entry, action) do
    with {{:ok, result}, stored_before, state} <- switch_as_declared(state, entry, action) do
      if result["was"] == result["mode"],
        do: {{:ok, result}, state},
        else: compare_appearances(state, entry, result, stored_before)
    end
  end

  defp compare_appearances(state, %{product: product} = entry, %{"mode" => mode, "was" => was} = result, stored_before) do
    other = was || Enum.find(LaunchSettings.values(product, "appearance"), &(&1 != mode))
    other_storage = (other && LaunchSettings.get_appearance_storage(product, other)) || stored_before
    asked = %{"mode" => mode, "local_storage" => LaunchSettings.get_appearance_storage(product, mode)}

    with {{:ok, _loaded}, state} <- request(state, entry, "appearance", %{"mode" => other || mode, "local_storage" => other_storage}),
         {{:ok, before}, state} <- settled_picture(state, entry),
         {{:ok, _loaded}, state} <- request(state, entry, "appearance", asked),
         deadline = System.monotonic_time(:millisecond) + state.waits.redraw_ms,
         {:ok, state} <- await_redraw(state, entry, {before, before, %{result | "was" => other}}, deadline) do
      {{:ok, result}, state}
    else
      {failed, state} ->
        switch_back = %{"mode" => was || mode, "local_storage" => stored_before}
        put_appearance_back(state, entry, {was || "what its page stored before", switch_back}, failed)
    end
  end

  # The page's window once two looks agree, so what it shows on its way to being drawn is never compared.
  defp settled_picture(state, entry) do
    deadline = System.monotonic_time(:millisecond) + state.waits.redraw_ms

    with {{:ok, bytes}, state} <- window_picture(state, entry),
         {{:ok, first}, state} <- compared(state, entry, bytes, []) do
      settled_picture(state, entry, first, deadline)
    end
  end

  defp settled_picture(state, entry, last, deadline) do
    Process.sleep(state.waits.poll_ms)
    late? = System.monotonic_time(:millisecond) >= deadline

    with {{:ok, bytes}, state} <- window_picture(state, entry),
         {{:ok, now}, state} <- compared(state, entry, bytes, [last]) do
      cond do
        not UiRedraw.differ?(last, now) -> {{:ok, now}, state}
        late? -> {{:error, "app_not_redrawn", never_settled(state, entry)}, state}
        true -> settled_picture(state, entry, now, deadline)
      end
    end
  end

  defp never_settled(state, %{product: product}),
    do: "#{product.name}'s page, loaded again to compare its light and dark, was still changing #{state.waits.redraw_ms} ms later, so whether it follows the switch is not known."

  defp switch_appearance(state, entry, nil, action, picture), do: set_appearance(state, entry, action, picture)

  # A catalog entry whose address carries its appearance is drawn in it by that address, never by the
  # switch: it is opened again in the one asked for, in the window as it is, and answers once it
  # drew. In the one it shows already nothing is opened, so what was done in it stays.
  defp switch_appearance(state, entry, shown, %{"mode" => mode} = action, picture) do
    with {{:ok, result}, state} <- set_appearance_unseen(state, entry, action),
         {{:ok, opened}, state} <- in_catalog_entry_appearance(state, entry, shown, mode) do
      answer = {{:ok, Map.merge(%{result | "was" => shown.appearance || result["was"]}, opened)}, state}
      if picture, do: with_view(answer, entry, picture), else: answer
    end
  end

  defp in_catalog_entry_appearance(state, _entry, %{appearance: mode}, mode), do: {{:ok, %{}}, state}

  defp in_catalog_entry_appearance(state, entry, %{params: %{"component" => component, "state" => entry_state} = params}, mode) do
    with {{:ok, _opened}, state} <- open_catalog_entry_at(state, entry, params, mode) do
      {{:ok, %{"opened_again" => "#{component}/#{entry_state}, whose address carries its appearance: what was done in it since it opened is gone"}}, state}
    end
  end

  # What the page shows after an entry that did not open is not known: the entry remembered, the one before
  # it when the catalog has none by that name, has no appearance then, so the next switch opens it again.
  defp open_catalog_entry_at(state, entry, params, mode) do
    asked = %{params: Map.take(params, ~w(component state)), appearance: mode}
    before = appearance_of(state, entry.product).catalog_entry
    {answer, state} = request(state, entry, "open", Map.put(params, "appearance", mode))

    shown =
      case answer do
        {:ok, _opened} -> asked
        {:error, "not_found", _detail} -> before && %{before | appearance: nil}
        _did_not_open -> %{asked | appearance: nil}
      end

    {answer, showing_catalog_entry(state, entry.product, shown)}
  end

  # The switch alone, for a view it does not draw again.
  defp set_appearance_unseen(state, entry, action) do
    with {{:ok, result}, _stored_before, state} <- switch_as_declared(state, entry, action),
         do: {{:ok, result}, now_in(state, entry.product, result["mode"])}
  end

  # The app's appearance switched the way its manifest says it takes it: what its page stores, else the
  # platform's own. With the answer, what the page stored before (nil for the platform's). Its `was`
  # is then the declared appearance that storage is, nil when it is neither: what the page showed before is
  # not known.
  defp switch_as_declared(state, %{product: product} = entry, %{"mode" => mode} = action) do
    storage = LaunchSettings.get_appearance_storage(product, mode)

    case act(state, entry, "appearance", put_present(action, "local_storage", storage), nil) do
      {{:ok, %{"stored_before" => stored_before} = result}, state} ->
        was = LaunchSettings.find_stored_appearance(product, stored_before)
        result = result |> Map.delete("stored_before") |> Map.put("was", was)
        {{:ok, if(was == mode, do: result, else: Map.put(result, "reloaded", @reloaded_for_appearance))}, stored_before, state}

      {{:ok, result}, state} ->
        {{:ok, result}, nil, state}

      failed ->
        failed
    end
  end

  # With no `mode` it is refused as the protocol refuses it.
  defp switch_as_declared(state, entry, action), do: act(state, entry, "appearance", action, nil)

  defp redrawn(state, _entry, _before, %{"mode" => mode, "was" => mode}), do: {:ok, state}

  defp redrawn(state, entry, before, result) do
    with {{:ok, before}, state} <- compared(state, entry, before, []),
         deadline = System.monotonic_time(:millisecond) + state.waits.redraw_ms,
         {:ok, state} <- await_redraw(state, entry, {before, before, result}, deadline) do
      {:ok, state}
    else
      {failed, state} -> put_appearance_back(state, entry, {result["was"], %{"mode" => result["was"]}}, failed)
    end
  end

  defp put_appearance_back(state, entry, {was, switch_back}, failed) do
    case {failed, request(state, entry, "appearance", switch_back)} do
      {{:error, code, detail}, {{:ok, _put_back}, state}} -> {{:error, code, "#{detail} It was put back to #{was}."}, state}
      {{:error, code, detail}, {{:error, _code, why}, state}} -> {{:error, code, "#{detail} It could not be put back to #{was}: #{why}"}, state}
      {{:error, _code, _detail}, {fault_or_gap, state}} -> {fault_or_gap, state}
      {fault_or_gap, {_put_back, state}} -> {fault_or_gap, state}
    end
  end

  defp await_redraw_after_wait(state, entry, pictures, deadline) do
    Process.sleep(state.waits.poll_ms)
    await_redraw(state, entry, pictures, deadline)
  end

  defp await_redraw(state, entry, {before, last, result}, deadline) do
    late? = System.monotonic_time(:millisecond) >= deadline

    with {{:ok, bytes}, state} <- window_picture(state, entry),
         {{:ok, now}, state} <- compared(state, entry, bytes, [last, before]) do
      redrawn? = UiRedraw.differ?(before, now)

      cond do
        redrawn? and not UiRedraw.differ?(last, now) -> {:ok, state}
        late? -> {{:error, "app_not_redrawn", not_redrawn(state, entry, result, redrawn?)}, state}
        true -> await_redraw_after_wait(state, entry, {before, now, result}, deadline)
      end
    end
  end

  defp not_redrawn(state, %{product: product}, %{"mode" => mode, "was" => was}, redrawn?) do
    storage = LaunchSettings.get_appearance_storage(product, mode)

    what =
      cond do
        redrawn? -> "its window was still changing"
        storage -> "its page looks as it does loaded in #{was || "what it stored before"}, with what its manifest declares for #{mode}: #{describe_storage(storage)}"
        true -> "its window looks as it did in #{was}: #{not_followed(product)}"
      end

    "#{product.name} was switched to #{mode}, and #{state.waits.redraw_ms} ms later #{what}."
  end

  defp describe_storage(storage) do
    Enum.map_join(Enum.sort(storage), ", ", fn
      {key, nil} -> "no `#{key}` in its local storage"
      {key, value} -> "`#{key}` = `#{value}` in its local storage"
    end)
  end

  defp not_followed(product) do
    undeclared = if LaunchSettings.appearance?(product), do: "", else: ". Its manifest declares no `appearance` launch setting, so nothing says it has a light and a dark"

    "it does not follow the system's appearance while it runs, or something in it (a setting it stored, its launch) keeps another#{undeclared}#{stored_theme_way_out(product)}"
  end

  # A page may keep the theme its own switch stored. Only a relaunch, in a new browser context, has nothing stored.
  defp stored_theme_way_out(%{platform: :web}),
    do: ". If its own theme switch was used, {{tool:ui_relaunch}} opens the app with nothing stored (signed out too), and it can be switched then"

  defp stored_theme_way_out(_product), do: ""

  # The route is the primary app's. Coming back to it from another product's catalog, which the same
  # platform may show in another appearance, it is brought forward and put in its own first. Failing
  # that, the other product stays the current one, so a later call tries again.
  # A route opens in the window and the appearance its call names, as a catalog entry does; one it does not
  # name stays as the app has it.
  defp open_route_as_asked(state, %{product: product} = entry, route, arguments) do
    window = if is_map_key(arguments, "window"), do: opening_window(product, arguments), else: {:ok, nil}
    appearance = if is_map_key(arguments, "appearance"), do: unnamed_appearance(arguments)

    case {window, appearance} do
      {{:ok, size}, nil} ->
        on_session(state, entry, "ui_open", [], &open_route(&2, &1, route, {size, arguments["appearance"]}))

      _refused ->
        problems = for({:error, problem} <- [window], do: problem) ++ List.wrap(appearance)
        sizes = if WindowSizes.window?(product), do: [WindowSizes.choices(product)], else: []
        {{:error, "invalid_params", Enum.join(problems ++ ["Nothing was opened."] ++ sizes, " ")}, state}
    end
  end

  defp open_route(state, entry, route, {size, appearance}) do
    with {{:ok, _forward}, state} <- brought_forward(state, entry),
         state = left_catalog_entry(state, entry.product),
         {{:ok, sized}, state} <- if(size, do: open_at(state, entry, %{}, size), else: {{:ok, %{}}, state}),
         {{:ok, _switched}, state} <- route_appearance(state, entry, appearance),
         {{:ok, opened}, state} <- request(state, entry, "open", %{"location" => route}) do
      {{:ok, Map.merge(opened, sized)}, state}
    end
  end

  # The route's page is drawn anew in the appearance its call names: the switch alone. The page
  # it leaves need not follow that switch (one whose address carries its appearance never does), so
  # nothing waits for it to draw again.
  defp route_appearance(state, _entry, nil), do: {{:ok, %{}}, state}

  defp route_appearance(state, entry, mode) do
    case Capabilities.status(entry.capabilities, "ui_appearance") do
      {:unsupported, _reason} -> {{:ok, %{}}, state}
      _switched -> set_appearance_unseen(state, entry, %{"mode" => mode})
    end
  end

  defp brought_forward(state, entry) do
    back? = state.current != state.primary
    forward = if back?, do: sized_again({{:ok, %{}}, state}, entry), else: {{:ok, %{}}, state}

    with {{:ok, _size}, state} <- forward,
         {{:ok, _switched}, state} <- in_appearance(state, entry, back? && appearance_of(state, entry.product).now) do
      {{:ok, %{}}, %{state | current: state.primary}}
    end
  end

  ## Places

  defp way_variants(%{open: %{"request" => _request}}), do: ["ui_open.request"]
  defp way_variants(_destination), do: []

  defp list_places(state, %{product: product} = entry) do
    with {{:ok, shown}, state} <- PlaceOpening.showing(place_session(state, entry), state),
         do: {{:ok, %{"product" => product.name, "places" => Places.list(product), "showing" => shown, "start" => start_choices(product)}}, state}
  end

  # Which places there are is the manifest's to say; which one shows, only the app's.
  defp places_before_start(state) do
    products = for product <- driven_products(state), do: %{"product" => product.name, "places" => Places.list(product), "start" => start_choices(product)}

    %{
      "products" => products,
      "app" => "not started",
      "next" => "{{tool:ui_start_app}} starts a product's app, with what its `start` says it takes; {{tool:ui_open}} then opens one of its places by name."
    }
  end

  # What `ui_start_app` takes for the product, told before the first start so that it is right.
  defp start_choices(product) do
    window = if WindowSizes.window?(product), do: %{"required" => true, "takes" => WindowSizes.choices(product)}
    put_present(%{"settings" => LaunchSettings.list(product), "example" => opening_example(product)}, "window", window)
  end

  # A find that names an element to search in and nothing to look for asks what that one holds.
  defp elements_inside(state, entry, handle) do
    with {{:ok, %{"tree" => tree, "picture" => picture}}, state} <- request(state, entry, "look", %{"target" => "window", "within" => handle}) do
      [_searched | inside] = NearestNames.every_element(tree)
      {elements, rest} = inside |> Enum.map(&Map.delete(&1, "children")) |> Enum.split(Protocol.find_limit())
      told = if rest == [], do: %{"elements" => elements}, else: %{"elements" => elements, "more" => true}
      told = if elements == [], do: Map.put(told, "none", "#{handle} holds no element."), else: told
      {{:ok, told}, discard_picture(state, picture)}
    end
  end

  # Which elements there are is what a find is asked, and that there are none is its answer: the same list
  # as when there are some, empty, with what was searched in words. Any other failure stays one.
  defp find_told(state, entry, locator) do
    by_role_alone? = not Enum.any?(~w(name test_id text), &is_map_key(locator, &1))
    answer = act(state, entry, "find", locator, nil)
    answer = if by_role_alone?, do: answer, else: found_by_part_of_name(answer, entry, locator)

    with {{:error, "not_found", detail}, state} <- answer,
         {{:ok, searched}, state} <- searched_element(state, entry, locator) do
      none = if by_role_alone?, do: none_of_role(locator, searched), else: capitalized(detail)
      {{:ok, %{"elements" => [], "none" => none}}, state}
    end
  end

  # The element a find was kept `within`, nil for the whole screen. A handle that names no element fails as
  # the adapter says it: nothing was searched.
  defp searched_element(state, entry, %{"within" => handle}) do
    with {{:ok, %{"element" => element}}, state} <- request(state, entry, "read", %{"handle" => handle}), do: {{:ok, element}, state}
  end

  defp searched_element(state, _entry, _locator), do: {{:ok, nil}, state}

  defp none_of_role(%{"role" => role}, nil), do: "No element of the role #{role} is on the screen."
  defp none_of_role(%{"role" => role, "within" => handle}, searched), do: "No element of the role #{role}. #{NearestNames.describe_searched(handle, searched)}"

  defp capitalized(<<first::utf8, rest::binary>>), do: String.upcase(<<first::utf8>>) <> rest

  # The app as it runs, in the place's launch settings, then the place: opened and proved by the code
  # every platform shares, over the adapter's own calls.
  defp open_place(state, entry, destination) do
    with {{:ok, _forward}, state} <- brought_forward(state, entry),
         {{:ok, restarted}, state} <- in_settings(state, entry, destination.place.launch_settings),
         entry = state.sessions[entry.product.name],
         # From here a failure is the app's on its way to the place, no longer of making it ready.
         state = put_in(state.places.opening, true) |> left_catalog_entry(entry.product),
         {{:ok, opened}, state} <- PlaceOpening.open(destination, place_session(state, entry), state) do
      {{:ok, Map.merge(opened, restarted)}, put_in(state.places.opened[entry.product.name], destination)}
    end
  end

  defp place_session(state, entry) do
    %{
      places: Places.declared(entry.product),
      request: fn method, params, state -> request(state, entry, method, params) end,
      known: state.places.opened[entry.product.name],
      shown_within_ms: state.waits.place_ms,
      poll_ms: state.waits.poll_ms
    }
  end

  # The app is started again only when it runs without a setting the place cannot open without, at the
  # window's size and in the appearance it has; it keeps every other setting it was started in.
  defp in_settings(state, %{product: product} = entry, needed) do
    {picks, _tree} = Map.get(state.launched, product.name, {%{}, nil})

    case for {name, value} <- Enum.sort(needed), picks[name] != value, do: "#{name} #{value}" do
      [] -> {{:ok, %{}}, state}
      lacking -> restart_in(state, entry, Map.merge(picks, needed), "it ran without #{Enum.join(lacking, ", ")}, which the place needs")
    end
  end

  defp restart_in(state, %{product: product} = entry, picks, why) do
    picks = put_present(picks, "appearance", if(LaunchSettings.appearance?(product), do: appearance_of(state, product).now))
    window = state.windows[product.name]

    with :ok <-
           if(product.name in state.installed,
             do: {:error, "app_running", "#{product.name} runs a build installed over the one it starts from, and #{why}: stop it with {{tool:ui_stop_app}}, then start it"},
             else: :ok
           ),
         {:ok, launch} <- LaunchSettings.resolve(product, picks, state.workspace),
         {{:ok, _stopped}, state} <- request(state, entry, "stop", %{}),
         {:ok, entry, app_path, state} <- open_on_build(state, product),
         opening = {picks, launch, window},
         {:ok, entry, result, state} <- start_app(state, entry, catalog_in(state, product), app_path, opening),
         {{:ok, _opened}, state} <- open_at(state, entry, result, window) do
      {{:ok, %{"restarted" => why}}, %{state | places: Map.update!(state.places, :opened, &Map.delete(&1, product.name))}}
    else
      {:error, code, detail} -> {{:error, code, detail}, state}
      {:error, detail} -> {{:error, "invalid_params", detail}, state}
      {:halt, body, state} -> {body, state}
      failed -> failed
    end
  end

  # The places checked together run in one start of the app: those that name the same settings and
  # data, each place with none of its own beside the first of them.
  defp check_groups(state, product, names, arguments) do
    places = Places.declared(product)

    {checked, state} =
      names
      |> Enum.group_by(&Places.settings(places[&1]))
      |> joined_by_the_first()
      |> Enum.flat_map_reduce(state, &check_group(&2, product, &1, arguments))

    outcomes = Map.new(checked, &{&1.place, &1})

    answers =
      for name <- names do
        %{problem: problem, opened_ms: opened_ms} = outcomes[name]
        %{"place" => name} |> put_present("problem", problem) |> put_present("opened_ms", opened_ms)
      end

    {{:ok, %{"checked" => answers}}, state}
  end

  defp joined_by_the_first(groups) do
    case {Map.pop(groups, %{}), groups |> Map.delete(%{}) |> Enum.sort()} do
      {{nil, _groups}, groups} -> groups
      {{names, _groups}, []} -> [{%{}, names}]
      {{names, _groups}, [{settings, first} | others]} -> [{settings, names ++ first} | others]
    end
  end

  defp check_group(state, product, {settings, names}, arguments) do
    start = %{"product" => product.name, "settings" => Map.merge(Map.get(arguments, "settings", %{}), settings)} |> put_present("window", arguments["window"])
    # Another group's settings are another start, as another launch of a step's is.
    {_stopped, state} = run("ui_stop_app", %{}, state)

    case run("ui_start_app", start, state) do
      {{:ok, _started}, state} ->
        app = %{
          open: fn destination, state -> open_place(state, state.sessions[product.name], destination) end,
          holding: fn destination, state -> PlaceOpening.holding(%{place_session(state, state.sessions[product.name]) | known: destination}, state) end
        }

        PlaceCheck.run(names, Places.declared(product), app, state)

      {failed, state} ->
        why = failed |> tool_result() |> Map.fetch!("output")
        {for(name <- names, do: %{place: name, problem: "the app did not start in #{Jason.encode!(settings)}: #{why}", opened_ms: nil}), state}
    end
  end

  defp product_name(arguments), do: arguments["product"]

  defp failure_of({:error, code, detail}), do: {code, detail}
  defp failure_of({:fault, fault}), do: {"environment_fault", to_string(fault["detail"])}
  defp failure_of({:gap, gap}), do: {"gap", "#{gap["gap"]}: #{gap["reason"]}"}

  defp picture_of_what_shows(state) do
    window = look_params(%{"target" => "window"})

    case on_current(state, "ui_look", Protocol.asked_variants("look", window), &take_look(&2, &1, window)) do
      {{:ok, %{"picture" => picture}}, state} -> {picture, state}
      {_not_taken, state} -> {nil, state}
    end
  end

  # A name nothing matches, told with the names most like it where it was searched: on the screen, or in
  # the element it was asked `within`. That is read again for it, and the answer stays as it was when
  # that fails.
  defp with_nearest_names({{:error, "not_found", _detail}, state} = not_found, entry, locator) do
    locator = locator |> Map.take(@locator_fields) |> Protocol.with_listed_roles()
    {tree, state} = searched_tree(state, entry, locator)
    told_with_nearest(put_elem(not_found, 1, state), entry, locator, tree)
  end

  # A name no element has whole, and one element's name holds or writes in another case, is that element's:
  # it is found by its whole name, which `matched_names` then says. Several such names are told at once, for
  # the caller to choose from.
  defp found_by_part_of_name({{:error, "not_found", _detail}, state} = not_found, entry, locator) do
    locator = locator |> Map.take(@locator_fields) |> Protocol.with_listed_roles()
    {tree, state} = searched_tree(state, entry, locator)
    not_found = put_elem(not_found, 1, state)

    case tree && NearestNames.names_with(locator, tree) do
      [name] ->
        case request(state, entry, "find", %{locator | "name" => name}) do
          {{:ok, found}, state} -> {{:ok, Map.put(found, "matched_names", %{locator["name"] => name})}, state}
          {{:error, "not_found", _detail}, state} -> told_with_nearest(put_elem(not_found, 1, state), entry, locator, tree)
          failed -> failed
        end

      [_one, _other | _more] = names ->
        {{:error, "not_found", NearestNames.describe_several(locator["name"], names)}, state}

      _none_or_not_read ->
        told_with_nearest(not_found, entry, locator, tree)
    end
  end

  defp found_by_part_of_name(answer, _entry, _locator), do: answer

  defp told_with_nearest({{:error, "not_found", detail}, state}, entry, locator, tree) do
    said = NearestNames.describe(locator, tree, Places.declared(entry.product))
    {{:error, "not_found", String.trim("#{String.trim_trailing(detail, ".")}. #{said}")}, state}
  end

  # The elements a find of `locator` searched, as a look has them; nil when they can't be read.
  defp searched_tree(state, entry, locator) do
    case Session.call(entry.session, "look", locator |> Map.take(["within"]) |> Map.put("target", "window"), @nearest_names_ms) do
      {:ok, %{"tree" => tree, "picture" => picture}} -> {tree, discard_picture(state, picture)}
      _not_read -> {nil, state}
    end
  end

  # A look taken only for its tree, or to compare the window, is no evidence.
  defp discard_picture(state, picture) do
    _removed = File.rm(Path.join(state.evidence_directory, picture))
    state
  end

  # Each product's appearance: the one it was launched in and the one it is in now, nil when neither
  # whoever opened it nor its platform said. `catalog_entry` is the entry it shows when the entry's address
  # carries its appearance: its `params` (component, state) and the `appearance` it was opened in. It is the
  # current `tab`'s; `tab_entries` holds what each other tab of a browser showed when it was left.
  defp appearance_of(state, product), do: Map.get(state.appearances, product.name, Map.merge(%{at_launch: nil, now: nil}, one_tab()))

  defp launched_in(state, product, mode), do: with_appearance(state, product, Map.merge(%{at_launch: mode, now: mode}, one_tab()))

  # A browser as it starts: one tab, with no catalog entry.
  defp one_tab, do: %{catalog_entry: nil, tab: 0, tab_entries: [nil]}
  defp now_in(state, product, mode), do: with_appearance(state, product, %{now: mode})
  defp showing_catalog_entry(state, product, shown), do: with_appearance(state, product, %{catalog_entry: shown})
  defp left_catalog_entry(state, product), do: showing_catalog_entry(state, product, nil)

  defp with_appearance(state, product, known),
    do: %{state | appearances: Map.put(state.appearances, product.name, Map.merge(appearance_of(state, product), known))}

  # The app's window now, as its picture's bytes, for a comparison: never kept as evidence.
  defp window_picture(state, entry) do
    with {{:ok, %{"picture" => picture}}, state} <- request(state, entry, "look", %{"target" => "window", "depth" => 1}) do
      path = Path.join(state.evidence_directory, picture)
      bring_back(entry, path, picture)

      picture_read = File.read(path)
      state = discard_picture(state, picture)

      case picture_read do
        {:ok, bytes} -> {{:ok, bytes}, state}
        {:error, reason} -> unreadable_picture(state, entry, reason)
      end
    end
  end

  defp compared(state, entry, bytes, known) do
    case UiRedraw.read(bytes, known) do
      {:ok, picture} -> {{:ok, picture}, state}
      {:error, reason} -> unreadable_picture(state, entry, reason)
    end
  end

  defp unreadable_picture(state, entry, reason),
    do: {{:error, "adapter_fault", "the picture of #{entry.product.name}'s window could not be read: #{FailureCause.describe(reason)}"}, state}

  defp locator_usage(tool) do
    "#{ToolNames.marker_or_given(tool)} takes at least one of `role`, `name`, `test_id` and `text` (an element matches all of those given)" <>
      ", and `within`, a handle, to search inside one element" <> usage_of(tool)
  end

  defp usage_of("ui_find"), do: ~s|. For example {{tool:ui_find}} {"test_id":"save"}, or {{tool:ui_find}} {"role":"button","name":"Save"}.|

  defp usage_of("ui_wait_for") do
    "; with it, `state` (#{Enum.join(@element_states, ", ")}; visible by default) or `absent`: true for an element to be gone, and `timeout_ms`, at most #{@wait_max_ms}. " <>
      "It waits for an element, never for a time to pass. " <>
      ~s|For example {{tool:ui_wait_for}} {"test_id":"save","state":"enabled"}, or {{tool:ui_wait_for}} {"text":"Loading","absent":true,"timeout_ms":20000}.|
  end

  defp wait_for_element(arguments, state) do
    timeout_ms = arguments |> Map.get("timeout_ms", @wait_default_ms) |> bounded_wait()
    absent = arguments["absent"] == true
    locator = Map.take(arguments, @locator_fields)
    # Gone is gone under any role, when the one asked says no kind.
    locator = if absent, do: unkinded(locator) || locator, else: locator
    condition = %{locator: locator, state: arguments["state"] || "visible", absent: absent, timeout_ms: timeout_ms, left: []}

    on_current(state, "ui_wait_for", [], fn entry, state ->
      answer = wait_for(state, entry, condition, System.monotonic_time(:millisecond) + timeout_ms)
      with_page_waited_on(answer, entry)
    end)
  end

  # A wait in vain says the page it waited on, where the app has pages (a browser's tab): one still loading,
  # or that failed to load, is why its element never came.
  defp with_page_waited_on({{:error, "timeout", detail}, state}, entry) do
    case request(state, entry, "status", %{}) do
      {{:ok, %{"page" => page}}, state} -> {{:error, "timeout", detail <> failed_page(page), %{"page" => page}}, state}
      {_no_page, _state} -> {{:error, "timeout", detail}, state}
    end
  end

  defp with_page_waited_on(answer, _entry), do: answer

  defp failed_page(%{"error" => error, "url" => url}), do: ". The tab is on a page that failed to load: #{url}, #{error}"
  defp failed_page(_page), do: ""

  defp act(state, entry, method, arguments, picture) do
    with {:ok, params, matched, state} <- located_targets(state, entry, arguments),
         state = altered_by(state, entry, method, arguments),
         acted = state |> request(entry, method, sent_params(method, params)) |> keep_report(entry),
         {{:ok, result}, state} <- after_action(acted, entry, method, arguments) do
      result = if matched == %{}, do: result, else: Map.put(result, "matched_names", matched)
      if picture, do: with_view({{:ok, result}, state}, entry, picture), else: {{:ok, result}, state}
    else
      {:answer, body, state} -> {body, state}
      failed -> failed
    end
  end

  # The element of a scroll that names no more is the one to bring into view.
  defp sent_params("scroll", %{"target" => %{"handle" => handle}} = params) when map_size(params) == 1, do: %{"reveal" => handle}
  defp sent_params(_method, params), do: params

  # A resize's answer is the size the window has from then on.
  defp after_action({{:ok, size} = answer, state}, entry, "resize", _arguments), do: {answer, sized(state, entry, size)}
  defp after_action(answer, %{product: product}, "tabs", arguments), do: on_current_tab(answer, product, Map.get(arguments, "action", "list"), arguments["index"])
  defp after_action(answer, _entry, _method, _arguments), do: answer

  # Each tab shows a page of its own, so the catalog entry in force is the current tab's: the one it showed
  # when it was left, none in a new tab. The tabs are in the order they opened, so those past the ones the
  # pass knows are the page's own, which show none it knows. When the page closed some, or shows another
  # than the pass left it on, which one is which is not known, and only what a list finds still shown is kept.
  defp on_current_tab({{:ok, %{"tabs" => tabs}} = answer, state}, product, action, index) do
    known = appearance_of(state, product)
    current = Enum.find_index(tabs, & &1["current"])
    entries = known.tab_entries |> List.replace_at(known.tab, known.catalog_entry) |> entries_after(action, index || known.tab)
    entries = if length(entries) > length(tabs) or (action == "list" and current != known.tab), do: [], else: entries
    entries = entries ++ List.duplicate(nil, length(tabs) - length(entries))
    shown = if action == "list" and current == known.tab, do: known.catalog_entry, else: current && Enum.at(entries, current)
    {answer, with_appearance(state, product, %{catalog_entry: shown, tab: current || 0, tab_entries: entries})}
  end

  # What the tabs are after a change that failed is not known.
  defp on_current_tab(answer, _product, "list", _index), do: answer
  defp on_current_tab({failed, state}, product, _action, _index), do: {failed, with_appearance(state, product, %{catalog_entry: nil, tab: 0, tab_entries: []})}

  defp entries_after(entries, "new", _index), do: entries ++ [nil]
  defp entries_after(entries, "close", index), do: List.delete_at(entries, index)
  defp entries_after(entries, _list_or_select, _index), do: entries

  # A target given as a locator (find's fields: role, name, test_id, text, within) is the element
  # it finds: the one match, else the one visible match. More is ambiguous and answers
  # invalid_params with how many matched; none answers find's not_found. With them, the whole names of
  # those named by a part (`found_by_part_of_name/3`) or by a part of their text (`found_by_text/3`).
  defp located_targets(state, entry, arguments) do
    Enum.reduce_while(@target_params, {:ok, arguments, %{}, state}, &locate_param(&1, &2, entry))
  end

  defp locate_param(param, {:ok, params, matched, state}, entry) do
    with %{} = target when not is_map_key(target, "handle") and not is_map_key(target, "point") <- params[param],
         {:ok, handle, named, state} <- located_target(state, entry, target |> Map.take(@locator_fields) |> plain_text_by_text()) do
      {:cont, {:ok, Map.put(params, param, %{"handle" => handle}), Map.merge(matched, named), state}}
    else
      {:answer, _body, _state} = answered -> {:halt, answered}
      _handle_or_point -> {:cont, {:ok, params, matched, state}}
    end
  end

  defp located_target(state, entry, locator) do
    case state |> found_by_text(entry, locator) |> found_by_part_of_name(entry, locator) do
      {{:ok, %{"elements" => elements} = found}, state} ->
        with {:ok, handle, state} <- the_one(elements, found["more"] == true, locator, state),
             do: {:ok, handle, matched_names(found, handle), state}

      {failed, state} ->
        {:answer, failed, state}
    end
  end

  # The element whose whole text is the one asked for is the target, whatever others contain it. When none is, the one
  # whose text, else whose name, contains it is, and `matched_names` then says its text.
  defp found_by_text(state, entry, %{"text" => text} = locator) do
    with {{:error, "not_found", _detail}, state} <- request(state, entry, "find", Map.put(locator, "whole_text_only", true)),
         {{:ok, found}, state} <- request(state, entry, "find", locator),
         do: {{:ok, Map.put(found, :part_of_text, text)}, state}
  end

  defp found_by_text(state, entry, locator), do: request(state, entry, "find", locator)

  defp matched_names(%{"elements" => elements, part_of_text: text}, handle),
    do: %{text => elements |> Enum.find(&(&1["handle"] == handle)) |> NearestNames.text_told(text)}

  defp matched_names(found, _handle), do: Map.get(found, "matched_names", %{})

  defp the_one([element], false, _locator, state), do: {:ok, element["handle"], state}

  defp the_one(elements, more?, locator, state) do
    case Enum.filter(elements, &("visible" in Map.get(&1, "states", []))) do
      [element] when not more? ->
        {:ok, element["handle"], state}

      visible ->
        matched = if more?, do: "More than #{length(elements)}", else: "#{length(elements)}"
        detail = "#{matched} elements match #{Jason.encode!(locator)}: narrow the locator or use a handle. #{several_said(visible ++ (elements -- visible), more?, locator)}"
        {:answer, {:error, "invalid_params", detail}, state}
    end
  end

  # The elements a locator found, the visible ones first, each with what tells it apart and its handle, so that the
  # next call names the one meant.
  defp several_said(elements, more?, locator) do
    told = elements |> Enum.take(@most_matches_said) |> Enum.map_join(", ", &"#{NearestNames.describe_element(&1, locator)} (handle #{&1["handle"]})")
    if more? or length(elements) > @most_matches_said, do: "The visible ones first: #{told} and others", else: "The visible ones first: #{told}"
  end

  # An action's answer with the view it left: a look at what `picture` names, as ui_look takes it,
  # kept as evidence; a look that fails is said, the action's answer kept.
  defp pictured({{:ok, _opened}, state} = opened, %{} = picture), do: with_view(opened, state.sessions[state.current], picture)
  defp pictured(answer, _picture), do: answer

  defp with_view({{:ok, result}, state}, entry, picture) do
    case take_look(state, entry, shown_look_params(picture)) do
      {{:ok, look}, state} -> {{:ok, Map.put(result, "view", look)}, state}
      {failed, state} -> {{:ok, Map.put(result, "view", failed |> tool_result() |> Map.fetch!("output") |> Jason.decode!())}, state}
    end
  end

  ## Sessions

  defp on_current(state, tool, variants, action) do
    case state.sessions[state.current] do
      nil -> no_session(state)
      entry -> on_session(state, entry, tool, variants, action)
    end
  end

  defp no_session(state), do: {{:error, "no_session", "No app is started in this pass: call {{tool:ui_start_app}} first."}, state}

  # A product with a fault answers it; a declared gap is answered without calling the adapter.
  defp on_session(state, entry, tool, variants, action) do
    cond do
      fault = answered_fault(state, entry.product.name) -> {{:fault, fault}, state}
      gap = declared_gap(entry, [tool | variants]) -> add_gap(state, gap)
      true -> action.(entry, state)
    end
  end

  defp declared_gap(entry, tools) do
    Enum.find_value(tools, fn tool ->
      case Capabilities.status(entry.capabilities, tool) do
        {:unsupported, reason} -> %{"gap" => tool, "adapter" => entry.adapter, "reason" => reason}
        _supported_or_limited -> nil
      end
    end)
  end

  defp request(state, entry, method, params, timeout_ms \\ nil) do
    case Session.call(entry.session, method, params, timeout_ms || call_timeout_ms(state, entry, method)) do
      {:ok, result} -> {{:ok, result}, state}
      {:error, %{code: :environment_fault} = error} -> add_fault(state, entry.product.name, adapter_fault_kind(error), error)
      {:error, %{code: :gap, detail: reason}} -> add_gap(state, adapter_gap(entry, method, params, reason))
      {:error, %{code: code, detail: detail}} -> {{:error, Atom.to_string(code), detail}, state}
    end
  end

  # The tool a gap the adapter answers is of: the first variant the request asks for that the adapter
  # does not declare supported, else the method's own tool.
  defp adapter_gap(entry, method, params, reason) do
    tool = Enum.find(Protocol.asked_variants(method, params), Protocol.tool(method), &(Capabilities.status(entry.capabilities, &1) != :supported))
    %{"gap" => tool, "adapter" => entry.adapter, "reason" => reason}
  end

  # A call's bound: the pass's, or the longest one call takes when the adapter declares the tool
  # slower than that (its max_ms), so the runner waits as long as conformance holds it to.
  defp call_timeout_ms(state, entry, method), do: max(state.timeouts.call_ms, Capabilities.max_ms(entry.capabilities, Protocol.tool(method)) || 0)

  defp add_gap(state, gap) do
    if gap in state.gaps do
      {{:gap, gap}, state}
    else
      state = %{state | gaps: [gap | state.gaps]}
      {{:gap, gap}, keep(state, %{kind: :gaps, label: "gaps.json", bytes: Jason.encode!(gaps(state))})}
    end
  end

  # The fault the adapter answers to the agent; the pass keeps it with its kind, beside the
  # product's faults of other kinds.
  defp add_fault(state, product, kind, error) do
    fault = error |> Map.take([:detail, :grant]) |> Map.new(fn {key, value} -> {Atom.to_string(key), value} end)
    label = "#{product}: #{fault["detail"]}" <> if(fault["grant"], do: " (missing #{fault["grant"]})", else: "")
    kept = state.faults |> Map.get(product, []) |> Enum.reject(&(&1["kind"] == kind))
    state = %{state | faults: Map.put(state.faults, product, kept ++ [Map.put(fault, "kind", kind)])}
    {{:fault, fault}, keep(state, %{kind: :fault, label: label})}
  end

  # The fault a product's tools answer from then on: the first the pass met.
  defp answered_fault(state, product) do
    case state.faults[product] do
      [fault | _later] -> Map.delete(fault, "kind")
      _none -> nil
    end
  end

  defp adapter_fault_kind(%{grant: grant}) when is_binary(grant) and grant != "", do: "grant"
  defp adapter_fault_kind(_error), do: "adapter"

  defp primary_product(arguments, state) do
    named = arguments["product"]

    cond do
      named && state.primary && named != state.primary ->
        with :ok <- in_place_of_primary(state, named), do: find_product(state, named)

      not_a_subject?(named, state) ->
        {:error, "invalid_params", "This pass drives what the change reaches: #{Enum.join(state.subjects, ", ")}; #{named} is not one of them."}

      named ->
        with {:ok, product} <- find_product(state, named), do: subject(state, product)

      state.primary ->
        find_product(state, state.primary)

      true ->
        unnamed_product(state)
    end
  end

  # A product and the catalogs served beside it take each other's place as the primary, one at a time.
  defp in_place_of_primary(%{primary: primary} = state, named) do
    cond do
      not Enum.any?(subjects_with_catalogs(state), &(primary in &1 and named in &1)) ->
        {:error, "primary_target_set", "This pass drives #{primary}: one primary target per pass."}

      is_map_key(state.sessions, primary) ->
        {:error, "app_running", "#{primary} is running: stop it with {{tool:ui_stop_app}}, then start #{named}"}

      true ->
        :ok
    end
  end

  # Each product the pass may drive, by name, with the catalogs an `app` of their own serves for it.
  defp subjects_with_catalogs(%{manifest: manifest, subjects: subjects}) do
    for %{name: name} <- manifest.products, subjects == [] or name in subjects, do: [name | manifest |> served_catalogs(name) |> Enum.map(& &1.name)]
  end

  defp served_catalog?(state, name), do: Enum.any?(subjects_with_catalogs(state), fn [_subject | catalogs] -> name in catalogs end)

  defp not_a_subject?(named, %{subjects: subjects} = state), do: is_binary(named) and subjects != [] and named not in subjects and not served_catalog?(state, named)

  # With no product named, the one app with a UI that is no catalog (among the pass's subjects, when
  # it has some); with several, the agent names one.
  defp unnamed_product(state) do
    case driven_products(state) do
      [product] -> {:ok, product}
      products -> {:error, "invalid_params", "Name the product to start: one of #{Enum.map_join(products, ", ", & &1.name)}."}
    end
  end

  defp driven_products(state), do: Enum.filter(state.manifest.products, &(&1.ui != nil and &1.kind != :catalog and (state.subjects == [] or &1.name in state.subjects)))

  # A catalog no `app` of its own serves has nothing to start: its components open through the app that shows them.
  defp subject(state, %{kind: :catalog, name: name} = product) do
    if served_catalog?(state, name),
      do: {:ok, product},
      else: {:error, "invalid_params", "#{name} is a catalog, never a QA pass's subject: start the app, then open its components with {{tool:ui_open}} {component, state}."}
  end

  defp subject(_state, product), do: {:ok, product}

  defp find_product(state, name) do
    case Enum.find(state.manifest.products, &(&1.name == name)) do
      nil -> {:error, "not_found", "#{name} is not a product of the manifest"}
      product -> {:ok, product}
    end
  end

  # The launch settings `ui_start_app` picks (`settings`), read against the product's allow-list
  # (`ui.launch_settings`) into what they set at launch.
  defp launch_settings(state, product, arguments) do
    case Map.get(arguments, "settings", %{}) do
      %{} = picks ->
        picks = LaunchSettings.with_folder_names(product, picks)

        case LaunchSettings.resolve(product, picks, state.workspace) do
          {:ok, launch} -> {:ok, picks, launch}
          {:error, reason} -> {:error, "invalid_params", reason}
        end

      _other ->
        {:error, "invalid_params", "settings is an object of launch settings by name"}
    end
  end

  # A live session is asked its status, when its app is the one asked for: started in these settings,
  # from this build. Its window and its appearance are not part of that: they change as it runs.
  # Otherwise the app environment starts, a session opens and the adapter starts the app from the product's
  # target, in those settings. A session that ended (its adapter gone) is closed and replaced.
  defp start_session(state, product, catalog, {picks, _launch, _window} = opening \\ {%{}, nil, nil}) do
    state = drop_ended_session(state, product)
    entry = state.sessions[product.name]
    launched? = is_map_key(state.launched, product.name)

    cond do
      entry && product.name in state.installed ->
        {:halt, {:error, "app_running", "#{product.name} is running a build installed over the one it starts from: stop it with {{tool:ui_stop_app}}, then start it"}, state}

      entry && launched? && state.launched[product.name] != launched_as(state, product, picks) ->
        {:halt, {:error, "app_running", "#{product.name} is running in other launch settings, or from another build: stop it with {{tool:ui_stop_app}}, then start it in these"}, state}

      entry && launched? ->
        state |> request(entry, "status", %{}) |> reused() |> continue_with(entry)

      true ->
        with {:ok, entry, app_path, state} <- open_on_build(state, product) do
          start_app(state, entry, catalog, app_path, opening)
        end
    end
  end

  # The product's session, opened if it has none, on its environment and its build, with no app started.
  defp open_on_build(state, product) do
    fresh? = state.environments[product.name] == nil

    with {:ok, state} <- start_environment(state, product),
         {:ok, app_path, state} <- dropping_environment(target_build(state, product), product, fresh?),
         {:ok, entry, state} <- dropping_environment(open_entry(state, product), product, fresh?) do
      {:ok, entry, app_path, state}
    end
  end

  defp reused({{:ok, %{"state" => "running"} = status}, state}), do: {{:ok, Map.put(status, "reused", true)}, state}
  defp reused(answer), do: answer

  # What an app was launched as, told from what another start asks for: its settings, and the tree
  # its build was made from when it starts from one.
  defp launched_as(state, product, picks) do
    tree = if product.ui && product.ui.target[:build], do: state.head_tree.(state.workspace)
    {Map.delete(picks, "appearance"), tree}
  end

  # A reused app was opened at its window's size first, which brings it to the front: then it is in the
  # appearance asked for, else the one it was launched in, and what it asked its server for before
  # this start is left behind, so `ui_requests` answers this start's alone, as `ui_logs` does. A catalog
  # entry left open whose address carries its appearance keeps it, and holds nothing back: the system is in
  # the one asked for, for what opens next, and an entry always opens in the one its call names.
  defp made_ready({{:ok, %{"reused" => true} = result}, state}, entry, picks) do
    appearance = picks["appearance"] || appearance_of(state, entry.product).at_launch

    with {{:ok, _switched}, state} <- in_appearance(state, entry, appearance),
         {{:ok, _earlier}, state} <- take_requests(state, entry),
         {{:ok, _left}, state} <- leave_earlier_logs(state, entry) do
      {{:ok, result}, state}
    end
  end

  defp made_ready(answer, _entry, _picks), do: answer

  defp in_appearance(state, _entry, none) when none in [nil, false], do: {{:ok, %{}}, state}

  defp in_appearance(state, entry, mode) do
    case {Capabilities.status(entry.capabilities, "ui_appearance"), appearance_of(state, entry.product).catalog_entry} do
      # No one switched it, so it is in the one it was launched in.
      {{:unsupported, _reason}, _shown} -> {{:ok, %{}}, state}
      {_switched, nil} -> set_appearance(state, entry, %{"mode" => mode}, nil)
      {_switched, _shown} -> set_appearance_unseen(state, entry, %{"mode" => mode})
    end
  end

  defp take_requests(state, %{product: product} = entry) do
    kept? = product.platform == :web or match?(%{"request_logs" => [_log | _logs]}, product.ui && product.ui.target[:qa_root])
    if kept?, do: request(state, entry, "requests", %{}), else: {{:ok, %{}}, state}
  end

  defp start_app(state, %{product: product} = entry, catalog, app_path, {picks, launch, window}) do
    target = state |> target(product, catalog) |> put_present("app_path", app_path) |> with_launch(state, launch)

    state = %{
      state
      | launched: Map.put(state.launched, product.name, launched_as(state, product, picks)),
        altered: Map.delete(state.altered, product.name),
        earlier_logs: Map.delete(state.earlier_logs, product.name)
    }

    stored? = LaunchSettings.stores_appearance?(product)
    platform_appearance = if stored?, do: nil, else: picks["appearance"]

    params =
      %{"target" => target}
      |> put_present("window", window_params(window))
      |> put_present("appearance", platform_appearance)

    with {:ok, entry, result, state} <- state |> request(entry, "start", params) |> continue_with(entry) do
      result = if stored?, do: with_stored_appearance(result, product, launch), else: result
      {:ok, entry, result, launched_in(state, product, picks["appearance"] || result["appearance"])}
    end
  end

  # The adapter says the platform's appearance, which is not the one of an app that keeps its own.
  defp with_stored_appearance(result, product, launch) do
    stored = if launch, do: launch.local_storage, else: %{}
    appearance = LaunchSettings.find_stored_appearance(product, stored)
    result |> Map.delete("appearance") |> put_present("appearance", appearance)
  end

  defp window_params(nil), do: nil
  defp window_params({width, height}), do: %{"width" => width, "height" => height}

  defp drop_ended_session(state, product) do
    case state.sessions[product.name] do
      %{session: session} = entry ->
        if Session.ended?(session) do
          unstopped = unstopped(entry, "its adapter ended before it stopped the app", :adapter_gone)
          Session.close(session)
          %{state | sessions: Map.delete(state.sessions, product.name), launched: Map.delete(state.launched, product.name), unstopped: Map.put(state.unstopped, product.name, unstopped)}
        else
          state
        end

      nil ->
        state
    end
  end

  # An app environment this start began goes when the start cannot go on (its build or its session
  # failed): nothing it started outlives the failure, and a later start begins afresh.
  defp dropping_environment({:halt, body, state}, product, true) do
    {environment, environments} = Map.pop(state.environments, product.name)
    if environment, do: AppEnvironment.stop(environment)
    {:halt, body, %{state | environments: environments}}
  end

  defp dropping_environment(answer, _product, _fresh?), do: answer

  # What the launch settings set rides on the target as the adapter takes it: variables in
  # `environment` (a workspace path made absolute, as app.env's), arguments after the target's
  # `launch_arguments`, the route in `start_route` and what the page stores in `local_storage`.
  defp with_launch(target, _state, nil), do: target

  defp with_launch(target, state, launch) do
    environment = Map.merge(Map.get(target, "environment") || %{}, Map.new(launch.env, fn {name, value} -> {name, workspace_value(state, value)} end))
    arguments = Map.get(target, "launch_arguments", []) ++ launch.arguments

    target
    |> put_present("environment", if(environment != %{}, do: environment))
    |> put_present("launch_arguments", if(arguments != [], do: arguments))
    |> put_present("start_route", launch.route)
    |> put_present("local_storage", if(launch.local_storage != %{}, do: launch.local_storage))
  end

  defp continue_with({{:ok, result}, state}, entry), do: {:ok, entry, result, state}
  defp continue_with({body, state}, _entry), do: {:halt, body, state}

  defp start_environment(state, product) do
    started = state.environments |> Map.values() |> Enum.flat_map(& &1.products)

    with {:environment, nil} <- {:environment, state.environments[product.name]},
         {:ok, products} <- RepoManifest.app_order(state.manifest, product.name),
         :ok <- refusal(product, products, state.services.faults),
         {:ok, state} <- with_services(state, product),
         {:ok, environment} <- AppEnvironment.start(Enum.reject(products, &(&1.name in started)), state.app_options) do
      app_failures = Map.delete(state.app_failures, product.name)
      faults = cleared_start_faults(state.faults, product.name)
      {:ok, %{state | environments: Map.put(state.environments, product.name, environment), app_failures: app_failures, faults: faults}}
    else
      {:environment, _started} ->
        {:ok, state}

      {:refused, kind, detail} ->
        state |> add_fault(product.name, kind, %{detail: detail}) |> then(fn {body, state} -> {:halt, body, state} end)

      {:error, {:cycle, names}} ->
        {:halt, {:error, "app_not_started", "the app environments the apps connect to come back round: #{Enum.join(names, " → ")}"}, state}

      {:error, {:missing_secrets, name, secrets}} ->
        missing_secrets(state, product.name, "#{name}: #{AppEnvironment.missing_secrets_text(secrets)}", secrets)

      {:error, {:build_failed, name, build}} ->
        change_build_failed(state, product.name, "#{name}: prepare", build)

      {:error, {:port_held, _name, _port, _holder} = held} ->
        state |> add_fault(product.name, "port", %{detail: AppEnvironment.port_held_text(held)}) |> then(fn {body, state} -> {:halt, body, state} end)

      {:error, reason} ->
        {:halt, {:error, "app_not_started", reason}, app_failed(state, product.name, %{"kind" => "app", "detail" => reason})}
    end
  end

  # The services the product's app and those it connects to need, as the pass's manifest says them now, run
  # before any of them starts, and every command of theirs has the variables of all the run has.
  defp with_services(state, product) do
    case state.services.start.(state.manifest, product.name) do
      {:ok, service_env} -> {:ok, %{state | app_options: Keyword.put(state.app_options, :service_env, service_env)}}
      {:error, why} -> {:refused, "services", why}
    end
  end

  # A port held, or a service that did not start, at an earlier start is cleared once the product starts cleanly.
  defp cleared_start_faults(faults, product) do
    case faults |> Map.get(product, []) |> Enum.reject(&(&1["kind"] in ["port", "services"])) do
      [] -> Map.delete(faults, product)
      kept -> Map.put(faults, product, kept)
    end
  end

  # An app that did not build or start stays the agent's error to answer (it may start it again),
  # and the pass keeps it, with the log its words end with, until the app starts.
  defp app_failed(state, product, fault), do: %{state | app_failures: Map.put(state.app_failures, product, fault)}

  # The change's own code did not build (a `prepare` step or an `app.builds` entry exited non-zero):
  # the agent's error too, kept as a `build` fault with the command, its status and its output,
  # which sends the change back to Rework rather than to a fix of the environment.
  defp change_build_failed(state, product, label, build) do
    detail = "#{label} `#{build.command}` exited with status #{build.exit_status}: #{build.output}"
    fault = %{"kind" => "build", "detail" => detail, "command" => build.command, "exit_status" => build.exit_status, "output" => build.output}
    {:halt, {:error, "build_failed", detail}, app_failed(state, product, fault)}
  end

  # Secrets the run holds no value for: the agent's error too, kept by their names for a person.
  defp missing_secrets(state, product, reason, secrets) do
    {:halt, {:error, "app_not_started", reason}, app_failed(state, product, %{"kind" => "secret", "detail" => reason, "secrets" => secrets})}
  end

  # What the pass cannot give a product, asked of the product and of those its app needs.
  defp refusal(product, products, services_faults) do
    unstarted =
      for %{app: %{services: services}} = needing <- products,
          name <- services,
          why = services_faults[AppServices.network_name(name)],
          do: "#{needing.name} needs the service #{name}, which the host did not start: #{why}"

    cond do
      unstarted != [] ->
        {:refused, "services", Enum.join(unstarted, "; ")}

      (AppEnvironment.desktop_app?(product) and product.app) && product.app.secrets != [] ->
        {:refused, "host", "#{product.name} declares app.secrets (#{Enum.join(product.app.secrets, ", ")}), and a desktop app gets none: symphony-desktop holds no secret"}

      true ->
        :ok
    end
  end

  defp open_entry(state, product) do
    cond do
      fault = answered_fault(state, product.name) -> {:halt, {:fault, fault}, state}
      entry = state.sessions[product.name] -> {:ok, entry, state}
      true -> open_new_entry(state, product)
    end
  end

  defp open_new_entry(state, product) do
    case state.open_session.(product) do
      {:ok, opened} ->
        entry = Map.put(opened, :product, product)
        {:ok, entry, %{state | sessions: Map.put(state.sessions, product.name, entry), relayed?: state.relayed? or relayed?(entry)}}

      {:error, {:environment_fault, error}} ->
        {body, state} = add_fault(state, product.name, adapter_fault_kind(error), error)
        {:halt, body, state}

      {:error, {code, detail}} ->
        {:halt, {:error, code, detail}, state}
    end
  end

  # The product's ui.target; a desktop app's app.env rides on it, since nothing is written for the
  # desktop user, a value naming a workspace path made absolute (the app does not run in the
  # workspace). No secret goes to an adapter. The artifacts of its builds ride on it as absolute
  # paths inside the workspace (`builds`), for `install`, and the catalog it draws (`catalog`), for
  # `open {component, state}`, `catalog_list` and `catalog_draw`: its launch and draw arguments
  # for the adapter to fill. The ui.target's `build` is not the adapter's: it becomes `app_path`.
  defp target(state, product, catalog) do
    for({key, value} <- (product.ui && product.ui.target) || %{}, key != :build, into: %{}, do: {Atom.to_string(key), value})
    |> put_present("environment", desktop_environment(state, product))
    |> put_present("catalog", catalog && catalog_target(catalog))
    |> put_present("builds", build_artifacts(state, product))
  end

  defp catalog_target(catalog) do
    %{"kind" => Atom.to_string(catalog.kind), "launch_arguments" => catalog.launch_args}
    |> put_present("draw_arguments", if(catalog.draw_args != [], do: catalog.draw_args))
    |> put_present("url_template", catalog.url_template)
  end

  defp desktop_environment(state, %{app: %{env: environment}} = product) when environment != %{} do
    if AppEnvironment.desktop_app?(product), do: Map.new(environment, fn {name, value} -> {name, workspace_value(state, value)} end)
  end

  defp desktop_environment(_state, _product), do: nil

  defp workspace_value(state, value) do
    path = Path.join(state.workspace, value)
    in_workspace? = value != "" and Path.type(value) == :relative and ".." not in Path.split(value)
    if in_workspace? and File.exists?(path), do: path, else: value
  end

  defp build_artifacts(state, %{app: %{builds: builds}}) do
    artifacts =
      for %{name: name, artifact: artifact} <- builds,
          {:ok, path} <- [artifact_path(state, artifact)],
          into: %{},
          do: {name, path}

    if artifacts != %{}, do: artifacts
  end

  defp build_artifacts(_state, _product), do: nil

  # A build's artifact as an absolute path, only inside the workspace.
  defp artifact_path(_state, nil), do: :none

  defp artifact_path(state, artifact) do
    workspace = Path.expand(state.workspace)
    path = Path.expand(artifact, workspace)
    if path == workspace or String.starts_with?(path, workspace <> "/"), do: {:ok, path}, else: {:outside, path}
  end

  # The app.builds entry the ui.target names (`build`), built once per tree, as the app the session
  # starts: its artifact's absolute path.
  defp target_build(state, product) do
    case product.ui && product.ui.target[:build] do
      nil ->
        {:ok, nil, state}

      name ->
        with {:ok, build} <- find_build(product, name),
             {:ok, path} <- built_artifact(state, build),
             {:ok, state} <- build_or_fail(state, product, build) do
          {:ok, path, state}
        else
          {:error, code, detail} -> {:halt, {:error, code, detail}, state}
          {:halt, _body, _state} = failed -> failed
        end
    end
  end

  defp built_artifact(state, build) do
    case artifact_path(state, build.artifact) do
      {:ok, path} -> {:ok, path}
      :none -> {:error, "invalid_params", "#{build.name} names no artifact: the session has no app to start"}
      {:outside, path} -> {:error, "invalid_params", "#{build.name}'s artifact #{path} is outside the workspace"}
    end
  end

  defp put_present(map, _key, nil), do: map
  defp put_present(map, key, value), do: Map.put(map, key, value)

  # The catalog a product draws itself, when its catalog names no other product.
  defp catalog_request(entry, state, method, params), do: state |> request(entry, method, params, catalog_timeout(state, method, params)) |> keep_pictures(entry)

  defp catalog_timeout(%{timeouts: %{catalog_draw_ms: {base, per_entry}}}, "catalog_draw", %{"entries" => entries}), do: base + per_entry * length(entries)
  defp catalog_timeout(_state, _method, _params), do: nil

  # The catalog that opens in `product`: the one it draws itself, or the one it serves for another product.
  defp catalog_in(state, %{catalogs: catalogs, name: name}) do
    Enum.find(catalogs, &(&1.product in [nil, name])) ||
      Enum.find_value(state.manifest.products, fn %{catalogs: catalogs} -> Enum.find(catalogs, &(&1.product == name and &1.kind in @served_kinds)) end)
  end

  # The catalog of `product` a tool opens: its only one, or the one `named` (its catalog part's id)
  # among several. Several and none named is refused: no catalog is picked by its order.
  defp choose_catalog(%{catalogs: []}, _named), do: :none
  defp choose_catalog(%{catalogs: [catalog]}, nil), do: {:ok, catalog}

  defp choose_catalog(%{catalogs: catalogs, name: name}, nil),
    do: {:error, "invalid_params", "#{name} is shown by #{length(catalogs)} catalogs (#{catalog_names(catalogs, name)}): name the one to open (catalog)"}

  defp choose_catalog(%{catalogs: catalogs, name: name}, named) do
    case Enum.find(catalogs, &((&1.product || name) == named)) do
      nil -> {:error, "invalid_params", "#{named} is not a catalog of #{name} (#{catalog_names(catalogs, name)})"}
      catalog -> {:ok, catalog}
    end
  end

  defp catalog_names(catalogs, name), do: Enum.map_join(catalogs, ", ", &(&1.product || name))

  @doc """
  Whether the product `name`'s catalog is listed and drawn with the product's app not started: each
  of its catalogs is served by an `app` of its own (a Storybook beside the site it shows, whose API
  and database it needs none of), or its one catalog is drawn by its own built program with no window
  opened (a catalog with `draw_args`, of a desktop app QA builds).
  """
  @spec catalog_needs_no_app?(RepoManifest.t(), String.t() | nil) :: boolean()
  def catalog_needs_no_app?(%{products: products}, name) do
    case Enum.find(products, &(&1.name == name)) do
      %{catalogs: [catalog]} = product -> program?(catalog, Enum.find(products, &(&1.name == (catalog.product || product.name)))) or served_alone?(products, product)
      %{catalogs: [_catalog | _catalogs]} = product -> served_alone?(products, product)
      _none -> false
    end
  end

  defp program?(%{draw_args: [_argument | _arguments]}, %{ui: %{target: %{build: build}}} = product) when is_binary(build), do: AppEnvironment.desktop_app?(product)
  defp program?(_catalog, _product), do: false

  defp served_alone?(products, %{catalogs: catalogs, name: name}), do: Enum.all?(catalogs, &serving(products, &1, name))

  # The product whose own `app` serves `catalog`, of the product `name`; nil for a catalog that product or a
  # program draws.
  defp serving(products, catalog, name) do
    if catalog.kind in @served_kinds and catalog.product not in [nil, name],
      do: Enum.find(products, &(&1.name == catalog.product and match?(%{app: %{}}, &1)))
  end

  @doc "The catalogs of the product `name` that an `app` of their own serves (a Storybook beside the site it shows), each a product with a UI a pass can drive as the page it is."
  @spec served_catalogs(RepoManifest.t(), String.t() | nil) :: [Product.t()]
  def served_catalogs(%{products: products}, name) do
    for %{name: ^name, catalogs: catalogs} <- products,
        catalog <- catalogs,
        %{ui: %{}} = served <- [serving(products, catalog, name)],
        do: served
  end

  # Whose catalog is asked for: the app that runs (the one it shows, when that is a catalog served by itself), or
  # the one the call names when no app is needed.
  defp catalog_owner(state, arguments) do
    with nil <- running_owner(state),
         {:ok, product} <- primary_product(arguments, state),
         true <- catalog_needs_no_app?(state.manifest, product.name) do
      %{product: product, adapter: product.ui && product.ui.adapter}
    else
      %{session: _session} = primary -> primary
      _no_app -> nil
    end
  end

  defp running_owner(%{primary: primary} = state) do
    shown =
      for [name | catalogs] <- subjects_with_catalogs(state),
          primary in catalogs,
          catalog_needs_no_app?(state.manifest, name),
          do: name

    case {state.sessions[primary], shown} do
      {%{adapter: adapter}, [name | _others]} -> %{session: nil, product: Enum.find(state.manifest.products, &(&1.name == name)), adapter: adapter}
      {entry, _none} -> entry
    end
  end

  # The session a catalog is asked on, and what is asked: its built program's when it answers by itself
  # (the `target` says which), else the app's that draws it, started if it is another product's.
  defp catalog_session(state, owner, product, catalog, params) do
    cond do
      program?(catalog, product) ->
        with {:ok, entry, app_path, state} <- state |> drop_ended_session(product) |> open_on_build(product) do
          {:ok, entry, Map.put(params, "target", state |> target(product, catalog) |> Map.put("app_path", app_path)), state}
        end

      product.name == owner.product.name ->
        {:ok, owner, params, state}

      true ->
        with {:ok, entry, _started, state} <- start_session(state, product, catalog), do: {:ok, entry, params, state}
    end
  end

  # The owner's catalog lists its entries, or draws one, on the product that draws it; the current
  # product stays as it was.
  defp on_catalog(state, owner, {tool, named}, method, params) do
    product = owner.product

    case choose_catalog(product, named) do
      :none ->
        add_gap(state, %{"gap" => tool, "adapter" => owner.adapter, "reason" => "#{product.name} declares no catalog"})

      {:error, code, detail} ->
        {{:error, code, detail}, state}

      {:ok, catalog} ->
        with {:ok, catalog_product} <- find_product(state, catalog.product || product.name),
             :ok <- same_host(state, product, catalog_product),
             {:ok, entry, params, state} <- catalog_session(state, owner, catalog_product, catalog, params) do
          on_session(state, entry, tool, [], &ask_catalog(&1, &2, method, params))
        else
          {:error, code, detail} -> {{:error, code, detail}, state}
          {:halt, body, state} -> {body, state}
        end
    end
  end

  defp without_sources({:ok, %{"entries" => entries}}), do: {:ok, %{"entries" => Enum.map(entries, &Map.delete(&1, "sources_sha256"))}}
  defp without_sources(not_listed), do: not_listed

  # A catalog's answer. An entry it does not have by the name asked, and lists under the same name written
  # another way (`CatalogEntries`), is drawn by the listed one, which its answer then says.
  defp ask_catalog(entry, state, "catalog_draw", params) do
    with {{:ok, %{"drawn" => drawn}}, state} <- catalog_request(entry, state, "catalog_draw", params) do
      {drawn, state} = redraw_by_listed_names(state, entry, params, drawn)
      {{:ok, %{"drawn" => drawn}}, state}
    end
  end

  defp ask_catalog(entry, state, method, params), do: catalog_request(entry, state, method, params)

  defp redraw_by_listed_names(state, entry, %{"entries" => asked} = params, drawn) do
    unknown = for {names, {%{"error" => %{"code" => "not_found"}}, position}} <- Enum.zip(asked, Enum.with_index(drawn)), do: {position, names}
    listed = if unknown == [], do: [], else: listed_entries(state, entry, Map.take(params, ["target"]))
    renamed = for {position, names} <- unknown, named = Map.merge(names, CatalogEntries.listed_names(listed, names)), named != names, do: {position, named}

    with [_ | _] <- renamed,
         {{:ok, %{"drawn" => drawn_again}}, state} <- catalog_request(entry, state, "catalog_draw", %{params | "entries" => Enum.map(renamed, &elem(&1, 1))}) do
      answers = Enum.zip_with(renamed, drawn_again, fn {position, named}, answer -> {position, named |> Map.take(~w(component state)) |> Map.merge(answer)} end)
      {Enum.reduce(answers, drawn, fn {position, answer}, drawn -> List.replace_at(drawn, position, answer) end), state}
    else
      [] -> {drawn, state}
      {_not_drawn, state} -> {drawn, state}
    end
  end

  # What the catalog lists, none when it can't: a page that is no Storybook lists nothing, which is no gap of
  # the call that asked for an entry by name.
  defp listed_entries(state, entry, params) do
    case Session.call(entry.session, "catalog_list", params, call_timeout_ms(state, entry, "catalog_list")) do
      {:ok, %{"entries" => entries}} -> entries
      {:error, _not_listed} -> []
    end
  end

  # An entry is opened in the window's size and the appearance its call names, as the app is: the sizes
  # by name are the ones the app it draws declares. Neither has a default, so a call without is refused
  # before anything opens.
  defp open_catalog(state, primary, arguments) do
    product = primary.product

    case {choose_catalog(product, arguments["catalog"]), opening_window(product, arguments), unnamed_appearance(arguments)} do
      {{:ok, catalog}, {:ok, size}, nil} ->
        entry_params = arguments |> Map.take(~w(component state appearance)) |> put_present("window", window_params(size))
        open_catalog_entry(state, primary, catalog, {catalog, entry_params, size})

      {{:ok, _catalog}, window, appearance} ->
        problems = for({:error, problem} <- [window], do: problem) ++ List.wrap(appearance)
        {{:error, "invalid_params", refused_entry("ui_open", product, arguments, problems)}, state}

      {not_chosen, _window, _appearance} ->
        catalog_not_chosen(state, primary, "ui_open.catalog", not_chosen)
    end
  end

  # Entries drawn with no window, one or a list: the width and the appearances are the call's, as an
  # opened one's. One answers its pictures or its error; a list, each entry's beside its name.
  defp draw_asked(state, owner, %{"entries" => entries} = arguments) do
    product = owner.product
    named = &(is_map(&1) and is_binary(&1["component"]) and is_binary(&1["state"]))

    cond do
      not match?([_entry | _entries], entries) or not Enum.all?(entries, named) ->
        {{:error, "invalid_params", "`entries` is a list of {component, state, appearance}. Nothing was drawn."}, state}

      problem = Enum.find_value(entries, &unnamed_appearance/1) ->
        {{:error, "invalid_params", "Of an entry, #{problem} Nothing was drawn."}, state}

      true ->
        asked = Enum.map(entries, &Map.take(&1, ~w(component state appearance)))
        {body, state} = draw_at_width(state, owner, arguments, WindowSizes.resolve_width(product, arguments["width"]), asked)
        {beside_names(body, asked), state}
    end
  end

  defp draw_asked(state, owner, %{"component" => component, "state" => entry_state} = arguments) when is_binary(component) and is_binary(entry_state),
    do: draw_entry(state, owner, arguments)

  defp draw_asked(state, _owner, _arguments),
    do: {{:error, "invalid_params", "{{tool:ui_catalog_draw}} takes `component`, `state` and `appearance`, or `entries`, a list of them. Nothing was drawn."}, state}

  defp draw_at_width(state, owner, arguments, {:ok, width}, asked),
    do: on_catalog(state, owner, {"ui_catalog_draw", arguments["catalog"]}, "catalog_draw", %{"width" => width, "entries" => asked})

  defp draw_at_width(state, owner, arguments, {:error, problem}, _asked),
    do: {{:error, "invalid_params", refused_entry("ui_catalog_draw", owner.product, Map.delete(arguments, "appearance"), [problem])}, state}

  defp beside_names({:ok, %{"drawn" => drawn} = result}, asked), do: {:ok, %{result | "drawn" => Enum.zip_with(asked, drawn, &Map.merge/2)}}
  defp beside_names(not_drawn, _asked), do: not_drawn

  defp draw_entry(state, owner, arguments) do
    product = owner.product

    width = WindowSizes.resolve_width(product, arguments["width"])

    case {choose_catalog(product, arguments["catalog"]), width, unnamed_appearance(arguments)} do
      {{:ok, _catalog}, {:ok, width}, nil} ->
        params = %{"width" => width, "entries" => [Map.take(arguments, ~w(component state appearance))]}
        {body, state} = on_catalog(state, owner, {"ui_catalog_draw", arguments["catalog"]}, "catalog_draw", params)
        {only_entry_drawn(body), state}

      {{:ok, _catalog}, width, appearance} ->
        problems = for({:error, problem} <- [width], do: problem) ++ List.wrap(appearance)
        {{:error, "invalid_params", refused_entry("ui_catalog_draw", product, arguments, problems)}, state}

      {not_chosen, _width, _appearance} ->
        catalog_not_chosen(state, owner, "ui_catalog_draw", not_chosen)
    end
  end

  defp only_entry_drawn({:ok, %{"drawn" => [%{"error" => %{"code" => code, "detail" => detail}}]}}), do: {:error, code, detail}
  defp only_entry_drawn({:ok, %{"drawn" => [drawn]}}), do: {:ok, drawn}
  defp only_entry_drawn(not_drawn), do: not_drawn

  defp unnamed_appearance(%{"appearance" => appearance}) when appearance in @appearances, do: nil
  defp unnamed_appearance(%{"appearance" => other}), do: "`appearance` is #{Jason.encode!(other)}, not `light` or `dark`."
  defp unnamed_appearance(_arguments), do: "`appearance` is missing: `light` or `dark`, and there is no default."

  # The call as it was made, with the size and the appearance a catalog entry needs.
  defp refused_entry(tool, product, arguments, problems) do
    size =
      cond do
        tool == "ui_catalog_draw" -> {"width", WindowSizes.example_width(product)}
        WindowSizes.window?(product) -> {"window", WindowSizes.example(product)}
        true -> nil
      end

    example = arguments |> Map.drop(~w(window width)) |> Map.put("appearance", "light")
    example = if size, do: Map.put(example, elem(size, 0), elem(size, 1)), else: example
    sizes = if size, do: [WindowSizes.choices(product)], else: []
    nothing = if tool == "ui_open", do: "Nothing was opened.", else: "Nothing was drawn."
    Enum.join(problems ++ [nothing] ++ sizes ++ ["For example #{ToolNames.marker_or_given(tool)} #{Jason.encode!(example)}."], " ")
  end

  defp catalog_not_chosen(state, primary, tool, :none), do: add_gap(state, %{"gap" => tool, "adapter" => primary.adapter, "reason" => "#{primary.product.name} declares no catalog"})
  defp catalog_not_chosen(state, _primary, _tool, {:error, code, detail}), do: {{:error, code, detail}, state}

  defp open_catalog_entry(%{} = state, %{product: %{name: name}} = primary, %{product: catalog_name}, opened) when catalog_name in [nil, name],
    do: on_session(%{state | current: name}, primary, "ui_open", ["ui_open.catalog"], &open_entry_at_size(altered(&2, name, "a catalog entry opened in it"), &1, opened))

  defp open_catalog_entry(state, primary, %{product: catalog_name} = catalog, opened), do: open_catalog_product(state, primary, catalog_name, catalog, opened)

  defp open_entry_at_size(state, entry, {catalog, entry_params, size}) do
    case open_by_listed_names(state, entry, catalog, entry_params) do
      {{:ok, opened}, state} -> state |> now_in(entry.product, entry_params["appearance"]) |> open_at(entry, opened, size)
      failed -> failed
    end
  end

  # An entry the catalog does not have by the name asked, and lists under the same name written another way
  # (`CatalogEntries`), is opened by the listed one, which the answer then says.
  defp open_by_listed_names(state, entry, catalog, params) do
    asked = Map.take(params, ~w(component state))

    with {{:error, "not_found", _detail}, state} = not_found <- open_entry_named(state, entry, catalog, params),
         listed = listed_entries(state, entry, %{}),
         {_not_found, names} when names != asked <- {not_found, CatalogEntries.listed_names(listed, params)},
         {{:ok, opened}, state} <- open_entry_named(state, entry, catalog, Map.merge(params, names)) do
      {{:ok, Map.merge(opened, names)}, state}
    else
      {not_found, ^asked} -> not_found
      answer -> answer
    end
  end

  defp open_entry_named(state, entry, catalog, params) do
    if is_binary(catalog.url_template) and String.contains?(catalog.url_template, "{appearance}"),
      do: open_catalog_entry_at(state, entry, params, params["appearance"]),
      else: state |> left_catalog_entry(entry.product) |> request(entry, "open", params)
  end

  defp open_catalog_product(state, primary, catalog_name, catalog, opened) do
    with {:ok, catalog_product} <- find_product(state, catalog_name),
         :ok <- same_host(state, primary.product, catalog_product),
         {:ok, entry, _started, state} <- start_session(state, catalog_product, catalog) do
      on_session(%{state | current: catalog_name}, entry, "ui_open", ["ui_open.catalog"], &open_entry_at_size(&2, &1, opened))
    else
      {:error, code, detail} -> {{:error, code, detail}, state}
      {:halt, body, state} -> {body, state}
    end
  end

  defp same_host(state, primary, other) do
    {primary_host, other_host} = {host(state, primary), host(state, other)}

    if primary_host == other_host,
      do: :ok,
      else: {:error, "cross_host", "#{other.name} runs on a #{other_host} host and this pass on a #{primary_host} one: a pass does not span hosts."}
  end

  # A product whose app names no host, and that is no desktop app, runs on the one the pass is on.
  defp host(state, product) do
    cond do
      product.app && product.app.host -> product.app.host
      AppEnvironment.desktop_app?(product) -> :macos
      true -> state.host
    end
  end

  # A session runs on the host when its evidence is read back from there (`UiSessions.open_session/2`).
  defp relayed?(entry), do: Map.has_key?(entry, :fetch_evidence)

  # Each app is asked to stop, all at once, within `timeout_ms`. One its adapter did not stop is kept in
  # `unstopped` until a later stop of the same product does, or the pass's end settles whether it still
  # runs (`settle_end/2`).
  defp stop_everything(state, timeout_ms) do
    sessions = Map.values(state.sessions)

    answers =
      sessions
      |> Enum.map(&Task.async(fn -> {&1, stop_session(&1, timeout_ms)} end))
      |> Task.await_many(:infinity)

    of_primary = for {%{product: %{name: name}}, {:ok, result}} when name == state.primary <- answers, do: result
    stopped = List.first(of_primary, %{"state" => "stopped"})

    left =
      for {entry, {:error, error}} <- answers, into: %{} do
        detail = "its app could not be stopped (#{error.code}): #{error.detail}"
        {entry.product.name, unstopped(entry, detail, error.code)}
      end

    Enum.each(state.environments, fn {_name, environment} -> AppEnvironment.stop(environment) end)

    earlier = Map.drop(state.unstopped, Map.keys(state.sessions))
    {stopped, Map.values(left), %{state | sessions: %{}, environments: %{}, launched: %{}, installed: MapSet.new(), current: nil, unstopped: Map.merge(earlier, left)}}
  end

  defp stop_session(entry, timeout_ms) do
    answer = Session.call(entry.session, "stop", %{}, timeout_ms)
    Session.close(entry.session)
    answer
  end

  defp unstopped(entry, detail, code), do: %{product: entry.product.name, detail: detail, code: code, relayed?: relayed?(entry)}

  ## The runner's own tools and what the adapters' answers add

  defp look_params(arguments) do
    within = if is_binary(arguments["within"]), do: %{"within" => arguments["within"]}, else: %{}
    depth = if arguments["full"] == true, do: %{}, else: %{"depth" => @shallow_depth}
    arguments |> Map.take(~w(target crop app_report)) |> Map.merge(within) |> Map.merge(depth)
  end

  # A look whose answer goes to an agent, with its picture: it alone asks for a preview, and for a small
  # crop drawn large enough to read.
  defp shown_look_params(arguments), do: arguments |> look_params() |> Map.put("preview", true) |> Map.merge(crop_magnified(arguments))

  # A whole number of pixels a px, so that what is measured on the picture is easily told in px.
  defp crop_magnified(%{"target" => "crop", "crop" => %{"width" => width, "height" => height}}),
    do: %{"least_pixel_density" => (@readable_crop_pixels / max(width, height)) |> ceil() |> min(@most_crop_density)}

  defp crop_magnified(_arguments), do: %{}

  # A look with what is shown in its tree, kept as evidence.
  defp take_look(state, entry, params) do
    with {{:ok, look}, state} <- request(state, entry, "look", params) do
      region = if params["target"] == "crop", do: look["frame"]
      look = Map.update!(look, "tree", &shown_element(&1, region))
      if preview = look["preview"], do: bring_back(entry, Path.join(state.evidence_directory, preview), preview)
      {{:ok, look}, keep_look(state, entry, look)}
    end
  end

  # An element with what is shown under it: a page keeps elements it does not show, each in a frame of no
  # size, and a crop's picture leaves out what is beside its region. One of those stays when it holds one that
  # is shown. A field that says nothing is left out, and so is a text its name says already.
  defp shown_element(element, region) do
    children =
      for child <- element["children"] || [],
          shown = shown_element(child, region),
          is_map_key(shown, "children") or in_sight?(child["frame"], region),
          do: shown

    element
    |> Map.merge(%{"children" => children, "frame" => Map.new(element["frame"], fn {side, length} -> {side, to_tenth(length)} end)})
    |> Map.reject(fn {field, value} -> (field != "states" and value in [nil, "", []]) or (field == "text" and value == element["name"]) end)
  end

  defp in_sight?(%{"width" => width, "height" => height}, _region) when width == 0 and height == 0, do: false
  defp in_sight?(_frame, nil), do: true

  defp in_sight?(frame, region) do
    Enum.all?([{"x", "width"}, {"y", "height"}], fn {start, length} ->
      frame[start] < region[start] + region[length] and region[start] < frame[start] + frame[length]
    end)
  end

  defp to_tenth(length) when is_float(length), do: Float.round(length, 1)
  defp to_tenth(length), do: length

  defp keep_look(state, entry, %{"picture" => picture, "tree" => tree}) do
    state
    |> keep_file(entry, :picture, picture)
    |> keep(%{kind: :tree, label: Path.rootname(picture) <> ".tree.json", bytes: Jason.encode!(tree)})
  end

  defp keep_report({{:ok, %{"report" => report}} = body, state}, entry), do: {body, keep_file(state, entry, :report, report)}
  defp keep_report(answer, _entry), do: answer

  defp keep_pictures({{:ok, %{"drawn" => drawn}} = body, state}, entry) do
    pictures = Enum.flat_map(drawn, &Map.get(&1, "pictures", []))
    {body, Enum.reduce(pictures, state, &keep_file(&2, entry, :picture, &1))}
  end

  defp keep_pictures(answer, _entry), do: answer

  # A file the adapter wrote, by its path relative to the evidence directory: one the adapter wrote
  # on the host is brought into the directory first.
  defp keep_file(state, entry, kind, relative) do
    path = Path.join(state.evidence_directory, relative)
    file = %{kind: kind, label: relative, path: path}

    case bring_back(entry, path, relative) do
      :ok -> keep(state, file)
      {:error, why} -> keep(state, Map.put(file, :lost, why))
    end
  end

  # An error says why the file is not here, for the ticket to tell.
  defp bring_back(%{fetch_evidence: fetch}, path, relative), do: if(File.exists?(path), do: :ok, else: fetch_to(path, fetch, relative))

  defp bring_back(_entry, _path, _relative), do: :ok

  defp fetch_to(path, fetch, relative) do
    with {:ok, _inside} <- Path.safe_relative(relative),
         {:ok, contents} <- fetch.(relative) do
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, contents)
    else
      refused ->
        Logger.warning("A file the UI adapter wrote on the host was not brought back: file=#{relative} reason=#{inspect(refused)}")
        {:error, "it was not brought back from the host: #{FailureCause.describe(refused)}"}
    end
  end

  defp keep(state, evidence), do: %{state | evidence: [evidence | state.evidence]}

  # A file the agent wrote, inside the evidence folder, the workspace or `$TMPDIR` and at most
  # `@kept_file_max_bytes`, kept as a picture (by its extension) or a report, labelled by its path in
  # the one of them that holds it. The read is `WorkspaceFile`'s: one descriptor, no link followed, no
  # other hard link, a regular file within the limit.
  defp keep_agent_file(state, path) do
    with {:ok, label, root} <- agent_file(state, path),
         {:ok, %{bytes: bytes}} <- WorkspaceFile.read(root, label, @kept_file_max_bytes, "path") do
      kind = if String.downcase(Path.extname(label)) in @picture_extensions, do: :picture, else: :report
      file = %{kind: kind, label: label, bytes: bytes, source: Path.join(root, label), contents: :erlang.md5(bytes)}

      case SecretRedaction.check_file(bytes) do
        :ok -> {{:ok, %{"kept" => label, "kind" => Atom.to_string(kind)}}, keep(state, file)}
        # The agent is told now, and the ticket as it is asked to keep the file.
        {:error, why} -> {{:error, "invalid_params", "#{label} is not kept: #{why}"}, keep(state, file)}
      end
    else
      {:error, detail} -> {{:error, "invalid_params", detail}, state}
      {:error, code, detail} -> {{:error, code, detail}, state}
    end
  end

  # A file under the evidence folder, the workspace or $TMPDIR, reached through no symbolic link below
  # that root: a link would let the path name a file outside them while it reads as inside.
  defp agent_file(state, path) do
    case rooted(path, [state.evidence_directory, state.workspace, System.tmp_dir!()], state) do
      nil ->
        {:error, "#{path} is outside the workspace, $TMPDIR and the pass's evidence folder"}

      {label, root} ->
        if linked?(root, Path.split(label)), do: {:error, "#{path} goes through a symbolic link"}, else: {:ok, label, root}
    end
  end

  # `path` as a path in the first of `roots` that holds it, with that root. A relative one is the
  # evidence folder's file when it has it, else the workspace's.
  defp rooted(path, roots, state) do
    in_folder = Path.expand(path, state.evidence_directory)
    absolute = if File.exists?(in_folder), do: in_folder, else: Path.expand(path, state.workspace)
    root = roots |> Enum.map(&Path.expand/1) |> Enum.find(&inside?(absolute, &1))
    if root, do: {Path.relative_to(absolute, root), root}
  end

  defp inside?(path, directory), do: String.starts_with?(path, directory <> "/")

  defp linked?(root, components) do
    components
    |> Enum.scan(root, &Path.join(&2, &1))
    |> Enum.any?(&match?({:ok, %File.Stat{type: :symlink}}, File.lstat(&1)))
  end

  # An app the environment started that has exited is crashed, its log named as a crash report.
  # The app's own log is kept redacted of its secrets; the adapter's crash reports as they are.
  defp with_environment_health(state, entry, status) do
    exited =
      for environment <- environment_of(state, entry.product.name),
          %{state: {:exited, code}} = health <- AppEnvironment.health(environment),
          do: {environment, health, code}

    case exited do
      [] ->
        {{:ok, status}, state}

      [{environment, health, code} | _rest] ->
        adapter_reports = Map.get(status, "crash_reports", [])
        report = Path.basename(health.log)
        status = Map.merge(status, %{"state" => "crashed", "detail" => "#{health.product} exited with status #{code}", "crash_reports" => adapter_reports ++ [report]})
        state = Enum.reduce(adapter_reports, state, &keep_file(&2, entry, :report, &1))
        app_log = AppEnvironment.log_contents(environment, health.product)
        # The name the status gives is a file the agent can read and name as evidence.
        File.write!(Path.join(state.evidence_directory, report), app_log)
        {{:ok, status}, keep(state, %{kind: :report, label: report, bytes: app_log})}
    end
  end

  defp environment_of(state, name), do: state.environments |> Map.get(name) |> List.wrap()

  defp logs(arguments, state) do
    on_current(state, "ui_logs", [], fn entry, state ->
      case request(state, entry, "logs", %{}) do
        {{:ok, %{"entries" => entries}}, state} -> {{:ok, state |> this_starts_logs(entry, entries) |> UiLogs.answer(arguments)}, state}
        other -> other
      end
    end)
  end

  # What the app and its environment logged since the last `ui_start_app`: what a reused app logged
  # before it is an earlier step's (`leave_earlier_logs/2`).
  defp this_starts_logs(state, %{product: %{name: name}}, entries) do
    earlier = Map.get(state.earlier_logs, name, %{entries: 0, lines: %{}})

    environment =
      for environment <- Map.values(state.environments),
          {product, line} <- AppEnvironment.log_lines(environment, @log_lines, earlier.lines),
          do: %{"level" => "info", "text" => line, "source" => "app:#{product}"}

    Enum.drop(entries, earlier.entries) ++ environment
  end

  defp leave_earlier_logs(state, %{product: %{name: name}} = entry) do
    lines = state.environments |> Map.values() |> Enum.map(&AppEnvironment.log_line_counts/1) |> Enum.reduce(%{}, &Map.merge/2)

    with {{:ok, %{"entries" => entries}}, state} <- logged(state, entry) do
      {{:ok, %{}}, %{state | earlier_logs: Map.put(state.earlier_logs, name, %{entries: length(entries), lines: lines})}}
    end
  end

  defp logged(state, entry) do
    case Capabilities.status(entry.capabilities, "ui_logs") do
      {:unsupported, _reason} -> {{:ok, %{"entries" => []}}, state}
      _logs -> request(state, entry, "logs", %{})
    end
  end

  # The build (and the feed's build, when asked) is made once per tree, then installed.
  defp install(state, entry, arguments) do
    product = entry.product
    names = [arguments["build"] | List.wrap(arguments["feed"])]

    with {:ok, builds} <- find_builds(product, names),
         {:ok, state} <- build_all(state, product, builds) do
      state = %{state | installed: MapSet.put(state.installed, product.name)}
      state |> request(entry, "install", Map.take(arguments, ~w(build feed)), @install_timeout_ms) |> sized_unless_stopped(entry)
    else
      {:error, code, detail} -> {{:error, code, detail}, state}
      {:halt, body, state} -> {body, state}
    end
  end

  defp find_builds(product, names) do
    Enum.reduce_while(names, {:ok, []}, fn name, {:ok, found} ->
      case find_build(product, name) do
        {:ok, build} -> {:cont, {:ok, found ++ [build]}}
        error -> {:halt, error}
      end
    end)
  end

  defp find_build(product, name) do
    builds = (product.app && product.app.builds) || []

    case Enum.find(builds, &(&1.name == name)) do
      nil ->
        names = Enum.map_join(builds, ", ", & &1.name)
        {:error, "invalid_params", "#{inspect(name)} is not a build of #{product.name}; its builds: #{if names == "", do: "none", else: names}"}

      build ->
        {:ok, build}
    end
  end

  defp build_all(state, product, builds) do
    Enum.reduce_while(builds, {:ok, state}, fn build, {:ok, state} ->
      case build_or_fail(state, product, build) do
        {:ok, state} -> {:cont, {:ok, state}}
        error -> {:halt, error}
      end
    end)
  end

  defp build_or_fail(state, product, build) do
    case build_once(state, product, build) do
      {:ok, state} -> {:ok, state}
      {:exited, status, output} -> change_build_failed(state, product.name, "#{product.name}: #{build.name}", %{command: build.run, exit_status: status, output: output})
      {:error, detail} -> {:error, "build_failed", detail}
    end
  end

  # A build is made once per HEAD tree: asking again for the same tree, or for another build made
  # by the same line (a release pair and its feed), installs what was made.
  defp build_once(state, product, build) do
    with {:ok, tree} <- state.head_tree.(state.workspace) do
      if MapSet.member?(state.built, {build.run, tree}), do: {:ok, state}, else: run_build(state, product, build, tree)
    end
  end

  defp run_build(state, product, build, tree) do
    case AppEnvironment.run_step(product, build |> Map.get(:store, %{}) |> Map.put("run", build.run), state.app_options) do
      {:ok, 0} -> {:ok, %{state | built: MapSet.put(state.built, {build.run, tree})}}
      {:exited, _status, _output} = exited -> exited
      {:error, reason} -> {:error, "#{build.name} (`#{build.run}`) #{reason}"}
    end
  end

  defp read_head_tree(workspace) do
    case Workspace.safe_git(["rev-parse", "HEAD^{tree}"], cd: workspace, stderr_to_stdout: true) do
      {tree, 0} -> {:ok, String.trim(tree)}
      {output, _status} -> {:error, "the workspace's HEAD tree could not be read: #{String.trim(output)}"}
    end
  end

  defp bounded_wait(timeout_ms) when is_integer(timeout_ms) and timeout_ms > 0, do: min(timeout_ms, @wait_max_ms)
  defp bounded_wait(_timeout_ms), do: @wait_default_ms

  # `find` until the condition holds or the bound passes; any error but not_found and timeout ends it.
  defp wait_for(state, entry, condition, deadline) do
    remaining = deadline - System.monotonic_time(:millisecond)

    if remaining <= 0 do
      expected = if condition.absent, do: "gone", else: condition.state
      waited_in_vain = {{:error, "timeout", "nothing matching #{Jason.encode!(condition.locator)} was #{expected} within #{condition.timeout_ms} ms"}, state}
      if condition.absent, do: with_names_left(waited_in_vain, condition), else: with_names_after_wait(waited_in_vain, entry, condition)
    else
      {answer, state} = request(state, entry, "find", condition.locator, min(remaining, state.timeouts.call_ms))

      case wait_outcome(answer, condition) do
        # A find that gave no answer says nothing of what is left: what the last one read stands.
        :again -> wait_again(state, entry, condition, deadline)
        {:shown, element} -> wait_again(state, entry, %{condition | left: {:shown, element}}, deadline)
        :unmatched -> gone_unless_named(state, entry, condition, deadline)
        :missing -> in_any_role(state, entry, condition, deadline)
        {:done, body} -> {body, state}
      end
    end
  end

  # What is on the screen in the state asked for, under another role than a kindless one, is what the wait is
  # for: it answers it and says its role. A role that says a kind (a heading, a dialog) is waited for,
  # since the link that opens a page often has the name of the page's heading.
  defp in_any_role(state, entry, condition, deadline) do
    with %{} = locator <- unkinded(condition.locator),
         timeout_ms = max(deadline - System.monotonic_time(:millisecond), 1),
         {answer, state} = request(state, entry, "find", locator, min(timeout_ms, state.timeouts.call_ms)),
         {:done, {:ok, %{"element" => element}}} <- wait_outcome(answer, condition) do
      {{:ok, %{"element" => element, "note" => "Its role is #{element["role"]}, not #{condition.locator["role"]}."}}, state}
    else
      _not_there -> wait_again(state, entry, condition, deadline)
    end
  end

  # The locator without its kindless role, when it names its element in another way; nil for any other.
  defp unkinded(%{"role" => role} = locator) when role in @kindless_roles do
    if Enum.any?(~w(name test_id text), &is_map_key(locator, &1)), do: Map.delete(locator, "role")
  end

  defp unkinded(_locator), do: nil

  # Gone is that nothing shown can be the element asked for, as a find would take its name
  # (`found_by_part_of_name/3`): "Loading" on the screen is no proof that "loading" is gone, nor is a screen
  # that can't be read.
  defp gone_unless_named(state, entry, condition, deadline) do
    case names_left(state, entry, Protocol.with_listed_roles(condition.locator)) do
      {[], state} -> {{:ok, %{}}, state}
      {left, state} -> wait_again(state, entry, %{condition | left: left}, deadline)
    end
  end

  defp names_left(state, entry, %{"name" => _name} = locator) do
    case searched_tree(state, entry, locator) do
      {nil, state} -> {:not_read, state}
      {tree, state} -> {NearestNames.names_with(locator, tree), state}
    end
  end

  defp names_left(state, _entry, _locator), do: {[], state}

  defp with_names_left({{:error, "timeout", detail}, state}, condition) do
    told =
      case condition.left do
        [] -> ""
        {:shown, element} -> ". Still on the screen: #{NearestNames.describe_element(element, condition.locator)}"
        :not_read -> ". Nothing has that name, and the screen could not be read for one like it"
        names -> ". " <> NearestNames.describe_left(condition.locator["name"], names)
      end

    {{:error, "timeout", detail <> told}, state}
  end

  # What the element is in place of the state waited for: the states it does have, since the one the caller
  # is after may go by another name (a navigation's link to the open page is current, not selected).
  defp states_said("visible", _states), do: "hidden"
  defp states_said(wanted, []), do: "not #{wanted}, and in no state"
  defp states_said(wanted, states), do: "not #{wanted}, but #{Enum.join(states, ", ")}"

  # What a find of the same locator says now: the names nearest to it, as its not_found does, or the element
  # that is there and never reached the state.
  defp with_names_after_wait({{:error, "timeout", detail}, state}, entry, %{locator: locator, state: wanted}) do
    case request(state, entry, "find", locator) do
      {{:error, "not_found", _none}, state} ->
        {{:error, _code, told}, state} = with_nearest_names({{:error, "not_found", detail}, state}, entry, locator)
        {{:error, "timeout", told}, state}

      {{:ok, %{"elements" => [element | _more]}}, state} ->
        {{:error, "timeout", "#{detail}. It is there, #{states_said(wanted, element["states"])}: #{NearestNames.describe_element(element, locator)}"}, state}

      {{:error, code, why}, state} ->
        {{:error, "timeout", "#{detail}. What is on the screen could not be read: #{code}: #{why}"}, state}

      fault_or_gap ->
        fault_or_gap
    end
  end

  # The protocol answers no match as not_found, never as an empty list. An element scrolled out
  # of view is there, for a wait as for a find; gone is no match that shows: one still in the tree but hidden
  # is gone, as it is on every platform. A find describes
  # only the first matches (`more`), so a state none of them is in may be on one past them: the
  # locator must then be more specific, never waited on to a false timeout.
  defp wait_outcome({:ok, %{"elements" => elements} = found}, condition) do
    reached? = if condition.absent or condition.state == "visible", do: &Element.shown?/1, else: &(condition.state in &1["states"])

    case {Enum.find(elements, reached?), condition.absent, found["more"] == true} do
      {nil, _absent, true} -> {:done, {:error, "invalid_params", too_broad(condition)}}
      {nil, true, false} -> {:done, {:ok, %{}}}
      {nil, false, false} -> :again
      {element, true, _more} -> {:shown, element}
      {element, false, _more} -> {:done, {:ok, %{"element" => element}}}
    end
  end

  defp wait_outcome({:error, "not_found", _detail}, %{absent: true}), do: :unmatched
  defp wait_outcome({:error, "not_found", _detail}, _condition), do: :missing
  defp wait_outcome({:error, "timeout", _detail}, _condition), do: :again
  defp wait_outcome(answer, _condition), do: {:done, answer}

  defp too_broad(condition) do
    expected = if condition.absent, do: "visible", else: condition.state

    "#{Jason.encode!(condition.locator)} matches more than the #{Protocol.find_limit()} elements a find describes, " <>
      "and none of those is #{expected}: the query must be more specific (within, test_id, name)"
  end

  defp wait_again(state, entry, condition, deadline) do
    Process.sleep(max(min(state.waits.poll_ms, deadline - System.monotonic_time(:millisecond)), 0))
    wait_for(state, entry, condition, deadline)
  end

  defp measure(state, _entry, [], frames) do
    frames = Enum.reverse(frames)
    distances = for [from, to] <- Enum.chunk_every(frames, 2, 1, :discard), do: distance(from, to)
    {{:ok, %{"frames" => frames, "distances" => distances}}, state}
  end

  defp measure(state, entry, [handle | rest], frames) do
    case request(state, entry, "read", %{"handle" => handle}) do
      {{:ok, %{"element" => %{"frame" => frame}}}, state} -> measure(state, entry, rest, [%{"handle" => handle, "frame" => frame} | frames])
      other -> other
    end
  end

  # The space between two frames on each axis: positive when they are apart, negative when they overlap.
  defp distance(%{"handle" => from, "frame" => a}, %{"handle" => to, "frame" => b}) do
    %{
      "from" => from,
      "to" => to,
      "horizontal" => max(b["x"] - (a["x"] + a["width"]), a["x"] - (b["x"] + b["width"])),
      "vertical" => max(b["y"] - (a["y"] + a["height"]), a["y"] - (b["y"] + b["height"]))
    }
  end

  # The file is the pass's, so it goes to its evidence folder, never to the clone, and is answered by
  # its whole path, which the app opens.
  defp write_workspace_file(state, arguments) do
    with {:ok, path} <- evidence_path(state, arguments["path"]),
         {:ok, contents} <- workspace_file_contents(state, arguments),
         :ok <- File.mkdir_p(Path.dirname(path)),
         :ok <- File.write(path, contents) do
      {{:ok, %{"written" => path}}, state}
    else
      {:error, code, detail} -> {{:error, code, detail}, state}
      {:error, reason} -> {{:error, "write_failed", "#{arguments["path"]} could not be written: #{:file.format_error(reason)}"}, state}
    end
  end

  defp workspace_file_contents(_state, %{"content" => content}) when is_binary(content), do: {:ok, content}

  defp workspace_file_contents(state, %{"from" => from}) when is_binary(from) do
    roots = [state.evidence_directory, state.workspace, System.tmp_dir!()]
    with {:ok, %{bytes: bytes}} <- read_from(state, from, roots), do: {:ok, bytes}
  end

  defp workspace_file_contents(_state, _arguments), do: {:error, "invalid_params", "{{tool:ui_write_workspace_file}} takes content, or from: a file in the workspace"}

  # Each read through `WorkspaceFile`'s checks, in the root that holds it.
  defp read_from(state, from, roots) do
    case rooted(from, roots, state) do
      nil -> {:error, "invalid_params", "from must be a path inside the workspace or the pass's evidence folder: #{from}"}
      {path, root} -> WorkspaceFile.read(root, path, @max_file_bytes, "from")
    end
  end

  # A file of the workspace or the evidence folder handed to the app, its bytes in base64, as the
  # adapter may run on another host, and its MIME type from its extension.
  defp workspace_file(state, path) do
    with {:ok, %{name: name, bytes: bytes}} <- read_from(state, path, [state.evidence_directory, state.workspace]) do
      {:ok, %{name: name, content_base64: Base.encode64(bytes), mime_type: MIME.from_path(name)}}
    end
  end

  defp device_file_name(name) do
    if Regex.match?(@file_name, name),
      do: {:ok, name},
      else: {:error, "invalid_params", "#{inspect(name)} is not a file name: 1 to 128 letters, digits, `.`, `_` or `-`, starting with a letter or digit"}
  end

  defp add_upload_file(state, path, {:ok, files}) do
    with {:ok, file} <- workspace_file(state, path),
         {:ok, name} <- device_file_name(file.name) do
      {:cont, {:ok, [%{"name" => name, "content_base64" => file.content_base64, "mime_type" => file.mime_type} | files]}}
    else
      error -> {:halt, error}
    end
  end

  # Where in the evidence folder a file is written: a path in it, or its whole path.
  defp evidence_path(state, path) when is_binary(path) and path != "" do
    whole = Path.expand(path, state.evidence_directory)

    if inside?(whole, Path.expand(state.evidence_directory)),
      do: {:ok, whole},
      else: {:error, "invalid_params", "path must be a path inside the pass's evidence folder: #{path}"}
  end

  defp evidence_path(_state, _path), do: {:error, "invalid_params", "path must be a path inside the pass's evidence folder"}

  ## Tool specs

  @handle %{"type" => "string", "description" => "An element handle from {{tool:ui_find}}, {{tool:ui_look}} or {{tool:ui_read}}."}
  @point %{"type" => "object", "properties" => %{"x" => %{"type" => "number"}, "y" => %{"type" => "number"}}, "required" => ["x", "y"]}
  @look_after %{
    "type" => "string",
    "enum" => UiPictureTarget.targets(),
    "description" => "Answer the view the action left too (view: a {{tool:ui_look}}'s picture and shallow tree), and what its picture shows. " <> UiPictureTarget.guide()
  }
  @role %{
    "type" => "string",
    "enum" => ~w(button link textbox checkbox switch menu menuitem list listitem row cell tab dialog image heading text group window other),
    "description" =>
      "A landmark (banner, navigation, main, region) is a group; an element with none of these roles is other. A web page's own role name (radio, figure, img, a landmark) is taken as the role it is listed under."
  }
  @target %{
    "type" => "object",
    "description" =>
      "{handle}, {point: {x, y}} in px, as elements' frames are, inside the window, or a locator as {{tool:ui_find}} takes it (role, name, test_id, text, within): the element it finds, the one match or else the one visible match.",
    "properties" => %{
      "handle" => @handle,
      "point" => @point,
      "role" => @role,
      "name" => %{"type" => "string"},
      "test_id" => %{"type" => "string"},
      "text" => %{"type" => "string"},
      "within" => @handle
    }
  }
  @frame %{
    "type" => "object",
    "description" => "The region to show when the picture's target is crop, in px: an element's frame as it was answered. Only with crop.",
    "properties" => %{"x" => %{"type" => "number"}, "y" => %{"type" => "number"}, "width" => %{"type" => "number"}, "height" => %{"type" => "number"}},
    "required" => ["x", "y", "width", "height"]
  }
  @window_argument %{
    "anyOf" => [
      %{"type" => "string"},
      %{"type" => "object", "required" => ["width", "height"], "properties" => %{"width" => %{"type" => "integer"}, "height" => %{"type" => "integer"}}}
    ]
  }
  @element_state %{"type" => "string", "enum" => @element_states}
  @locator %{
    "role" => @role,
    "name" => %{
      "type" => "string",
      "description" =>
        "The accessible name: the visible words of a heading, a button, a link, a list item, a menu item or a tab, the label of a control. Give it whole; when no element has it whole, words of it name the one element whose name holds them, and matched_names says that name ({{tool:ui_wait_for}} takes it whole only). Plain text (role text) is found by text."
    },
    "test_id" => %{"type" => "string", "description" => "The element's test id; the adapter knows which attribute holds it."},
    "text" => %{
      "type" => "string",
      "description" =>
        "Words the element's visible text contains, in any case; elements whose whole text it is come first, then the shortest. Words no element's text has are looked for in the names, a whole name before a part of one: a row, a field, a checkbox and a dialog have a name and no text. Give it with no role to find the words whatever shows them: role text is plain text only, never a heading or a button."
    },
    "within" => @handle
  }
  @hold %{"type" => "integer", "minimum" => 0, "maximum" => 10_000, "description" => "Milliseconds to hold."}

  defp tool_spec("ui_start_app"),
    do:
      spec(
        "ui_start_app",
        "Start the product's app environment (manifest app) and its app, and attach a session. The pass's primary target. " <>
          "window is the size the app opens at, set before this answers; the answer's window is the size it has. There is no default: choose one the app declares, or a size. " <>
          "settings picks the launch settings the product declares (ui.launch_settings), and no others, with appearance always named when it declares one; " <>
          "{{tool:ui_places}} says, before any app starts, what each product takes for both, with an example call. An app already running takes another window or appearance as it runs; in other settings it is stopped first with {{tool:ui_stop_app}}.",
        %{
          "product" => %{
            "type" => "string",
            "description" =>
              "The product's name; needed when the manifest has more than one. A catalog served by an app of its own (a Storybook) is started by its name too, once the product it shows is stopped."
          },
          "window" => %{
            "description" =>
              "The window's size: the name of one the product declares (ui.window_sizes, as {{tool:ui_places}} lists them), or {width, height} in px. " <>
                "Required for a macOS or web app; a phone or a server has no window of its own to size, and takes none.",
            "anyOf" => @window_argument["anyOf"]
          },
          "settings" => %{
            "type" => "object",
            "additionalProperties" => %{"type" => "string"},
            "description" => "Launch settings by name, each with its value, as {{tool:ui_places}} lists them (the product's ui.launch_settings)."
          }
        }
      )

  defp tool_spec("ui_stop_app"), do: spec("ui_stop_app", "Stop every app of the pass and its app environment, and detach.", %{})
  defp tool_spec("ui_app_status"), do: spec("ui_app_status", "The app's health and crash reports. A host lacking a grant answers environment_fault, never a QA failure.", %{})

  defp tool_spec("ui_open"),
    do:
      spec(
        "ui_open",
        "Open one of the app's places by name (`place`, and its `params`): Symphony takes it there and answers once the place is on screen, " <>
          "else with what was expected and what shows. Use it for every place the app declares; click your way only when the navigation is what you judge. " <>
          "Or open a route, URL or deep link no place covers (`route`, with the `window` and the `appearance` to open it in when they are to change), or a catalog entry {component, state, window, appearance} (on the catalog's product, which becomes current until a route is opened), or go back to the previous page in the current tab's history (back: true), which answers the page it landed on. " <>
          "It returns when the page has loaded (a browser's, with its `page`), so no wait is needed after it. A page answered with an HTTP error is open too: `page` says its http_status. look: \"window\" shows it in the same call.",
        %{
          "place" => %{"type" => "string", "description" => "A place's name, as the pass's prompt and {{tool:ui_places}} list them."},
          "params" => %{"type" => "object", "additionalProperties" => %{"type" => "string"}, "description" => "The place's params by name. Only with place."},
          "route" => %{"type" => "string"},
          "component" => %{"type" => "string"},
          "state" => %{"type" => "string"},
          "window" =>
            Map.put(
              @window_argument,
              "description",
              "The window to open in, required with component and state on a macOS or web app, and taken with a route: the name of a size the product declares, or {width, height} in px. A catalog entry has no default; a route without it keeps the window as it is."
            ),
          "appearance" => %{
            "type" => "string",
            "enum" => @appearances,
            "description" =>
              "The appearance to open in, required with component and state, and taken with a route. A catalog entry has no default; a route without it keeps the appearance the app is in."
          },
          "catalog" => @catalog_argument,
          "back" => %{"type" => "boolean", "enum" => [true]}
        }
      )

  defp tool_spec("ui_places"),
    do:
      spec(
        "ui_places",
        "The app's named places, each with its params, and `showing`, the one open now. `{{tool:ui_open}}` opens one by name. " <>
          "`start` is what {{tool:ui_start_app}} takes for the product: the sizes its window is made for, its launch settings, which of them must be named, and an example call. " <>
          "With no app started yet, both for each product you drive: call it before the first start.",
        %{}
      )

  defp tool_spec("ui_look"),
    do:
      spec(
        "ui_look",
        "A picture of target and the element tree of the current view, or of one element's subtree (within: a handle). The tree holds what is shown, with the fields that say something, and is cut to a few levels unless full is true. " <>
          "Answers the frame it shows, not_shown (what the app has open that a window's picture leaves out), and the file's picture_size, pixel_density times the frame. A small crop comes magnified. " <>
          "Take coordinates from frames, never by measuring the picture file.",
        %{
          "target" => %{"type" => "string", "enum" => UiPictureTarget.targets(), "description" => "What the picture shows; there is no default. " <> UiPictureTarget.guide()},
          "within" => %{"type" => "string", "description" => "An element handle: its subtree only, as {{tool:ui_find}}'s within. With the target window, the window that holds it."},
          "crop" => @frame,
          "full" => %{"type" => "boolean", "description" => "Every level of what is shown: slow on large windows."},
          "app_report" => %{"type" => "boolean", "description" => "Merge the app's own element report."}
        },
        ["target"]
      )

  defp tool_spec("ui_find"),
    do:
      spec(
        "ui_find",
        "Elements matching a role, name, test id or text, or with within alone all that one holds, with handles and frames: the first #{Protocol.find_limit()}, and more: true when others match (narrow with within, test_id or name). An element that has one says its url (where a link goes, the file an image shows), opens_new_tab and placeholder. " <>
          "When nothing matches, elements is empty and none says so, with the names most like the one asked for: that an element is gone is an answer, not a failed call.",
        @locator
      )

  defp tool_spec("ui_click"),
    do:
      spec(
        "ui_click",
        "A real click on a target. changed, when the app can tell, says whether the screen changed after it: false is a likely miss, so look before you click again. " <>
          "page is there when it took the browser's tab to another page: its url, outside_app, the error when it failed to load, loading while it still does. {{tool:ui_open}} with back: true returns from it.",
        %{"target" => @target, "button" => %{"type" => "string", "enum" => ["left", "right"]}, "count" => %{"type" => "integer", "minimum" => 1, "maximum" => 3}},
        ["target"]
      )

  defp tool_spec("ui_type"),
    do: spec("ui_type", "Real typing into a target or the focused element.", %{"target" => @target, "text" => %{"type" => "string"}, "replace" => %{"type" => "boolean"}}, ["text"])

  defp tool_spec("ui_key"),
    do:
      spec(
        "ui_key",
        "A key press with modifiers. key is one character or a key's name in any usual spelling (space, enter, esc, up, page down, f5, shift alone, Android's back), or a chord such as ctrl+a. " <>
          "On a web page it answers focused, the element that has the keyboard focus after it (null: none), so pressing Tab needs no look to see where the focus went.",
        %{"key" => %{"type" => "string"}, "modifiers" => %{"type" => "array", "items" => %{"type" => "string", "enum" => ~w(shift control alt meta)}}},
        [
          "key"
        ]
      )

  defp tool_spec("ui_scroll"),
    do:
      spec(
        "ui_scroll",
        "Scroll at a target, or the page with none, by a distance {x, y} in px, or by lines (a mouse wheel's line steps), answering how far the content moved; " <>
          "to the scroll area's top or bottom edge (to), past every page it loads there, answering at_edge, the scroll area's frame and the first and last texts it shows; " <>
          "or until an element is shown: `target` alone, or `reveal`, its handle.",
        %{
          "target" => @target,
          "by" => %{
            "type" => "object",
            "properties" => %{"x" => %{"type" => "number"}, "y" => %{"type" => "number"}},
            "additionalProperties" => false,
            "description" => "How far, down and right when positive."
          },
          "lines" => %{"type" => "integer", "minimum" => -100, "maximum" => 100},
          "to" => %{"type" => "string", "enum" => ["top", "bottom"]},
          "reveal" => @handle
        }
      )

  defp tool_spec("ui_read"), do: spec("ui_read", "One element's current state.", %{"handle" => @handle}, ["handle"])

  defp tool_spec("ui_wait_for"),
    do:
      spec(
        "ui_wait_for",
        "For something that appears later, after an action: {{tool:ui_open}} has already waited for its page. Wait until an element matching the locator is in a state (visible by default: shown, in view or scrolled out of it, as {{tool:ui_find}} finds it; current: the web page marks it as the current one, as a navigation's link to the open page, which is not selected), or is gone (absent: true): no match is shown, hidden ones count as gone, and one whose name differs only in case or holds the name as whole words does not. Bounded: timeout_ms, at most #{@wait_max_ms}. A locator matching more than #{Protocol.find_limit()} elements, none of the first in the state, is invalid_params: make it more specific. A timeout on a browser says the page it waited on.",
        Map.merge(@locator, %{"state" => @element_state, "absent" => %{"type" => "boolean"}, "timeout_ms" => %{"type" => "integer", "minimum" => 1, "maximum" => @wait_max_ms}})
      )

  defp tool_spec("ui_measure"),
    do:
      spec(
        "ui_measure",
        "The frames of elements, each a {{tool:ui_look}}'s crop as it is, and the space between each one and the next.",
        %{"handles" => %{"type" => "array", "items" => @handle, "minItems" => 1}},
        ["handles"]
      )

  defp tool_spec("ui_drag"),
    do:
      spec(
        "ui_drag",
        "One mouse drag from one target to another: pressed, held for hold_ms, moved in steps pointer moves, released. Answers via (hid: through the OS's input system, as a mouse) and the moves sent.",
        %{"from" => @target, "to" => @target, "hold_ms" => @hold, "steps" => %{"type" => "integer", "minimum" => 1, "maximum" => 100}},
        ["from", "to"]
      )

  defp tool_spec("ui_hover"), do: spec("ui_hover", "Move the pointer over a target and hold it there.", %{"target" => @target, "hold_ms" => @hold}, ["target"])
  defp tool_spec("ui_context_menu"), do: spec("ui_context_menu", "Open a target's context menu and list its items.", %{"target" => @target}, ["target"])

  defp tool_spec("ui_resize"),
    do:
      spec(
        "ui_resize",
        "Set the window's or viewport's size, in px, as frames are; answers the size it took, which the app's own limits and the screen may hold back.",
        %{"width" => %{"type" => "integer", "minimum" => 100, "maximum" => @max_side}, "height" => %{"type" => "integer", "minimum" => 100, "maximum" => @max_side}},
        ["width", "height"]
      )

  defp tool_spec("ui_appearance"),
    do:
      spec(
        "ui_appearance",
        "Switch the system under the app to light or dark (the desktop's setting, the browser's colour scheme, the device's night mode). The app goes on running where it is, and the answer comes once it has drawn the new appearance; an app that does not follow the switch fails by name. An app whose manifest says it keeps its appearance in its page's local storage is switched there, not by the system: the page it is on is loaded again, in both appearances to compare them, so what was done on it is gone, and the answer says so (reloaded). A catalog entry whose address carries its appearance is opened again in the new one, in the same window, and the answer says so (opened_again). A menu that is open keeps its old colours: close it and open it again after the switch. On a browser, reduced_motion asks for reduced motion (true) or none (false), as the system setting does.",
        %{"mode" => %{"type" => "string", "enum" => ["light", "dark"]}, "reduced_motion" => %{"type" => "boolean"}},
        ["mode"]
      )

  defp tool_spec("ui_catalog_list"), do: spec("ui_catalog_list", "The catalog's components and their states.", %{"catalog" => @catalog_argument})

  defp tool_spec("ui_catalog_draw"),
    do:
      spec(
        "ui_catalog_draw",
        "Draw catalog entries with no window, at a width and each in an appearance, both required (there is no default), into pictures: paths relative to the evidence directory. " <>
          "Several at once with `entries`, each answered with its pictures or why it was not drawn; one with `component`, `state` and `appearance`. " <>
          "A component is seen in all its states, in light and in dark, in one call.",
        %{
          "component" => %{"type" => "string"},
          "state" => %{"type" => "string"},
          "entries" => %{
            "type" => "array",
            "minItems" => 1,
            "description" => "The entries to draw, in place of `component`, `state` and `appearance`.",
            "items" => %{
              "type" => "object",
              "required" => ["component", "state", "appearance"],
              "additionalProperties" => false,
              "properties" => %{
                "component" => %{"type" => "string"},
                "state" => %{"type" => "string"},
                "appearance" => %{"type" => "string", "enum" => @appearances}
              }
            }
          },
          "catalog" => @catalog_argument,
          "width" => %{
            "description" => "The window's width a screen is drawn for: the name of a size the product declares, or px.",
            "anyOf" => [%{"type" => "string"}, %{"type" => "integer", "minimum" => 100, "maximum" => @max_side}]
          },
          "appearance" => %{"type" => "string", "enum" => @appearances}
        },
        ["width"]
      )

  defp tool_spec("ui_requests"),
    do:
      spec(
        "ui_requests",
        "The app's network requests to its API that no earlier call returned, oldest first, narrowed by method and path (the URL's path, whole); the ones left out are kept for a later call. At most the last 500 that match, dropped counting the older ones. root: which start's app root (numbered from 1; the last by default).",
        %{"method" => %{"type" => "string"}, "path" => %{"type" => "string"}, "root" => %{"type" => "integer", "minimum" => 1}}
      )

  defp tool_spec("ui_keep_file"),
    do:
      spec(
        "ui_keep_file",
        "Keep a file you wrote in {{evidence_folder}}/ or under $TMPDIR (a command-line transcript, a log, a picture) as the pass's evidence, at most #{div(@kept_file_max_bytes, 1_048_576)} MB. Pictures the ui_ tools take are kept already. Answers the path to name in a step's evidence.",
        %{"path" => %{"type" => "string"}},
        ["path"]
      )

  defp tool_spec("ui_logs"),
    do:
      spec(
        "ui_logs",
        "The app's console and log entries, and the last #{@log_lines} lines each part of its app environment printed, oldest first. The answer is one you can read whole: " <>
          "the errors and warnings first, then the newest entries of each source, with the ones left out counted by level and source (left_out). " <>
          "Narrow it with level, source or text; all: true answers every entry that matches.",
        UiLogs.properties()
      )

  defp tool_spec("ui_relaunch"),
    do:
      spec(
        "ui_relaunch",
        "Quit and start the app again; with follow_update, start the app the app's own update helper asks for after an update or a rollback (waiting up to wait_seconds, 60 by default), answering its version and build.",
        %{"follow_update" => %{"type" => "boolean"}, "wait_seconds" => %{"type" => "integer", "minimum" => 1, "maximum" => 300}}
      )

  defp tool_spec("ui_install"),
    do:
      spec(
        "ui_install",
        "Install one of the product's builds (app.builds), built in the sandbox once per tree. feed: another build, an update feed, served to the installed app's own updater from then on (see {{tool:ui_update_feed}}).",
        %{"build" => %{"type" => "string"}, "feed" => %{"type" => "string"}},
        ["build"]
      )

  defp tool_spec("ui_update_feed"),
    do:
      spec(
        "ui_update_feed",
        "The update feed {{tool:ui_install}} serves: its mode (publish: the update is the latest release; none: the installed release is, so the app is up to date; forbidden: the latest release answers 403, a rate limit), switched when mode is given, its URL and the last 200 requests it answered.",
        %{"mode" => %{"type" => "string", "enum" => ["publish", "none", "forbidden"]}}
      )

  defp tool_spec("ui_menu_bar"), do: spec("ui_menu_bar", "The app's status-bar or menu-bar items.", %{})

  defp tool_spec("ui_write_workspace_file"),
    do:
      spec(
        "ui_write_workspace_file",
        "Write a file in {{evidence_folder}}/ (a fixture, a seed, a file the app opens by its path): its content, or a copy of another workspace file (from).",
        %{
          "path" => %{"type" => "string"},
          "content" => %{"type" => "string"},
          "from" => %{"type" => "string"}
        },
        ["path"]
      )

  defp tool_spec("ui_upload"),
    do:
      spec(
        "ui_upload",
        "Give the app files you wrote in {{evidence_folder}}/: to a file input or the button that opens the file picker, as a person picks them, or dropped onto an element that takes dropped files (target); with no target, into the device's shared Downloads, where the system file picker lists them, so an import step picks them there (they stay until the pass ends). Each a regular file of at most 1 MB; its type comes from its extension.",
        %{
          "target" => Map.put(@target, "description", "The file input, the button that opens the file picker or the drop zone: a handle or a locator."),
          "from" => %{"type" => "array", "minItems" => 1, "maxItems" => @max_upload_files, "items" => %{"type" => "string"}, "description" => "The files' paths."}
        },
        ["from"]
      )

  defp tool_spec("ui_dialog"),
    do:
      spec(
        "ui_dialog",
        "The dialog the page opened (alert, confirm, prompt): read it, or accept it (accept: true, with prompt_text for a prompt) or dismiss it (accept: false). While it is open, every other tool on the page is refused.",
        %{"accept" => %{"type" => "boolean"}, "prompt_text" => %{"type" => "string"}}
      )

  defp tool_spec("ui_select"),
    do:
      spec(
        "ui_select",
        "Choose options in a select, each by its value or its label.",
        %{
          "target" => %{"type" => "object", "description" => "{handle}: the select.", "properties" => %{"handle" => @handle}},
          "values" => %{"type" => "array", "minItems" => 1, "items" => %{"type" => "string"}}
        },
        ["target", "values"]
      )

  defp tool_spec("ui_tabs"),
    do:
      spec(
        "ui_tabs",
        "The browser's tabs (action list, the default); select or close the tab at index (close without index closes the current one), or open a new tab on url. The other tools act on the current tab.",
        %{"action" => %{"type" => "string", "enum" => ["list", "select", "new", "close"]}, "index" => %{"type" => "integer", "minimum" => 0}, "url" => %{"type" => "string"}}
      )

  defp tool_spec("ui_device"),
    do:
      spec("ui_device", "Rotation and font scale on a mobile device; light or dark is {{tool:ui_appearance}}.", %{
        "rotation" => %{"type" => "string", "enum" => ["portrait", "landscape"]},
        "font_scale" => %{"type" => "number", "minimum" => 0.5, "maximum" => 3}
      })

  defp tool_spec("ui_sample"),
    do: spec("ui_sample", "A CPU and hang sample of the app's process, written as a report.", %{"seconds" => %{"type" => "integer", "minimum" => 1, "maximum" => 60}}, ["seconds"])

  defp spec(name, description, properties, required \\ []) do
    properties = if name in ["ui_open" | @acting_tools], do: Map.merge(properties, %{"look" => @look_after, "crop" => @frame}), else: properties
    schema = %{"type" => "object", "properties" => properties, "additionalProperties" => false}
    %{"name" => name, "description" => description, "inputSchema" => if(required == [], do: schema, else: Map.put(schema, "required", required))}
  end
end
