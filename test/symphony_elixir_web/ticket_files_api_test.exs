defmodule SymphonyElixirWeb.TicketFilesApiTest do
  # An integration test: a file goes from the person's request to the folder a run's agent reads, through
  # the control API, the ticket's record, the run's spec, the Run API and the runner.
  use SymphonyElixir.TestSupport

  import ExUnit.CaptureLog
  import Phoenix.ConnTest, only: [build_conn: 0, get: 2, post: 3, put: 3, json_response: 2]
  import Plug.Conn, only: [put_req_header: 3]

  alias SymphonyElixir.Artifacts.Store
  alias SymphonyElixir.{ControlToken, RepoManifest, TicketCreation, TicketEvents, TicketFiles}
  alias SymphonyElixir.RemoteRuns.{RunSpec, RunToken}
  alias SymphonyElixir.Runner.{ReportBuffer, RunApiClient}
  alias SymphonyElixir.Runner.TicketFiles, as: SandboxFiles
  alias SymphonyElixir.TicketFiles.Uploads

  @endpoint SymphonyElixirWeb.Endpoint

  defmodule IdleOrchestrator do
    use GenServer
    def start_link(name), do: GenServer.start_link(__MODULE__, nil, name: name)
    @impl true
    def init(nil), do: {:ok, nil}
    @impl true
    def handle_call(_message, _from, state), do: {:reply, %{running: [], retrying: [], rate_limits: nil}, state}
  end

  # The store, read the moment the ticket is written, as a dispatch cycle that came then would.
  defmodule StoreReadAtOnce do
    def create_ticket(repo_key, identity, build, opts) do
      {:ok, record} = RunStore.create_ticket(repo_key, identity, build, opts)
      send(self(), {:files_at_once, record.issue_id |> TicketFiles.for_run() |> Enum.map(& &1.name)})
      {:ok, record}
    end
  end

  # The test adapter, but its body is cut off: Bandit answers a read that timed out so.
  defmodule CutOffBody do
    def read_req_body(_state, _opts), do: {:error, :timeout}
    defdelegate send_resp(state, status, headers, body), to: Plug.Adapters.Test.Conn
  end

  setup do
    :ok = RunStore.clear()
    root = Path.join(System.tmp_dir!(), "ticket-files-api-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    Application.put_env(:symphony_elixir, :ticket_file_uploads_root, Path.join(root, "uploads"))

    on_exit(fn ->
      Application.delete_env(:symphony_elixir, :ticket_file_uploads_root)
      System.cmd("chmod", ["-R", "u+w", root])
      File.rm_rf!(root)
    end)

    orchestrator = Module.concat(__MODULE__, "Orchestrator#{System.unique_integer([:positive])}")
    start_supervised!(%{id: IdleOrchestrator, start: {IdleOrchestrator, :start_link, [orchestrator]}})
    secret = String.duplicate("s", 64)
    overrides = [server: false, secret_key_base: secret, orchestrator: orchestrator, snapshot_timeout_ms: 1_000]
    settings = Application.get_env(:symphony_elixir, @endpoint, [])
    Application.put_env(:symphony_elixir, @endpoint, Keyword.merge(settings, overrides))
    start_supervised!({@endpoint, []})
    %{root: root, repo_key: Config.repo_key!()}
  end

  defp sha256(bytes), do: :sha256 |> :crypto.hash(bytes) |> Base.encode16(case: :lower)

  defp control_token do
    with :unresolved <- :persistent_term.get(SymphonyElixirWeb.Plugs.BearerToken, :unresolved), do: ControlToken.current()
  end

  defp authorized, do: build_conn() |> put_req_header("authorization", "Bearer " <> control_token())

  defp send_file(bytes, sha256 \\ nil) do
    authorized() |> put_req_header("content-type", "application/octet-stream") |> put("/api/v1/control/files/#{sha256 || sha256(bytes)}", bytes)
  end

  defp attachment(name, about, files) do
    for {_path, bytes} <- files, do: assert(%{"bytes" => _bytes} = bytes |> send_file() |> json_response(200))
    %{name: name, about: about, files: for({path, bytes} <- files, do: %{path: path, sha256: sha256(bytes)})}
  end

  defp create(body) do
    authorized()
    |> Plug.Conn.assign(:ticket_creation, linear: :later)
    |> put_req_header("content-type", "application/json")
    |> post("/api/v1/control/tickets", Jason.encode!(Map.merge(%{title: "Build the design", ask: "Build it.", priority: "urgent"}, body)))
  end

  defp message(repo_key, identifier, body) do
    authorized()
    |> Plug.Conn.assign(:conductor_message, start: fn _task -> :ok end)
    |> put_req_header("content-type", "application/json")
    |> post("/api/v1/control/message", Jason.encode!(Map.merge(%{repo_key: repo_key, issue_identifier: identifier}, body)))
  end

  # A run of the ticket as Symphony dispatches it and its runner sets it up: the spec is kept, read back as
  # JSON, and its files fetched through the Run API with the run's own token.
  defp run_in_sandbox(run_id, ticket, folder) do
    {:ok, manifest} = ".symphony/manifest.yml" |> Path.expand(File.cwd!()) |> File.read!() |> RepoManifest.parse()

    spec =
      RunSpec.build(ticket, :implementation, manifest,
        run_id: run_id,
        git_url: "https://symphony.test/git",
        base_commit: String.duplicate("a", 40),
        branch: "auto/#{ticket.identifier}",
        base_branch: "main",
        limits: %{cpus: 1, memory_mb: 1024},
        image: nil,
        runner_tree: "tree"
      )

    encoded = RunSpec.encode(spec)
    run = %{repo_key: ticket.repo_key, run_id: run_id, issue_id: ticket.issue_id, started_at: DateTime.utc_now()}
    :ok = RunStore.put_run(run)
    :ok = RunStore.put_run_spec(run_id, encoded)
    {token, _digest} = RunToken.mint(run_id)
    [buffer, client] = for name <- ~w(buffer client), do: :"#{name}_#{run_id}_#{System.unique_integer([:positive])}"
    start_supervised!({ReportBuffer, directory: Path.join(System.tmp_dir!(), Atom.to_string(buffer)), name: buffer}, id: buffer)
    api = [api_url: "http://symphony.test/run-api/#{run_id}", run_token: fn -> token end, req_options: [plug: @endpoint]]
    start_supervised!({RunApiClient, [name: client, buffer: buffer, on_stop: fn _reason -> :ok end] ++ api}, id: client)

    received = encoded |> Jason.encode!() |> Jason.decode!()
    download = &RunApiClient.get_ticket_file(&1, &2, client)
    assert SandboxFiles.sync(received["ticket_files"], folder, download) == :ok
    {received, download}
  end

  test "a prototype sent with a ticket reaches its sub-ticket's run, and a newer version sent with a message the next one",
       %{root: root, repo_key: repo_key} do
    # A photo larger than one read of the body.
    photo = :crypto.strong_rand_bytes(9_000_000)
    prototype = attachment("prototype", "The design to build.", [{"index.html", "<html>one"}, {"photos/hero.jpg", photo}])
    created = %{repo: repo_key, attachments: [prototype]} |> create() |> json_response(201)
    assert %{"issue_identifier" => parent, "issue_id" => parent_id} = created
    assert %{"issue_identifier" => child, "issue_id" => child_id} = %{repo: repo_key, parent: parent} |> create() |> json_response(201)

    # The ticket shows them, each file readable from the store.
    assert %{"files" => [%{"name" => "prototype", "about" => "The design to build.", "files" => [%{"path" => "index.html", "artifact" => artifact}, _photo]}]} =
             authorized() |> get("/api/v1/#{parent}") |> json_response(200)

    assert authorized() |> get("/api/v1/artifacts/#{artifact}") |> Map.fetch!(:resp_body) == "<html>one"

    ticket = %{repo_key: repo_key, issue_id: child_id, identifier: child}
    folder = Path.join(root, "ticket-files")
    {spec, download} = run_in_sandbox("run-1", ticket, folder)
    assert File.read!(Path.join(folder, "prototype/index.html")) == "<html>one"
    assert File.read!(Path.join(folder, "prototype/photos/hero.jpg")) == photo
    assert spec["ticket_files"] |> TicketFiles.from_spec() |> TicketFiles.prompt_section(folder) =~ "- `prototype` (from #{parent}): The design to build."

    # The run reads the files its spec names and no other.
    _uploaded = send_file("secret")
    assert download.(sha256("secret"), Path.join(root, "other")) == {:error, {:status, 404}}

    newer = attachment("prototype", "The design, second version.", [{"index.html", "<html>two"}])
    sent = repo_key |> message(parent, %{text: "Use this one.", attachments: [newer]}) |> json_response(200)
    assert %{"event" => %{"payload" => %{"files" => ["prototype"]}}} = sent
    {_spec, _download} = run_in_sandbox("run-2", ticket, folder)
    assert File.read!(Path.join(folder, "prototype/index.html")) == "<html>two"
    refute File.exists?(Path.join(folder, "prototype/photos"))
    assert [%{type: "files.attached"}, %{type: "files.attached"}] = TicketEvents.query(parent_id, types: ["files.attached"])
  end

  test "a new ticket is never seen without its files", %{repo_key: repo_key} do
    attachments = [attachment("prototype", nil, [{"index.html", "<html>"}]), attachment("notes", nil, [{"notes.md", "n"}])]
    params = %{"repo" => repo_key, "title" => "Build it", "ask" => "Build it.", "priority" => "urgent"}
    params = Map.put(params, "attachments", attachments |> Jason.encode!() |> Jason.decode!())
    assert {:ok, _created} = TicketCreation.create(params, store: StoreReadAtOnce, linear: :later)
    assert_received {:files_at_once, ["prototype", "notes"]}
  end

  test "a request that attaches what was never sent, or badly, writes nothing", %{repo_key: repo_key} do
    never_sent = %{name: "a", files: [%{path: "a", sha256: sha256("a")}]}
    refused = %{repo: repo_key, attachments: [never_sent]} |> create() |> json_response(422)
    assert %{"error" => %{"code" => "invalid_request", "message" => why}} = refused
    assert why =~ "a of a was never sent"
    assert RunStore.list_all_ticket_states() == []

    assert %{"issue_identifier" => identifier, "issue_id" => issue_id} = %{repo: repo_key} |> create() |> json_response(201)
    refused = repo_key |> message(identifier, %{text: "Look.", attachments: "a"}) |> json_response(422)
    assert %{"error" => %{"code" => "invalid_attachments"}} = refused
    assert TicketEvents.query(issue_id, types: ["message.sent", "files.attached"]) == []
  end

  test "a store that cannot take a file: the ticket is made and says so, and a message is not sent", %{repo_key: repo_key} do
    sent = attachment("a", nil, [{"a", "kept nowhere"}])
    # The store's folder for this content is a file, so nothing can be written there.
    store = Path.dirname(Store.path(sha256("kept nowhere")))
    File.rm_rf!(store)
    File.mkdir_p!(Path.dirname(store))
    File.write!(store, "")
    on_exit(fn -> File.rm_rf(store) end)

    log =
      capture_log(fn ->
        created = %{repo: repo_key, attachments: [sent]} |> create() |> json_response(201)
        assert %{"issue_identifier" => identifier, "issue_id" => issue_id} = created
        assert [%{payload: %{text: text, status: true}}] = TicketEvents.query(issue_id, types: ["note"])
        assert text =~ "Symphony could not keep the attachment a, so runs do not have it."

        refused = repo_key |> message(identifier, %{text: "Look.", attachments: [sent]}) |> json_response(502)
        assert %{"error" => %{"code" => "store_error", "message" => why}} = refused
        assert why =~ "Symphony could not keep a, and sent no message."
        assert TicketEvents.query(issue_id, types: ["message.sent"]) == []
      end)

    assert log =~ ~s(Ticket created without its attachment "a")
  end

  test "a file that is broken, misnamed, too large, cut off or cannot be written is refused and leaves nothing behind" do
    assert %{"error" => %{"code" => "sha256_differs"}} = "x" |> send_file(sha256("y")) |> json_response(422)
    assert %{"error" => %{"code" => "invalid_sha256"}} = "x" |> send_file("abc") |> json_response(422)

    cut_off =
      :put
      |> Phoenix.ConnTest.build_conn("/api/v1/control/files/#{sha256("x")}", "")
      |> then(fn %{adapter: {_test_adapter, state}} = conn -> %{conn | adapter: {CutOffBody, state}} end)
      |> SymphonyElixirWeb.TicketFilesController.put(%{"sha256" => sha256("x")})

    assert %{"error" => %{"code" => "body_unread"}} = json_response(cut_off, 400)

    too_large = :binary.copy(<<0>>, Uploads.max_bytes() + 1)
    assert %{"error" => %{"code" => "too_large"}} = too_large |> send_file() |> json_response(413)

    File.chmod!(Uploads.root(), 0o500)
    assert %{"error" => %{"code" => "unwritten", "message" => "The file could not be written: permission denied"}} = "x" |> send_file() |> json_response(500)
    File.chmod!(Uploads.root(), 0o700)
    assert File.ls!(Uploads.root()) == []
  end
end
