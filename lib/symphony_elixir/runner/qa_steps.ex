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
    * each agent turn is a session of the walk's harness, with the run's tools (`Mcp.session_options/3`);
      the review's `qa_verdict` is the pass's verdict.

  The pass's end rides on `run.finished` (`qa.stepped`, `SteppedQa.result/1`), which Symphony
  reads as it reads a pass it walked itself.
  """

  alias SymphonyElixir.PhaseSteps.RemoteSink
  alias SymphonyElixir.{PlaybookSettings, RepoManifest}
  alias SymphonyElixir.QaAgent.{PassServices, Steps}
  alias SymphonyElixir.RemoteRuns.SteppedQa
  alias SymphonyElixir.RepoManifest.LaunchSettings
  alias SymphonyElixir.Runner.{Mcp, Prepare, QaStepDriver, UiSessions, UiTools, Walk}

  @step_id "qa"
  @base_suffix ".qa-base"

  @doc """
  Walks the stepped pass of the walk's `context` (a QA run's, with its UI sessions) and tells the
  walk how it ended (`{Walk, :stepped_qa, report}`). A pass that ended with a verdict hands off;
  one that could not end, a spec whose pass cannot be read, or a manifest that leaves the pass's
  product open (`pass_product/1`), fails the run.
  """
  @spec walk(map()) :: Walk.result()
  def walk(context) do
    with {:ok, pass} <- SteppedQa.read_pass(get_in(context.spec, ["qa", "stepped"])),
         {:ok, product} <- pass_product(context.manifest) do
      pass = put_in(pass.job[:pages], pages(context.manifest, product))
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
  The product a stepped pass on `manifest` drives: the one product with a UI that is no catalog (a
  catalog is never a pass's subject: it is reached through the app that shows its components), nil
  when there is none. With more than one such product and nothing naming the pass's, the pass is
  refused rather than given the first in manifest order.
  """
  @spec pass_product(RepoManifest.t()) :: {:ok, String.t() | nil} | {:error, String.t()}
  def pass_product(%RepoManifest{products: products}) do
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

  defp ended({:ok, _run}), do: {:done, :handed_off}
  defp ended({:error, reason, _tokens}), do: {:failed, @step_id, "The QA pass could not end: #{inspect(reason, limit: 20)}"}

  @doc """
  The options of the pass's driver (`QaStepDriver.start_link/1`) in the walk's `context` for `job`:
  its UI sessions, the product it drives (`product`, `pass_product/1` of the walk's manifest), the QA target
  of the job's playbook, and the base's own pass of sessions for the Gallery's comparison
  (`open_base`), whose pictures are compared, not kept.
  """
  @spec driver_options(map(), map(), String.t() | nil) :: keyword()
  def driver_options(context, job, product) do
    playbook = Enum.find(job.playbooks, %{}, &(Map.get(&1, :kind) not in [nil, "cli"]))

    [
      ui_sessions: context.ui_sessions,
      product: product,
      target: PlaybookSettings.window_size(playbook),
      appearance: PlaybookSettings.appearance(playbook),
      workspace: context.workspace,
      base_branch: context.base_branch,
      open_base: &open_base(context, &1)
    ]
  end

  defp open_base(context, checkout) do
    UiSessions.start_link(
      manifest: context.manifest,
      workspace: checkout,
      evidence_directory: Path.join(System.tmp_dir!(), "symphony-ui-evidence-#{context.run_id}#{@base_suffix}"),
      adapters: List.wrap(context.spec["adapters"]),
      secrets: Mcp.secret_reader(context.spec),
      toolchain: Prepare.toolchain(context.spec["manifest"]),
      agent_socket: context.agent_socket,
      pass_id: context.run_id <> @base_suffix
    )
  end

  defp steps_options(context, pass, driver, tmp_dir) do
    [
      qa_tmp_dir: tmp_dir,
      qa_driver: driver,
      qa_driver_module: QaStepDriver,
      qa_parent: pass.parent,
      qa_tools: UiTools.tool_names(),
      qa_pass_services: PassServices.Remote,
      qa_step_sink: RemoteSink,
      qa_step_context:
        context
        |> Map.take([:ticket_context, :report_buffer, :run_api, :answers])
        |> Map.put(:pass_file, Path.join(Path.dirname(context.workspace), "qa-pass-#{context.issue_id}.term")),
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
          run_services: Keyword.put(context.run_services, :on_asked, context.services_asked)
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
