defmodule SymphonyElixir.Runner.QaSteps do
  @moduledoc """
  A stepped QA pass on a host: the runner walks Symphony's QA steps (`SymphonyElixir.QaAgent.Steps`)
  for the pass the run spec carries (`qa.stepped`, `SymphonyElixir.RemoteRuns.SteppedQa`), as
  Symphony walks them on the Mac, with what the sandbox has in place of the Mac's:

    * the app is driven by the runner's `ui_*` tools (the walk's `SymphonyElixir.Runner.UiSessions`),
      which the steps' own host tools are answered with (`SymphonyElixir.Runner.QaStepDriver`): a
      step that needs the app restarted in other settings restarts it with `ui_stop_app` and
      `ui_start_app`, and the Gallery's comparison draws the base's catalog in a second pass of
      sessions on a checkout of the base;
    * where the pass stands, its pictures and the text Symphony computed for its prompts are the
      runner's (`SymphonyElixir.QaAgent.PassServices.Remote`), and its steps' notes and questions go
      through the runner's reports (`SymphonyElixir.PhaseSteps.RemoteSink`);
    * each agent turn is a session of the walk's harness, with the run's tools (`Mcp.session_options/3`), its
      prompt opened with the Conductor's guidance that came since the last one (`Walk.waiting_guidance/1`);
      the review's `qa_verdict` is the pass's verdict.

  The pass's end rides on `run.finished` (`qa.stepped`, `SteppedQa.result/1`), which Symphony
  reads as it reads a pass it walked itself.
  """

  alias SymphonyElixir.FailureCause
  alias SymphonyElixir.PhaseSteps.RemoteSink
  alias SymphonyElixir.QaAgent.{PassServices, Selection, StepPrompts, Steps}
  alias SymphonyElixir.RemoteRuns.{QaProducts, SteppedQa}
  alias SymphonyElixir.RepoManifest
  alias SymphonyElixir.RepoManifest.{LaunchSettings, Places, Product, Reach, WindowSizes}
  alias SymphonyElixir.Runner.{GalleryBasePictures, Mcp, Prepare, QaEvidence, QaStepDriver, QaTarget}
  alias SymphonyElixir.Runner.{UiSessions, UiTools, Walk}
  alias SymphonyElixir.TicketFiles
  alias SymphonyElixir.TicketPlan.Opening

  @step_id "qa"
  @base_suffix ".qa-base"

  @doc """
  Walks the stepped pass of the walk's `context` (a QA run's, with its UI sessions) and tells the
  walk how it ended (`{Walk, :stepped_qa, report}`). A pass that ended with a verdict hands off;
  one that could not end, a spec whose pass cannot be read, or a manifest that leaves the pass's
  product open (`pass_product/2`), fails the run.
  """
  @spec walk(map()) :: Walk.result()
  def walk(context) do
    with {:ok, pass} <- SteppedQa.read_pass(get_in(context.spec, ["qa", "stepped"])),
         pass = name_ticket_files(pass, context),
         {:ok, product} <- pass_product(context.manifest, passes(context.spec)) do
      driven = driven_product(context.manifest, product)
      beside = catalog_apps(context.manifest, product)
      apps = %{pages: pages(context.manifest, product), app: driven_app(driven), catalog_apps: beside}
      pass = %{pass | job: pass.job |> Map.merge(apps) |> QaTarget.read(driven)}
      tmp_dir = Path.join(System.tmp_dir!(), "symphony-qa-steps-#{context.run_id}")
      :ok = File.mkdir_p(tmp_dir)
      {:ok, driver} = QaStepDriver.start_link(driver_options(context, pass.job, product))
      steps_options = steps_options(context, pass, driver, tmp_dir)

      result = Steps.run(__MODULE__.HostAgent, pass.job, context.workspace, Mcp.harness_settings(context.spec), pass.steps, steps_options)
      send(context.walker, {Walk, :stepped_qa, SteppedQa.result(result)})
      ended(result)
    else
      {:error, reason} -> {:failed, @step_id, reason}
    end
  end

  @doc "The pages the app opens on: the `page` values `product` (a product's name) declares as a launch setting; none for no product."
  @spec pages(RepoManifest.t(), String.t() | nil) :: [String.t()]
  def pages(%RepoManifest{products: products}, product) do
    Enum.find_value(products, [], &(&1.ui && &1.name == product && LaunchSettings.values(&1, "page")))
  end

  @doc """
  What the pass's prompts say of the app it drives: its product, its platform, the adapter that drives
  it, its places, whether a catalog shows its components, the launch settings it declares, and what its
  window's size may be and which it opens at when none is named (`window_sizes`, nil for an app with no window of its own); nil for no app.
  """
  @spec driven_app(Product.t() | nil) ::
          %{
            product: String.t(),
            platform: atom(),
            adapter: String.t(),
            places: map(),
            catalog?: boolean(),
            launch_settings: LaunchSettings.declared(),
            window_sizes: String.t() | nil
          }
          | nil
  def driven_app(%Product{ui: %Product.Ui{}} = product) do
    %{
      product: product.name,
      platform: product.platform,
      adapter: QaProducts.adapter_name(product),
      places: Places.declared(product),
      catalog?: product.catalogs != [],
      launch_settings: LaunchSettings.settings(product),
      window_sizes: if(WindowSizes.window?(product), do: String.trim("#{WindowSizes.choices(product)} #{WindowSizes.describe_opening(product)}"))
    }
  end

  def driven_app(_no_app), do: nil

  @doc "The catalogs of `product` an `app` of their own serves (`UiTools.served_catalogs/2`), each as `driven_app/1` says it: a step about one as a page is walked in it."
  @spec catalog_apps(RepoManifest.t(), String.t() | nil) :: [map()]
  def catalog_apps(manifest, product), do: manifest |> UiTools.served_catalogs(product) |> Enum.map(&driven_app/1)

  @doc """
  The product a stepped pass on `manifest` drives: the client the change reaches that the pass's
  run spec names (`qa.passes`, `SymphonyElixir.RepoManifest.Reach`), on its platform. A pass that
  names none (one a label asked for on a change that reaches no client, or a spec written before
  passes) drives the manifest's one product with a UI that is no catalog, nil when there is none,
  and with several refuses rather than take the first in manifest order. A pass reaching several
  clients with a UI is refused, naming them: Symphony sends one pass per client and platform
  (`SymphonyElixir.QaVerification`), so one pass never carries several.
  """
  @spec pass_product(RepoManifest.t(), [Reach.qa_pass()]) :: {:ok, String.t() | nil} | {:error, String.t()}
  def pass_product(%RepoManifest{} = manifest, passes) do
    case Enum.filter(passes, & &1.platform) do
      [] ->
        sole_product(manifest)

      [pass] ->
        {:ok, pass.part}

      several ->
        {:error,
         "The change reaches #{length(several)} clients a QA pass drives (#{Enum.map_join(several, ", ", &Selection.pass_name/1)}), " <>
           "and one stepped pass drives one, so Symphony will not pick one by its order."}
    end
  end

  defp sole_product(%RepoManifest{products: products}) do
    case Enum.filter(products, &(&1.ui && &1.kind != :catalog)) do
      [] ->
        {:ok, nil}

      [product] ->
        {:ok, product.name}

      several ->
        {:error,
         "The repository's manifest has #{length(several)} apps a QA pass can drive (#{Enum.map_join(several, ", ", & &1.name)}), " <>
           "and nothing names the one this pass drives, so Symphony will not pick one by its order."}
    end
  end

  @doc """
  The QA passes a QA run's `spec` carries (`qa.passes`): each client the change reaches, the
  platform it is driven on and the catalogs that show it there. None for a spec that names none.
  """
  @spec passes(map()) :: [Reach.qa_pass()]
  def passes(spec) do
    for %{"part" => part} = pass <- List.wrap(get_in(spec, ["qa", "passes"])) do
      %{part: part, platform: platform(pass["platform"]), catalogs: List.wrap(pass["catalogs"])}
    end
  end

  @platforms Map.new(~w(web ios android macos windows linux)a, &{Atom.to_string(&1), &1})
  defp platform(name), do: Map.get(@platforms, name)

  @doc "The names of the products `passes` drive: the clients the change reaches."
  @spec subjects([Reach.qa_pass()]) :: [String.t()]
  def subjects(passes), do: passes |> Enum.map(& &1.part) |> Enum.uniq()

  @doc """
  `manifest` with each product a pass drives as it is driven on the pass's platform
  (`SymphonyElixir.RepoManifest.Product.get_on_platform/2`): its `ui` there.
  """
  @spec drive_on_pass_platforms(RepoManifest.t(), [Reach.qa_pass()]) :: RepoManifest.t()
  def drive_on_pass_platforms(%RepoManifest{products: products} = manifest, passes) do
    platforms = for %{part: part, platform: platform} <- passes, platform, into: %{}, do: {part, platform}
    %{manifest | products: Enum.map(products, &Product.get_on_platform(&1, Map.get(platforms, &1.name)))}
  end

  defp ended({:ok, _run}), do: {:done, :handed_off}
  defp ended({:error, reason, _tokens}), do: {:failed, @step_id, "The QA pass could not end: #{FailureCause.describe(reason)}"}

  @doc "The product `name` as `manifest` holds it; nil for a pass that drives none."
  @spec driven_product(RepoManifest.t(), String.t() | nil) :: Product.t() | nil
  def driven_product(%RepoManifest{products: products}, name), do: Enum.find(products, &(&1.name == name))

  @doc """
  The options of the pass's driver (`QaStepDriver.start_link/1`) in the walk's `context` for `job`:
  its UI sessions, the product it drives (`product`, `pass_product/2` of the walk's manifest and passes), the
  job's target (`qa_target`, `SymphonyElixir.Runner.QaTarget.read/2`) and what it leaves to the app, the windows its catalog is drawn at (`gallery_windows`, of the same read),
  the appearances its catalog is drawn in (those its playbook has the design judged in, else the target's, else every one it declares), and the base's own pass of sessions for the Gallery's comparison
  (`open_base`, on the base's manifest it is given, once the base's checkout has its dependencies: `{:error,
  {:not_prepared, part, output}}` when it cannot have them), whose pictures are compared and are no evidence of the pass,
  and the store they are read from when a pass drew them before (`base_store`, `SymphonyElixir.Runner.GalleryBasePictures.store/1`),
  with the commit an earlier pass's design check judged (`judged_head`, of the job's `approved`),
  where the change's are kept too when the manifest the run goes by (`run_manifest`) is its commit's own.
  """
  @spec driver_options(map(), map(), String.t() | nil) :: keyword()
  def driver_options(context, job, product) do
    driven = driven_product(context.manifest, product)
    %{window: window, appearance: appearance} = target = job.qa_target

    [
      ui_sessions: context.ui_sessions,
      product: product,
      launch_settings: opening_of(driven, target).launch_settings,
      target: window && {window.width, window.height},
      gallery_windows: job.gallery_windows,
      appearance: appearance,
      left_to_app: opening_of(driven, target).left_to_app,
      places_reached: &places_reached(context.manifest, driven, &1, &2),
      catalog_needs_no_app?: UiTools.catalog_needs_no_app?(context.manifest, product),
      catalog_apps: Map.new(UiTools.served_catalogs(context.manifest, product), &{&1.name, opening_of(&1, target)}),
      catalog_draw_args: if(driven, do: Enum.flat_map(driven.catalogs, & &1.draw_args), else: []),
      catalog_appearances: with([] <- StepPrompts.design_appearances(job), do: catalog_appearances(appearance, driven)),
      workspace: context.workspace,
      base_branch: context.base_branch,
      open_base: &open_base(context, &1, &2),
      close_base: &close_base(context, &1),
      base_store: GalleryBasePictures.store(context),
      judged_head: get_in(job, [:approved, :design, :head]),
      run_manifest: context.spec["manifest"],
      agent_socket: context[:agent_socket]
    ]
  end

  # The launch settings `product` declares, by name, and what `target` leaves to it.
  defp opening_of(product, target) do
    %{launch_settings: if(product, do: product |> LaunchSettings.settings() |> Map.keys(), else: []), left_to_app: Opening.left_to_app(target, product)}
  end

  defp places_reached(_manifest, nil, _changed_files, _base), do: []

  defp places_reached(manifest, driven, changed_files, base),
    do: Places.reached(manifest, driven, base_places(base, driven), changed_files)

  defp base_places(%RepoManifest{products: products}, driven) do
    if product = driven_product_in(products, driven), do: Places.declared(product), else: %{}
  end

  defp base_places(_none, _driven), do: nil

  defp driven_product_in(products, %Product{name: name, platform: platform}) do
    with %Product{} = product <- Enum.find(products, &(&1.name == name)), do: Product.get_on_platform(product, platform)
  end

  # A catalog is drawn in an appearance its call names: every one the app declares when no check names
  # one, and both when the app declares none.
  defp catalog_appearances(nil, %Product{} = product), do: with([] <- LaunchSettings.values(product, "appearance"), do: ~w(dark light))
  defp catalog_appearances(appearance, _product), do: List.wrap(appearance)

  # The base's pass, on the base's own manifest, its products on the pass's platforms (on the change's manifest,
  # for a pass with no product). The checkout is a fresh one: it gets its dependencies as the change's did when the
  # run was prepared, from the base's own toolchain, before anything of it is built.
  defp open_base(context, checkout, manifest) do
    toolchain = base_toolchain(context, manifest)

    case Prepare.prepare_checkout(toolchain, checkout, Map.get(context, :prepare_options, [])) do
      :ok -> start_base_sessions(context, checkout, manifest, toolchain)
      {:error, part, output} -> {:error, {:not_prepared, part, output}}
    end
  end

  defp base_toolchain(context, %RepoManifest{} = manifest), do: manifest |> RepoManifest.for_platform(context.host) |> Map.fetch!(:toolchains) |> List.first()
  defp base_toolchain(context, _none), do: Prepare.toolchain(context.spec["manifest"])

  defp start_base_sessions(context, checkout, manifest, toolchain) do
    folder = base_evidence_folder(context)
    :ok = QaEvidence.clear(folder)

    [
      # The walker closes these too when the pass is ended before its driver did.
      owner: context.walker,
      announce: &send(context.walker, {Walk, :base_sessions, &1}),
      manifest: if(manifest, do: drive_on_pass_platforms(manifest, passes(context.spec)), else: context.manifest),
      host: context.host,
      workspace: checkout,
      evidence_directory: folder,
      adapters: List.wrap(context.spec["adapters"]),
      secrets: Mcp.secret_reader(context.spec),
      toolchain: toolchain,
      start_services: context[:start_app_services],
      heavy_asker: context[:heavy_asker]
    ]
    |> Keyword.merge(base_pass(context))
    |> UiSessions.start()
  end

  # Symphony wrote the pass's words before the folder of the ticket's files was known.
  defp name_ticket_files(%{job: %{prompt_parts: parts}} = pass, context),
    do: put_in(pass.job.prompt_parts, Map.new(parts, fn {name, text} -> {name, TicketFiles.fill_marker(text, context.ticket_files_folder)} end))

  defp close_base(context, base_sessions) do
    result = UiSessions.close(base_sessions, base_pass(context))
    remove_base_evidence(context)
    send(context.walker, {Walk, :base_sessions, nil})
    result
  end

  @doc "Removes the folder of the base's pictures, which nothing keeps once the base's sessions are closed, whoever closed them."
  @spec remove_base_evidence(map()) :: :ok
  def remove_base_evidence(context), do: context |> base_evidence_folder() |> QaEvidence.remove()

  # The base's pictures are compared, never the pass's evidence, so they have a folder of their own.
  defp base_evidence_folder(context), do: context.evidence_folder <> @base_suffix

  @doc false
  # What the base's sessions are started and closed with. Only what its host could not do or check is the ticket's: an
  # app of the base left running holds the desktop the change's app needs next.
  @spec base_pass(map()) :: keyword()
  def base_pass(context) do
    Keyword.take(Map.get(context, :ui_sessions_options, []), [:end_pass, :close_waits_ms]) ++
      [
        agent_socket: context.agent_socket,
        pass_id: context.run_id <> @base_suffix,
        keep_evidence: fn evidence -> RemoteSink.keep_ui_evidence(context, Enum.filter(evidence, &(&1.kind in [:fault, :note]))) end
      ]
  end

  defp steps_options(context, pass, driver, tmp_dir) do
    [
      qa_tmp_dir: tmp_dir,
      qa_evidence_folder: context.evidence_folder,
      qa_harness: Mcp.agent_harness(context.spec),
      qa_host: context.host,
      qa_driver: driver,
      qa_driver_module: QaStepDriver,
      qa_parent: pass.parent,
      qa_tools: UiTools.tool_names(),
      qa_pass_services: PassServices.Remote,
      qa_step_sink: RemoteSink,
      qa_step_context:
        context
        |> Map.take([:ticket_context, :report_buffer, :run_api, :answers])
        |> Map.put(:pass_file, Prepare.beside_workspace(context.workspace, "qa-pass-#{context.issue_id}.term")),
      qa_session_options: [host_walk: context]
    ]
  end

  defmodule HostAgent do
    @moduledoc """
    The QA agent of a stepped pass on a host (`SymphonyElixir.Runner.QaSteps`): each session is one
    of the walk's harness (`host_walk`, the walk's context, in the session options), with the run's
    tools for the step (`step_id`), and the pass's temp folder and settings. The review's turn hands
    its `qa_verdict` to the pass (`qa_verdict_sink`); another turn's is dropped.
    """

    alias SymphonyElixir.PromptBuilder
    alias SymphonyElixir.Runner.{Mcp, UiSessions, Walk}

    @doc "Starts a session of the walk's harness in `worktree` for the step `opts` names."
    @spec start_session(Path.t(), keyword()) :: {:ok, map()} | {:error, term()}
    def start_session(worktree, opts) do
      context = Keyword.fetch!(opts, :host_walk)

      run_options =
        Mcp.session_options(context.spec, Keyword.fetch!(opts, :step_id),
          run_api: context.run_api,
          report_buffer: context.report_buffer,
          ui_sessions: context.ui_sessions,
          agent_socket: context.agent_socket,
          workspace: context.workspace,
          evidence_folder: context.evidence_folder,
          run_services: Keyword.put(context.run_services, :on_asked, context.services_asked),
          take_guidance: fn -> Walk.waiting_guidance(context) end
        )

      session_options =
        run_options
        |> Keyword.merge(Keyword.take(opts, [:agent_tmp_dir, :run_profile]))
        |> Keyword.update(:extra_env, Keyword.get(opts, :extra_env, %{}), &Map.merge(&1, Keyword.get(opts, :extra_env, %{})))
        |> Keyword.merge(context.session_options)

      with {:ok, session} <- context.harness.start_session(worktree, session_options) do
        sink = opts[:qa_verdict_sink]
        {:ok, %{session: session, context: context, settings: session_options[:settings], verdict_sink: sink}}
      end
    end

    @doc "Runs one turn of `prompt` in `session`; what it streams goes to the pass and the run's reports."
    @spec run_turn(map(), String.t(), map(), keyword()) :: {:ok, map()} | {:error, term()}
    def run_turn(%{session: session, context: context} = host_session, prompt, issue, opts) do
      on_message = Keyword.get(opts, :on_message, fn _message -> :ok end)

      turn_options = [
        on_message: fn message ->
          :ok = Walk.report_agent_message(message, context)
          on_message.(message)
        end,
        resume_session_id: opts[:resume_session_id],
        run_id: context.run_id,
        settings: host_session.settings
      ]

      # What the Conductor said since the pass's last turn opens this one, as it opens a coding run's.
      prompt = PromptBuilder.open_message(prompt, Walk.waiting_guidance(context))
      result = context.harness.run_turn(session, prompt, issue, turn_options)
      hand_verdict(UiSessions.take_verdict(context.ui_sessions), host_session.verdict_sink)
      with {:error, reason} <- result, do: tell_usage_limit(reason, context)
    end

    @doc "Stops `session`."
    @spec stop_session(map()) :: :ok
    def stop_session(%{session: session, context: context}) do
      context.harness.stop_session(session)
      :ok
    end

    defp hand_verdict(%{} = verdict, sink) when is_pid(sink), do: send(sink, {:qa_verdict, verdict})
    defp hand_verdict(_verdict, _sink), do: :ok

    defp tell_usage_limit(reason, context) do
      :ok = Walk.tell_usage_limit(reason, context)
      {:error, reason}
    end
  end
end
