defmodule SymphonyElixir.Runner.CodingUiTest do
  # A coding run's look at its web app, end to end in the runner: the app is built from the workspace
  # as it is (its `prepare` copies the page into a folder git ignores) and served by a real server; the
  # adapter reads the page the server answers. An edit the agent did not commit is what the next open
  # shows, because the app was built and started again.
  use ExUnit.Case, async: true

  alias SymphonyElixir.AgentTools.WorkspaceState
  alias SymphonyElixir.RepoManifest
  alias SymphonyElixir.RepoManifest.Product
  alias SymphonyElixir.RepoManifest.Product.{App, Ui}
  alias SymphonyElixir.Runner.UiSessions
  alias SymphonyElixir.UiDriver.{FakeAdapter, Session}
  alias SymphonyElixir.UiDriver.FakeAdapter.FixtureApp

  @window %{"window" => %{"width" => 1280, "height" => 800}}

  setup do
    root = Path.join(System.tmp_dir!(), "coding-ui-#{System.unique_integer([:positive])}")
    workspace = Path.join(root, "workspace")
    File.mkdir_p!(Path.join(workspace, "src"))
    on_exit(fn -> File.rm_rf(root) end)

    File.write!(Path.join(workspace, ".gitignore"), "out/\n")
    File.write!(Path.join(workspace, "src/index.html"), "<h1>first page</h1>\n")
    git!(workspace, ["init", "-q"])
    git!(workspace, ["add", "-A"])
    git!(workspace, ["commit", "-qm", "page"])

    %{root: root, workspace: workspace, evidence: Path.join(root, "coding-evidence")}
  end

  defp git!(folder, args), do: {_out, 0} = System.cmd("git", ["-c", "user.name=t", "-c", "user.email=t@example.com" | args], cd: folder, stderr_to_stdout: true)

  defp free_port do
    {:ok, socket} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
    {:ok, port} = :inet.port(socket)
    :gen_tcp.close(socket)
    port
  end

  # A web product whose prepare builds out/ from src/ (and counts its runs) and whose start serves out/.
  defp web_app(context, port) do
    out = Path.join(context.workspace, "out")
    prepare = "mkdir -p out && cp src/index.html out/index.html && echo built >> #{context.root}/prepares"

    serve =
      ~s|exec elixir -e ':inets.start(); {:ok, _} = :inets.start(:httpd, port: #{port}, server_name: ~c"page", server_root: ~c"#{out}", document_root: ~c"#{out}", bind_address: {127, 0, 0, 1}); Process.sleep(:infinity)'|

    app = %App{prepare: [%{"run" => prepare, "source" => "package.json"}], start: %{"run" => serve, "source" => "package.json"}, foreground: true, ready: "http://127.0.0.1:#{port}/index.html"}
    %Product{name: "Web", kind: :frontend, platform: :web, app: app, ui: %Ui{target: %{base_url: "http://127.0.0.1:#{port}"}}}
  end

  # The fixture app's adapter, but its look reads the page the app's server answers at the route opened.
  defp page_reading_adapter(evidence) do
    FakeAdapter.start(
      fn
        "start", %{"target" => %{"base_url" => base_url}} = params, state ->
          {reply, state} = FixtureApp.handle("start", params, state)
          {reply, Map.merge(state, %{base_url: base_url, route: "/"})}

        "open", %{"location" => route}, state ->
          {{:result, %{}}, %{state | route: route}}

        "look", params, state ->
          {{:result, %{"tree" => tree} = look}, state} = FixtureApp.handle("look", params, state)
          page = Req.get!(state.base_url <> state.route, retry: false).body
          {{:result, %{look | "tree" => Map.put(tree, "name", String.trim(page))}}, state}

        method, params, state ->
          FixtureApp.handle(method, params, state)
      end,
      FixtureApp.initial_state(evidence_directory: evidence)
    )
  end

  defp call!(pass, name, arguments) do
    %{"output" => output} = UiSessions.call_tool(pass, name, arguments)
    Jason.decode!(output)
  end

  defp served?(port), do: match?({:ok, _socket}, :gen_tcp.connect({127, 0, 0, 1}, port, [], 500))

  test "the agent opens its app, looks, edits a page without committing, opens it again and sees the edit; the end stops it all", context do
    port = free_port()
    fake = page_reading_adapter(context.evidence)

    open_session = fn _product ->
      {:ok, session} = Session.open(fake.connect)
      {:ok, %{session: session, adapter: "web-playwright", capabilities: Session.hello(session).capabilities}}
    end

    {:ok, pass} =
      UiSessions.start_link(
        manifest: %RepoManifest{version: 6, products: [web_app(context, port)]},
        subjects: ["Web"],
        workspace: context.workspace,
        evidence_directory: context.evidence,
        open_session: open_session,
        head_tree: &WorkspaceState.tree/1,
        rebuild_on_change: true,
        verdict: false,
        start_services: fn _manifest, _product -> {:ok, %{}} end,
        app_options: [records_dir: Path.join(context.root, "records"), added_runtimes: %{}, ready_timeout_ms: 60_000]
      )

    assert %{"state" => "running"} = call!(pass, "ui_start_app", @window)
    assert %{} = call!(pass, "ui_open", %{"route" => "/index.html"})
    assert %{"picture" => picture, "tree" => %{"name" => "<h1>first page</h1>"}} = call!(pass, "ui_look", %{"target" => "window"})
    assert File.exists?(Path.join(context.evidence, picture))

    File.write!(Path.join(context.workspace, "src/index.html"), "<h1>second page</h1>\n")
    assert %{"rebuilt" => _why} = call!(pass, "ui_open", %{"route" => "/index.html"})
    assert %{"tree" => %{"name" => "<h1>second page</h1>"}} = call!(pass, "ui_look", %{"target" => "window"})
    assert context.root |> Path.join("prepares") |> File.read!() |> String.split("\n", trim: true) == ["built", "built"]

    assert served?(port)
    assert %{app_started: true, verdict: nil} = UiSessions.close(pass)
    refute served?(port)
  end
end
