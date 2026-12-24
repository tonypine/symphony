defmodule SymphonyElixir.TicketCreationTest do
  # TP-1728: a ticket is created in Symphony's record through the control API; its Linear issue is
  # created afterwards from the record.
  use SymphonyElixir.TestSupport

  import ExUnit.CaptureLog
  import Phoenix.ConnTest, only: [build_conn: 0, get: 2, post: 3, json_response: 2]
  import Plug.Conn, only: [put_req_header: 3]

  alias SymphonyElixir.{
    ControlToken,
    LinearCopy,
    TicketCreation,
    TicketEvents,
    TicketIssuer,
    TicketObservation,
    TicketPlan,
    TicketRecord,
    TicketState,
    Tracker
  }

  alias SymphonyElixir.Dispatch.Candidates
  alias SymphonyElixir.Pauses.Projector
  alias SymphonyElixir.Tracker.Memory

  @endpoint SymphonyElixirWeb.Endpoint
  @now ~U[2026-12-02 09:00:00Z]

  # Linear as the test scripts it: each call is sent to the test, and answers what the env says.
  defmodule FakeLinear do
    def create_issue(attrs) do
      notify({:create_issue, attrs})
      during = Application.get_env(:symphony_elixir, :ticket_creation_during)
      if is_function(during, 0), do: during.()

      case Application.get_env(:symphony_elixir, :ticket_creation_create) do
        :raise -> raise "Linear is down"
        {:error, _reason} = error -> error
        _ok -> {:ok, %{id: attrs.id, identifier: "LIN-#{System.unique_integer([:positive])}", url: "https://linear.app/t/#{attrs.id}"}}
      end
    end

    def fetch_issue_states_by_ids(ids) do
      notify({:fetch_issue_states_by_ids, ids})

      case Application.get_env(:symphony_elixir, :ticket_creation_by_id, []) do
        {:error, _reason} = error -> error
        issues -> {:ok, Enum.filter(issues, &(&1.id in ids))}
      end
    end

    def update_issue_state(issue_id, state) do
      notify({:update_issue_state, issue_id, state})
      Application.get_env(:symphony_elixir, :ticket_creation_update, :ok)
    end

    def add_issue_label(issue_id, label) do
      notify({:add_issue_label, issue_id, label})
      Application.get_env(:symphony_elixir, :ticket_creation_label, :ok)
    end

    def add_related(related, issue_id) do
      notify({:add_related, related, issue_id})
      :ok
    end

    defp notify(message) do
      case Application.get_env(:symphony_elixir, :ticket_creation_test) do
        pid when is_pid(pid) -> send(pid, message)
        _none -> :ok
      end
    end
  end

  defmodule IdleOrchestrator do
    use GenServer

    def start_link(name), do: GenServer.start_link(__MODULE__, nil, name: name)

    @impl true
    def init(nil), do: {:ok, nil}

    @impl true
    def handle_call(:snapshot, _from, state), do: {:reply, %{running: [], retrying: [], rate_limits: nil}, state}
    def handle_call(:queue_changed, from, state), do: handle_call(:snapshot, from, state)
  end

  # A store that refuses the write.
  defmodule RefusingStore do
    def create_ticket(_repo_key, _identity, _build, _opts), do: {:error, :disk_full}
  end

  @linear_opts [tracker: FakeLinear, routed_teams: &__MODULE__.teams/1, scope_filter: &__MODULE__.scope/1]

  def teams(_repo), do: Application.get_env(:symphony_elixir, :ticket_creation_teams, ["ACME"])
  @scope {:ok, %{"assignee" => %{"id" => %{"in" => ["user-1"]}}}}
  def scope(_repo), do: Application.get_env(:symphony_elixir, :ticket_creation_scope, @scope)

  @env_keys [:ticket_creation_test, :ticket_creation_create, :ticket_creation_by_id, :ticket_creation_update] ++
              [:ticket_creation_label, :ticket_creation_teams, :ticket_creation_scope, :ticket_creation_during]

  setup do
    :ok = RunStore.clear()
    TicketObservation.reset()
    Application.put_env(:symphony_elixir, :ticket_creation_test, self())

    on_exit(fn ->
      for key <- @env_keys, do: Application.delete_env(:symphony_elixir, key)
    end)

    orchestrator = Module.concat(__MODULE__, "Orchestrator#{System.unique_integer([:positive])}")
    start_supervised!(%{id: IdleOrchestrator, start: {IdleOrchestrator, :start_link, [orchestrator]}})
    overrides = [secret_key_base: String.duplicate("s", 64), orchestrator: orchestrator, snapshot_timeout_ms: 1_000]
    endpoint_config = :symphony_elixir |> Application.get_env(SymphonyElixirWeb.Endpoint, []) |> Keyword.merge([server: false] ++ overrides)
    Application.put_env(:symphony_elixir, SymphonyElixirWeb.Endpoint, endpoint_config)
    start_supervised!({SymphonyElixirWeb.Endpoint, []})

    repo_key = Config.repo_key!()
    {:ok, prefix} = TicketIssuer.prefix(repo_key)
    %{repo_key: repo_key, prefix: prefix, orchestrator: orchestrator}
  end

  defp control_token do
    case :persistent_term.get(SymphonyElixirWeb.Plugs.BearerToken, :unresolved) do
      :unresolved -> ControlToken.current()
      token -> token
    end
  end

  # The control API's create route; the Linear create is left to the test (`linear: :later`).
  defp post_create(body, linear \\ :later) do
    build_conn()
    |> Plug.Conn.assign(:ticket_creation, linear: linear, linear_opts: @linear_opts)
    |> put_req_header("authorization", "Bearer " <> control_token())
    |> put_req_header("content-type", "application/json")
    |> post("/api/v1/control/tickets", Jason.encode!(body))
  end

  defp create!(attrs \\ %{}) do
    body = Map.merge(%{repo: Config.repo_key!(), title: "Export the report", ask: "Export the weekly report as CSV.", priority: "high"}, attrs)
    %{"issue_id" => issue_id} = body |> post_create() |> json_response(201)
    issue_id
  end

  defp stored(id), do: id |> RunStore.get_ticket_state() |> TicketState.normalize()

  defp put_record!(id, identifier, attrs \\ %{}) do
    :ok = RunStore.put_ticket_state(TicketState.new(Config.repo_key!(), id, Map.merge(%{issue_identifier: identifier, phase: "Todo"}, attrs)))
  end

  defp counts(repo_key) do
    {
      length(RunStore.list_all_ticket_states()),
      length(RunStore.list_issued_identifiers(repo_key)),
      length(RunStore.list_all_ticket_events())
    }
  end

  defp top_level_order do
    RunStore.list_all_ticket_states()
    |> Enum.map(&TicketState.normalize/1)
    |> Enum.filter(&(is_binary(&1.sort_key) and is_nil(&1.parent)))
    |> Enum.sort_by(& &1.sort_key)
    |> Enum.map(& &1.issue_identifier)
  end

  describe "c1: the create route makes the ticket in Symphony's record before it answers" do
    test "it has an issued id and identifier, its ask, Todo and a place in the queue, and the route returns its identifier",
         %{repo_key: repo_key, prefix: prefix} do
      body =
        %{repo: repo_key, title: "Export the report", ask: "Export the weekly report as CSV.", priority: "high"}
        |> post_create()
        |> json_response(201)

      assert %{"action" => "create_ticket", "issue_identifier" => identifier, "issue_id" => issue_id, "repo_key" => ^repo_key, "linear_behind" => true} = body
      assert identifier == "#{prefix}-1"

      record = stored(issue_id)
      assert record.issue_identifier == identifier
      assert [%{identifier: ^identifier, ticket_id: ^issue_id}] = RunStore.list_issued_identifiers(repo_key)
      assert %{phase: "Todo", phase_owner: :symphony, title: "Export the report", description: "Export the weekly report as CSV.", priority: 2} = record
      assert %{observed_from: :created} = record
      assert %DateTime{} = record.observed_at
      assert is_binary(record.sort_key)
      assert [%{text: "Export the weekly report as CSV.", source: "control"}] = TicketPlan.ask(issue_id)
      assert {:ok, %{id: ^issue_id, identifier: ^identifier, state: "Todo"}} = TicketRecord.fetch(identifier)
      refute_received {:create_issue, _attrs}
    end

    test "a number for the priority and the route's assignee are taken" do
      write_workflow_file!(Workflow.workflow_file_path(), tracker_assignee: "user-9")
      issue_id = create!(%{priority: 4})
      assert %{priority: 4, assignee: "user-9"} = stored(issue_id)

      # `me` is the API key's user, as far as a Linear read learnt it.
      write_workflow_file!(Workflow.workflow_file_path(), tracker_assignee: "me")
      assert %{phase: "Todo"} = stored(create!())
    end
  end

  describe "c2: the parent, the dependencies and the queue place are in the record at once" do
    test "a sub-ticket names its parent, depends on its tickets and sits where it was put, with no read of Linear" do
      put_record!("parent-1", "TP-1", %{title: "The epic"})
      put_record!("sub-1", "TP-2", %{parent: %{identifier: "TP-1", title: "The epic"}})
      put_record!("sub-2", "TP-3", %{parent: %{identifier: "TP-1", title: "The epic"}})
      put_record!("other", "TP-4")

      issue_id = create!(%{parent: "TP-1", depends_on: ["TP-4", "TP-4"], after: "TP-2"})
      record = stored(issue_id)

      assert record.parent.identifier == "TP-1"
      assert [%{issue_id: "other", identifier: "TP-4", kind: :done}] = record.depends_on
      siblings = ["sub-1", issue_id, "sub-2"] |> Enum.map(&stored/1) |> Enum.sort_by(& &1.sort_key)
      assert ["TP-2", identifier, "TP-3"] = Enum.map(siblings, & &1.issue_identifier)
      assert identifier == record.issue_identifier
      # Its own record says it is under the parent: nothing is written on the parent's record.
      assert stored("parent-1").sub_issues == []
      assert {:ok, %Issue{sub_issues: sub_issues}} = TicketRecord.fetch("parent-1")
      assert Enum.any?(sub_issues, &(&1.id == issue_id))
      refute_received {:fetch_issue_states_by_ids, _ids}
    end

    test "a ticket created under a parent is one of the parent's sub-tickets at once: the parent waits on it, and sees it end" do
      put_record!("parent-1", "TP-1", %{title: "The epic", phase: "Waiting on sub-tickets", labels: ["plan"], observed_at: DateTime.utc_now()})
      before = RunStore.get_ticket_state("parent-1")
      :ok = SymphonyElixirWeb.ObservabilityPubSub.subscribe_ticket_records()
      terminal = Config.settings!().tracker.terminal_states

      issue_id = create!(%{parent: "TP-1"})
      %{issue_identifier: identifier} = created = stored(issue_id)

      # It has no Linear issue yet; its record names the parent by the parent's own identifier.
      assert TicketState.linear_behind?(created)
      assert created.parent.identifier == "TP-1"
      assert_received {:ticket_record, _repo_key, "parent-1", :changed, [:sub_issues]}
      assert RunStore.get_ticket_state("parent-1") == before

      assert {:ok, %Issue{sub_issues: [%{id: ^issue_id, identifier: ^identifier, state: "Todo"}]} = parent} = TicketRecord.fetch("TP-1")
      assert [%{id: ^issue_id}] = Issue.open_sub_issues(parent, terminal)
      assert Issue.waiting_on_sub_issues?(parent, terminal)

      :ok = SymphonyElixir.TicketSignals.record_phase(Config.repo_key!(), issue_id, "Done")
      assert_received {:ticket_record, _repo_key, "parent-1", :changed, [:sub_issues]}
      assert {:ok, %Issue{sub_issues: [%{id: ^issue_id, state: "Done"}]} = parent} = TicketRecord.fetch("TP-1")
      assert Issue.open_sub_issues(parent, terminal) == []
      refute Issue.waiting_on_sub_issues?(parent, terminal)
    end

    test "a top-level ticket goes to the top, before a ticket, or at the end" do
      put_record!("a", "TP-10")
      put_record!("b", "TP-11")

      top = stored(create!(%{position: "top"})).issue_identifier
      before = stored(create!(%{before: "TP-11"})).issue_identifier
      last = stored(create!(%{position: "end"})).issue_identifier

      assert top_level_order() == [top, "TP-10", before, "TP-11", last]
    end
  end

  describe "c3: a request that can't be met is refused and creates nothing" do
    test "each refusal names the problem and writes no record, no ask and no dependency", %{repo_key: repo_key} do
      put_record!("dep", "TP-20")
      put_record!("elsewhere", "TP-21", %{parent: %{identifier: "TP-20", title: "Dep"}})
      before = counts(repo_key)
      base = %{repo: repo_key, title: "T", ask: "A", priority: "low", depends_on: ["TP-20"]}

      refusals = [
        {Map.delete(base, :repo), "repo is required"},
        {Map.put(base, :repo, "nowhere"), "Symphony has no repository nowhere"},
        {Map.put(base, :title, "  "), "title is required"},
        {Map.delete(base, :ask), "ask is required"},
        {Map.put(base, :ask, String.duplicate("a", TicketPlan.ask_max() + 1)), "ask is longer than #{TicketPlan.ask_max()} characters"},
        {Map.delete(base, :priority), "priority is required"},
        {Map.put(base, :priority, "soon"), ~s("soon" is not a Linear priority: use one of none, urgent, high, medium, low.)},
        {Map.put(base, :parent, "TP-404"), "Symphony doesn't track the parent “TP-404”"},
        {Map.put(base, :parent, 5), "Symphony doesn't track the parent “5”"},
        {Map.put(base, :depends_on, ["TP-20", "TP-405"]), "Symphony doesn't track the dependency “TP-405”"},
        {Map.put(base, :depends_on, "TP-20"), "depends_on must be a list of tickets"},
        {Map.put(base, :after, "TP-406"), "Symphony doesn't track TP-406, so it can't place a ticket next to it"},
        {Map.merge(base, %{position: "top", after: "TP-20"}), "name one place: position (top or end), after or before"}
      ]

      for {body, message} <- refusals do
        assert %{"error" => %{"code" => "invalid_request", "message" => ^message}} = body |> post_create() |> json_response(422)
      end

      assert counts(repo_key) == before
      assert {:error, {:invalid, "repo is required"}} = TicketCreation.create(%{})
    end

    test "a place that breaks the queue is a conflict, and creates nothing", %{repo_key: repo_key} do
      put_record!("dep", "TP-30")
      put_record!("sub", "TP-31", %{parent: %{identifier: "TP-30", title: "Dep"}})
      put_record!("done", "TP-32", %{phase: "Done"})
      before = counts(repo_key)
      base = %{repo: repo_key, title: "T", ask: "A", priority: "low"}

      conflicts = [
        {Map.put(base, :after, "TP-31"), "TP-31 is not queued among the top-level tickets, where the new ticket goes"},
        {Map.merge(base, %{parent: "TP-30", after: "TP-30"}), "TP-30 is not queued among the sub-tickets of TP-30, where the new ticket goes"},
        {Map.put(base, :before, "TP-32"), "TP-32 is not queued among the top-level tickets, where the new ticket goes"},
        {Map.merge(base, %{depends_on: ["TP-30"], position: "top"}), "the new ticket depends on TP-30 and must stay below it"},
        # SY-20: a ticket it is under, at any level.
        {Map.merge(base, %{parent: "TP-31", depends_on: ["TP-30"]}),
         "the new ticket can't depend on TP-30, which it is a sub-ticket of: TP-30 waits for its sub-tickets to end, so neither could ever end"}
      ]

      for {body, message} <- conflicts do
        assert %{"error" => %{"code" => "move_not_allowed", "message" => ^message}} = body |> post_create() |> json_response(409)
      end

      assert counts(repo_key) == before
    end

    test "a refused prefix or a store that refuses the write creates nothing", %{repo_key: repo_key} do
      params = %{"repo" => repo_key, "title" => "T", "ask" => "A", "priority" => "low"}
      path = Workflow.workflow_file_path()
      # The repo is routed by its project alone: its team TP is found only through Linear.
      write_workflow_file!(path, repos: [%{key: "symphony", workflow: path, projects: ["Symphony"], prefix: "TP"}])
      refused = Map.put(params, "repo", "symphony")

      assert {:error, {:invalid, "Symphony can't number a ticket of symphony: " <> reason}} =
               TicketCreation.create(refused, team_keys: fn _repo -> ["TP"] end, linear: :later)

      assert reason =~ "TP"
      write_workflow_file!(path)

      assert {:error, {:store, "Symphony couldn't store the ticket. The disk is full."}} = TicketCreation.create(params, store: RefusingStore, linear: :later)

      conn = Plug.Conn.assign(build_conn(), :ticket_creation, store: RefusingStore, linear: :later)

      assert %{"error" => %{"code" => "store_error"}} =
               conn
               |> put_req_header("authorization", "Bearer " <> control_token())
               |> put_req_header("content-type", "application/json")
               |> post("/api/v1/control/tickets", Jason.encode!(params))
               |> json_response(502)

      assert counts(repo_key) == {0, 0, 0}
    end

    test "the store undoes the whole creation when a neighbour is not in the ticket's scope", %{repo_key: repo_key, prefix: prefix} do
      build = &TicketState.new(repo_key, &1.ticket_id, %{issue_identifier: &1.identifier, phase: "Todo"})
      assert {:error, :not_neighbours} = RunStore.create_ticket(repo_key, {"new-id", prefix}, build, place: {:after, "nobody"})
      assert counts(repo_key) == {0, 0, 0}
    end
  end

  describe "c4: the Linear issue is created from the record afterwards" do
    test "it carries the identifier in its title, the ask, priority, state, parent, team, project and owner; its id, key and URL are stored" do
      put_record!("parent-1", "TP-1", %{title: "The epic", references: [%{system: "linear", id: "lin-parent", key: "ACME-1", url: nil}]})
      issue_id = create!(%{parent: "TP-1", priority: "urgent"})
      record = stored(issue_id)
      %{id: linear_id, key: nil} = TicketState.reference(record, "linear")

      assert :ok = LinearCopy.create(issue_id, @linear_opts)

      assert_received {:create_issue, sent}
      title = "#{record.issue_identifier} Export the report"

      assert %{id: ^linear_id, title: ^title, description: "Export the weekly report as CSV.", priority: 1, state: "Todo"} = sent
      assert %{parent_id: "lin-parent", team: "ACME", assignee_id: "user-1"} = sent

      assert Map.has_key?(sent, :project)
      record = stored(issue_id)
      assert %{system: "linear", id: ^linear_id, key: "LIN-" <> _number, url: "https://linear.app/t/" <> _} = TicketState.reference(record, "linear")
      refute TicketState.linear_behind?(record)
      assert {:ok, ^linear_id} = TicketRecord.linear_id(record.issue_identifier)
      refute_received {:update_issue_state, _id, _state}

      # Done: nothing more to create.
      assert :ok = LinearCopy.create(issue_id, @linear_opts)
      refute_received {:create_issue, _attrs}
    end

    test "a parent behind holds the create; the record's phase is sent, and a move during the create is written after" do
      parent_id = create!(%{title: "The epic"})
      parent = stored(parent_id).issue_identifier
      issue_id = create!(%{parent: parent})

      log = capture_log(fn -> assert {:error, {:parent_linear_behind, ^parent}} = LinearCopy.create(issue_id, @linear_opts) end)
      assert log =~ "Linear copy not created yet"
      refute_received {:create_issue, _attrs}

      assert :ok = LinearCopy.create(parent_id, @linear_opts)
      %{id: parent_linear} = TicketState.reference(stored(parent_id), "linear")
      :ok = RunStore.update_ticket_state(issue_id, %{phase: "In Progress"})
      # A move while Linear creates the issue.
      move = fn -> RunStore.update_ticket_state(issue_id, %{phase: "In Review"}) end
      Application.put_env(:symphony_elixir, :ticket_creation_during, move)

      assert :ok = LinearCopy.create(issue_id, @linear_opts)
      assert_received {:create_issue, %{parent_id: ^parent_linear, state: "In Progress"}}
      assert_received {:update_issue_state, ^issue_id, "In Review"}
      refute TicketState.linear_behind?(stored(issue_id))
    end

    test "a parent with no Linear issue, a repo with no team, an unknown repo and an unknown owner" do
      put_record!("parent-1", "TP-1", %{title: "Local", references: []})
      put_record!("ghost-child", "TP-9", %{parent: %{identifier: "TP-404", title: "Gone"}})
      # The repo routes no team when the ticket is filed, so its record holds none either.
      Application.put_env(:symphony_elixir, :ticket_creation_teams, [])
      issue_id = create!(%{parent: "TP-1"})
      assert %{team: nil} = stored(issue_id)

      log = capture_log(fn -> assert {:error, {:linear_team_unknown, _repo}} = LinearCopy.create(issue_id, @linear_opts) end)
      assert log =~ "Linear copy not created yet"

      capture_log(fn -> assert {:error, :nope} = LinearCopy.create(issue_id, Keyword.put(@linear_opts, :repo, fn _ -> {:error, :nope} end)) end)

      Application.delete_env(:symphony_elixir, :ticket_creation_teams)
      Application.put_env(:symphony_elixir, :ticket_creation_scope, {:error, :no_viewer})
      assert :ok = LinearCopy.create(issue_id, @linear_opts)
      assert_received {:create_issue, %{parent_id: nil, assignee_id: nil}}

      # A parent Symphony no longer tracks: the issue lands with no parent.
      other_id = create!(%{parent: "TP-1"})
      :ok = RunStore.update_ticket_state(other_id, %{parent: %{identifier: "TP-404", title: "Gone"}})
      assert :ok = LinearCopy.create(other_id, @linear_opts)
      assert_received {:create_issue, %{parent_id: nil}}

      # A record no ticket created: nothing to create.
      assert :ok = LinearCopy.create("ghost-child", @linear_opts)
      assert :ok = LinearCopy.create("no-such-ticket", @linear_opts)
    end

    test "an id Linear holds already is stored from a read by that id, not created twice" do
      issue_id = create!()
      %{id: linear_id} = TicketState.reference(stored(issue_id), "linear")
      Application.put_env(:symphony_elixir, :ticket_creation_create, {:error, :id_taken})
      Application.put_env(:symphony_elixir, :ticket_creation_by_id, [%Issue{id: linear_id, identifier: "ACME-77", url: "https://linear.app/acme/issue/ACME-77"}])

      # Linear's state is not known from the read: the record's phase is written.
      Application.put_env(:symphony_elixir, :ticket_creation_update, {:error, :refused})
      log = capture_log(fn -> assert :ok = LinearCopy.create(issue_id, @linear_opts) end)
      assert log =~ "catch-up write failed"
      assert_received {:update_issue_state, ^issue_id, "Todo"}
      assert %{key: "ACME-77", url: "https://linear.app/acme/issue/ACME-77"} = TicketState.reference(stored(issue_id), "linear")
      refute TicketState.linear_behind?(stored(issue_id))
    end

    test "a create and a read back that both fail keep the copy behind with the create's error" do
      issue_id = create!()
      Application.put_env(:symphony_elixir, :ticket_creation_create, {:error, :linear_down})
      Application.put_env(:symphony_elixir, :ticket_creation_by_id, {:error, :read_down})

      capture_log(fn -> assert {:error, :linear_down} = LinearCopy.create(issue_id, @linear_opts) end)
      assert TicketState.linear_behind?(stored(issue_id))
    end

    test "an ask the record can't hold yet still leaves the ticket created", %{repo_key: repo_key} do
      params = %{"repo" => repo_key, "title" => "T", "ask" => "A", "priority" => "low"}
      refuse = fn _repo, _issue_id, _ask, _opts -> {:error, :events_down} end

      log = capture_log(fn -> assert {:ok, %{issue_id: _id}} = TicketCreation.create(params, linear: :later, record_ask: refuse) end)
      assert log =~ "Ticket created without its ask recorded"
      assert length(RunStore.list_all_ticket_states()) == 1
    end

    test "the chosen id is a version 4 UUID, new each time" do
      id = LinearCopy.new_linear_id()
      assert id =~ ~r/\A[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}\z/
      refute id == LinearCopy.new_linear_id()
    end
  end

  describe "c5: a Linear that fails leaves a ticket that works, and Symphony keeps trying" do
    test "the ticket is dispatchable and writes nothing to Linear while behind; the poll's reconcile creates its issue", %{repo_key: repo_key} do
      # The reconcile files the Linear issue in the repo's team, as the settings name it.
      write_workflow_file!(Workflow.workflow_file_path(), tracker_team: "ACME")
      Application.put_env(:symphony_elixir, :ticket_creation_create, {:error, :linear_down})
      body = %{repo: repo_key, title: "T", ask: "A", priority: "high"}
      %{"issue_id" => issue_id, "issue_identifier" => identifier} = body |> post_create(:sync) |> json_response(201)

      assert_received {:create_issue, _attrs}
      assert_received {:fetch_issue_states_by_ids, _ids}
      record = stored(issue_id)
      assert TicketState.linear_behind?(record)
      assert [%{type: :linear_issue, error: ":linear_down"}] = record.pending_projection

      # Eligible for dispatch, and every write to Linear about it is done without calling Linear.
      assert %{candidates: [%Issue{id: ^issue_id, state: "Todo"}]} =
               Candidates.from_records(repo_key, [record], Config.settings!())

      assert TicketRecord.linear_id(issue_id) == :none
      assert :ok = Tracker.update_issue_state(issue_id, "In Progress")
      assert :ok = Projector.apply(record, tracker: FakeLinear)

      payload = build_conn() |> get("/api/v1/#{identifier}") |> json_response(200)
      assert payload["ticket"]["linear_behind"] == true
      row = build_conn() |> get("/api/v1/tickets?columns=identifier") |> json_response(200) |> Map.fetch!("tickets") |> Enum.find(&(&1["issue_id"] == issue_id))
      assert row["linear_behind"] == true

      # A Linear that raises keeps it behind too.
      Application.put_env(:symphony_elixir, :ticket_creation_create, :raise)
      capture_log(fn -> assert {:error, {:error, %RuntimeError{}}} = LinearCopy.create(issue_id, @linear_opts) end)

      # The repo poll's reconcile tries again, and Linear answers.
      Application.delete_env(:symphony_elixir, :ticket_creation_create)
      supervisor = start_supervised!(Task.Supervisor)
      TicketObservation.reconcile_all(repo_key, [], now: @now, tracker: FakeLinear, task_supervisor: supervisor)
      await_tasks(supervisor)
      assert_received {:create_issue, %{id: _id}}
      refute TicketState.linear_behind?(stored(issue_id))
      assert build_conn() |> get("/api/v1/#{identifier}") |> json_response(200) |> get_in(["ticket", "linear_behind"]) == false
      assert {:ok, _linear_id} = TicketRecord.linear_id(issue_id)
    end

    test "the create answers before Linear: the Linear create runs in a task of its own" do
      supervisor = start_supervised!(Task.Supervisor)
      params = %{"repo" => Config.repo_key!(), "title" => "T", "ask" => "A", "priority" => "low"}

      assert {:ok, %{issue_id: issue_id, linear_behind: true}} =
               TicketCreation.create(params, task_supervisor: supervisor, linear_opts: @linear_opts)

      await_tasks(supervisor)
      assert_received {:create_issue, %{title: _title}}
      refute TicketState.linear_behind?(stored(issue_id))
    end
  end

  describe "c6: a report of the issue Symphony created resolves to the ticket" do
    test "a poll or a webhook delivery before the create's answer is stored finds the same ticket and identifier", %{repo_key: repo_key} do
      issue_id = create!()
      record = stored(issue_id)
      %{id: linear_id} = TicketState.reference(record, "linear")

      reported = %Issue{
        id: linear_id,
        identifier: "ACME-88",
        title: "#{record.issue_identifier} Export the report",
        state: "Todo",
        labels: [],
        sub_issues: [],
        url: "https://linear.app/acme/issue/ACME-88"
      }

      supervisor = start_supervised!(Task.Supervisor)
      reconcile = [now: @now, tracker: FakeLinear, task_supervisor: supervisor]
      assert %{unchanged: 1, updated: 0} = TicketObservation.reconcile_all(repo_key, [reported], reconcile)
      await_tasks(supervisor)
      assert {:ok, :unchanged} = TicketObservation.observe(repo_key, reported, now: @now, source: :webhook)
      assert :unchanged = TicketObservation.observe_delivery({:issue, "create", reported, @now})

      assert [%{issue_id: ^issue_id}] = RunStore.list_all_ticket_states()
      assert [%{ticket_id: ^issue_id}] = RunStore.list_issued_identifiers(repo_key)
      assert TicketRecord.ticket_id_for_linear(linear_id) == issue_id
    end
  end

  describe "c7: a ticket a person files in Linear is still ingested" do
    test "it gets the repo's next Symphony identifier and a linear reference, beside a created one", %{repo_key: repo_key, prefix: prefix} do
      created = stored(create!()).issue_identifier
      filed = %Issue{id: "lin-person", identifier: "ACME-5", title: "Filed by a person", state: "Todo", labels: [], sub_issues: [], url: "https://linear.app/acme/issue/ACME-5"}

      supervisor = start_supervised!(Task.Supervisor)
      reconcile = [now: @now, tracker: FakeLinear, task_supervisor: supervisor]
      assert %{updated: 1} = TicketObservation.reconcile_all(repo_key, [filed], reconcile)
      await_tasks(supervisor)
      record = "lin-person" |> TicketRecord.ticket_id_for_linear() |> stored()

      assert created == "#{prefix}-1"
      assert record.issue_identifier == "#{prefix}-2"
      assert TicketState.reference(record, "linear") == %{system: "linear", id: "lin-person", key: "ACME-5", url: filed.url}
      refute TicketState.linear_behind?(record)
    end
  end

  # TP-1729: the tickets Symphony files itself (a Conductor's sub-ticket, a run's sub-ticket, a
  # self-heal fix ticket) go through the same record-first path as the control route.
  describe "Symphony's own filing (file/2)" do
    defp filing(repo_key, attrs \\ %{}) do
      Map.merge(%{repo: repo_key, title: "Fix the exporter", ask: "The exporter drops rows.", priority: 2}, attrs)
    end

    test "the ticket is on the record with what the filing chose, before any Linear call, and is dispatchable", %{repo_key: repo_key, prefix: prefix} do
      put_record!("parent-1", "TP-1", %{title: "The epic"})
      put_record!("sibling-1", "TP-2", %{parent: %{identifier: "TP-1", title: "The epic"}})

      fields =
        filing(repo_key, %{
          parent: %{identifier: "TP-1", title: "The epic"},
          depends_on: [{"sibling-1", :done}],
          labels: ["Tech Debt"],
          team: %{key: "OPS"},
          project: %{slug_id: "ops-board"},
          assignee: "user-9",
          ask_opts: [source: "parent", from: "TP-1"],
          filed_from: {%{from: "TP-1", by: "conductor", kind: "split_off"}, []}
        })

      assert {:ok, record} = TicketCreation.file(fields, linear: :later)
      refute_received {:create_issue, _attrs}

      assert record.issue_identifier =~ ~r/\A#{prefix}-\d+\z/
      stored = stored(record.issue_id)
      assert %{phase: "Todo", priority: 2, assignee: "user-9", labels: ["tech debt"], parent: %{identifier: "TP-1"}} = stored
      assert %{key: "OPS"} = stored.team
      assert %{slug_id: "ops-board"} = stored.project
      assert [%{issue_id: "sibling-1", kind: :done}] = stored.depends_on
      assert TicketState.linear_behind?(stored)
      assert [%{source: "parent", from: "TP-1", text: "The exporter drops rows."}] = TicketPlan.ask(record.issue_id)
      assert [%{payload: %{kind: "split_off", from: "TP-1"}}] = TicketEvents.query(record.issue_id, types: ["ticket.filed_from"])
      assert {:ok, %Issue{sub_issues: sub_issues}} = TicketRecord.fetch("parent-1")
      assert Enum.any?(sub_issues, &(&1.id == record.issue_id))

      assert %{candidates: [%Issue{id: id}]} = Candidates.from_records(repo_key, [stored], Config.settings!())
      assert id == record.issue_id
    end

    test "SY-10: a ticket filed through the control API holds, from its filing, the team and project its Linear copy goes to" do
      issue_id = create!()
      assert %{team: %{key: "ACME"}} = stored(issue_id)

      assert :ok = LinearCopy.create(issue_id, @linear_opts)
      assert_received {:create_issue, %{team: "ACME"}}
    end

    test "SY-10: a filing that names no team or project holds the repo's first routed team and first project; a named one is kept",
         %{repo_key: repo_key} do
      repo = fn _key -> {:ok, %{name: "ops", projects: ["ops-board", "other"]}} end
      target = [repo: repo, routed_teams: fn %{name: "ops"} -> ["OPS", "ACME"] end]

      {:ok, %{issue_id: issue_id}} = TicketCreation.file(filing(repo_key), [linear: :later] ++ target)
      assert %{team: %{key: "OPS"}, project: %{slug_id: "ops-board"}} = stored(issue_id)

      # The record and its Linear copy agree.
      assert :ok = LinearCopy.create(issue_id, Keyword.merge(@linear_opts, target))
      assert_received {:create_issue, %{team: "OPS", project: "ops-board"}}

      named = filing(repo_key, %{team: %{key: "WEB"}, project: %{id: "proj-7"}})
      {:ok, %{issue_id: named_id}} = TicketCreation.file(named, [linear: :later] ++ target)
      assert %{team: %{key: "WEB"}, project: %{id: "proj-7"}} = stored(named_id)

      # A named team with no project gets the repo's first project.
      {:ok, %{issue_id: team_only}} = TicketCreation.file(filing(repo_key, %{team: %{key: "WEB"}}), [linear: :later] ++ target)
      assert %{team: %{key: "WEB"}, project: %{slug_id: "ops-board"}} = stored(team_only)

      # A repo with no routed team leaves both as the filing named them.
      {:ok, %{issue_id: bare}} = TicketCreation.file(filing(repo_key), linear: :later, repo: fn _key -> {:error, :unknown} end)
      assert %{team: nil, project: nil} = stored(bare)
    end

    test "its Linear issue goes to the team, project and owner on the record, with its labels and state", %{repo_key: repo_key} do
      scope = %{labels: ["tech debt", "infra"], team: %{key: "OPS"}, project: %{id: "proj-7"}, assignee: "user-9", ask_opts: nil}
      {:ok, %{issue_id: issue_id}} = TicketCreation.file(filing(repo_key, scope), linear: :sync, linear_opts: @linear_opts)

      assert_received {:create_issue, %{team: "OPS", project: "proj-7", assignee_id: "user-9", state: "Todo", priority: 2}}
      assert_received {:add_issue_label, ^issue_id, "tech debt"}
      assert_received {:add_issue_label, ^issue_id, "infra"}
      assert TicketPlan.ask(issue_id) == []
      refute TicketState.linear_behind?(stored(issue_id))

      # A project on the record with no usable reference falls back to the repo's; a label Linear refuses is logged.
      Application.put_env(:symphony_elixir, :ticket_creation_label, {:error, :no_such_label})
      fields = filing(repo_key, %{labels: ["nope"], project: %{id: nil, name: nil, slug_id: nil}})
      log = capture_log(fn -> {:ok, _record} = TicketCreation.file(fields, linear: :sync, linear_opts: @linear_opts) end)
      assert log =~ "catch-up write failed"
      assert_received {:create_issue, %{team: "ACME"}}
    end

    test "a follow-up is linked as related to the ticket it came from once both issues exist", %{repo_key: repo_key} do
      from_id = create!(%{title: "The ticket that filed it"})
      from = stored(from_id).issue_identifier
      follow_up = {%{from: from, by: "conductor", kind: "follow_up"}, []}

      # The filing ticket's copy is still behind: the follow-up's copy writes no link yet.
      {:ok, %{issue_id: issue_id, issue_identifier: identifier}} = TicketCreation.file(filing(repo_key, %{filed_from: follow_up}), linear: :sync, linear_opts: @linear_opts)
      assert_received {:add_related, ^issue_id, ^from}
      {:ok, _event} = TicketEvents.record(repo_key, from_id, "ticket.filed", %{identifier: identifier, kind: "follow_up", by: "conductor", existing: false})
      {:ok, _event} = TicketEvents.record(repo_key, from_id, "ticket.filed", %{identifier: "TP-77", kind: "follow_up", existing: false})
      {:ok, _event} = TicketEvents.record(repo_key, from_id, "ticket.filed", %{identifier: "TP-78", kind: "split_off", by: "conductor"})

      # Once the filing ticket's own copy is created, it writes the link from its side.
      assert :ok = LinearCopy.create(from_id, @linear_opts)
      assert_received {:add_related, ^identifier, ^from_id}
      refute_received {:add_related, "TP-77", _id}
      refute_received {:add_related, "TP-78", _id}

      # A split-off is not linked as related.
      split = {%{from: from, by: "conductor", kind: "split_off"}, []}
      {:ok, %{issue_id: split_id}} = TicketCreation.file(filing(repo_key, %{filed_from: split}), linear: :sync, linear_opts: @linear_opts)
      refute_received {:add_related, ^split_id, _from}
    end

    test "a refusal writes nothing, and an unreadable ledger or a filed_from it can't record never fails the filing", %{repo_key: repo_key} do
      assert {:error, {:store, message}} = TicketCreation.file(filing(repo_key), store: RefusingStore)
      assert message =~ "The disk is full."
      assert counts(repo_key) == {0, 0, 0}

      # A prefix lookup that fails with a bare reason (settings that can't be read) is a plain error.
      unavailable = fn _repo, _opts -> {:error, :unavailable} end
      assert TicketCreation.file(filing(repo_key), prefix: unavailable) == {:error, {:store, "Symphony can't number a ticket of #{repo_key}. The Symphony service it called was not running."}}
      assert counts(repo_key) == {0, 0, 0}

      bad = {%{from: "TP-1"}, [idempotency: 42]}
      log = capture_log(fn -> assert {:ok, _record} = TicketCreation.file(filing(repo_key, %{filed_from: bad}), linear: :later) end)
      assert log =~ "Could not record ticket.filed_from"
    end
  end

  describe "the memory tracker keeps a chosen id" do
    setup do
      Application.put_env(:symphony_elixir, :memory_tracker_issues, [])

      on_exit(fn ->
        Application.delete_env(:symphony_elixir, :memory_tracker_issues)
        Application.delete_env(:symphony_elixir, :memory_tracker_refused_issue_ids)
      end)
    end

    test "a create names its id; one taken or refused is refused" do
      assert {:ok, %{id: "chosen-1"}} = Memory.create_issue(%{id: "chosen-1", title: "T", team: "QA"})
      assert {:error, {:issue_id_taken, "chosen-1"}} = Memory.create_issue(%{id: "chosen-1", title: "T", team: "QA"})
      Application.put_env(:symphony_elixir, :memory_tracker_refused_issue_ids, ["chosen-2"])
      assert {:error, {:issue_create_refused, "chosen-2"}} = Memory.create_issue(%{id: "chosen-2", title: "T", team: "QA"})
      assert {:ok, %{id: "memory-issue-" <> _n}} = Memory.create_issue(%{title: "T", team: "QA"})
    end
  end

  # Waits for every task `supervisor` started to end, by monitoring each.
  defp await_tasks(supervisor) do
    for pid <- Task.Supervisor.children(supervisor) do
      ref = Process.monitor(pid)
      assert_receive {:DOWN, ^ref, :process, ^pid, _reason}, 5_000
    end

    :ok
  end
end
