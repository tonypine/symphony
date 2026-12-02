defmodule SymphonyElixirWeb.ControlApiProviderReserveTest do
  # TP-1719: `POST /control/providers/:provider/reserve` sets a provider's reserve in Symphony's own
  # symphony.yml, for a Director that names no symphony.yml of its own, and the orchestrator decides
  # the provider's holds again in the same call. Rewrites the app's config: not async.
  use SymphonyElixir.TestSupport

  import Plug.Conn
  import Plug.Test

  alias SymphonyElixir.{ProviderReserves, Providers}
  alias SymphonyElixirWeb.ControlApiController

  # An orchestrator over a state a test gives it: its calls are the orchestrator's own, and the
  # cycle a call asks for (a tick) is dropped, so no poll runs.
  defmodule StateOrchestrator do
    use GenServer

    def start_link(state), do: GenServer.start_link(__MODULE__, state)

    @impl true
    def init(state), do: {:ok, state}

    @impl true
    def handle_call(message, from, state), do: Orchestrator.handle_call(message, from, state)

    @impl true
    def handle_info(_message, state), do: {:noreply, state}
  end

  setup do
    write_workflow_file!(Workflow.workflow_file_path(), max_concurrent_agents: 1)
    write_symphony_blocks!()
    :ok
  end

  describe "POST /control/providers/:provider/reserve" do
    @tag :tmp_dir
    test "sets the reserve by editing the one line, keeping every other line and comment", %{tmp_dir: tmp_dir} do
      file = Path.join(tmp_dir, "symphony.yml")

      text = """
      # Symphony's settings, edited by hand.
      execution:
        providers:
          anthropic:
            reserve: 0.9 # where new runs stop
        max_turns: 5
      """

      File.write!(file, text)

      conn = post_reserve("anthropic", %{"percent" => 95}, :no_orchestrator, file: file)
      assert conn.status == 200
      assert body(conn) == %{"action" => "set_reserve", "provider" => "anthropic", "reserve" => 0.95, "percent" => 95}
      assert File.read!(file) == String.replace(text, "reserve: 0.9 #", "reserve: 0.95 #")

      assert post_reserve("anthropic", %{"percent" => 100}, :no_orchestrator, file: file).status == 200
      assert File.read!(file) == String.replace(text, "reserve: 0.9 #", "reserve: 1 #")

      assert post_reserve("anthropic", %{"percent" => 7}, :no_orchestrator, file: file).status == 200
      assert File.read!(file) == String.replace(text, "reserve: 0.9 #", "reserve: 0.07 #")
    end

    @tag :tmp_dir
    test "null removes the reserve, and a missing one is inserted with its sections", %{tmp_dir: tmp_dir} do
      file = Path.join(tmp_dir, "symphony.yml")
      File.write!(file, "execution:\n  providers:\n    anthropic:\n      reserve: 0.9\n")

      conn = post_reserve("anthropic", %{"percent" => nil}, :no_orchestrator, file: file)
      assert conn.status == 200
      assert body(conn) == %{"action" => "set_reserve", "provider" => "anthropic", "reserve" => nil, "percent" => nil}
      assert {:ok, %{"execution" => %{"providers" => %{"anthropic" => %{"reserve" => nil}}}}} = YamlElixir.read_from_file(file)

      bare = Path.join(tmp_dir, "bare.yml")
      File.write!(bare, "tracker:\n  kind: memory\n")
      assert post_reserve("opencode-go", %{"percent" => 80}, :no_orchestrator, file: bare).status == 200
      assert {:ok, %{"execution" => %{"providers" => %{"opencode-go" => %{"reserve" => 0.8}}}}} = YamlElixir.read_from_file(bare)
    end

    @tag :tmp_dir
    test "a provider that takes no reserve, or a value that is not a whole percent, is a 422 and leaves the file", %{tmp_dir: tmp_dir} do
      file = Path.join(tmp_dir, "symphony.yml")
      File.write!(file, "execution:\n  providers:\n    anthropic:\n      reserve: 0.9\n")
      before = File.read!(file)

      for percent <- [0, 101, -5, 95.5, "95", "ninety"] do
        conn = post_reserve("anthropic", %{"percent" => percent}, :no_orchestrator, file: file)
        assert conn.status == 422, "#{inspect(percent)} answered #{conn.status}"
        assert body(conn)["error"]["code"] == "invalid_request"
      end

      assert body(post_reserve("anthropic", %{"percent" => 0}, :no_orchestrator, file: file))["error"]["message"] ==
               "0 is not a reserve: use a whole percent from 1 to 100, or null for none."

      missing = post_reserve("anthropic", %{}, :no_orchestrator, file: file)
      assert missing.status == 422
      assert body(missing)["error"]["message"] =~ "needs percent"

      unread = post_reserve("openai", %{"percent" => 90}, :no_orchestrator, file: file)
      assert unread.status == 422
      assert body(unread)["error"]["message"] =~ "usage, so it takes no reserve."

      assert File.read!(file) == before
    end

    @tag :tmp_dir
    test "a file the line editor can't change is a 502 with why", %{tmp_dir: tmp_dir} do
      inline = Path.join(tmp_dir, "symphony.yml")
      File.write!(inline, "execution: {providers: {anthropic: {reserve: 0.9}}}\n")

      conn = post_reserve("anthropic", %{"percent" => 95}, :no_orchestrator, file: inline)
      assert conn.status == 502

      assert %{"code" => "config_error", "message" => "Symphony couldn't change execution.providers.anthropic.reserve in symphony.yml (execution: is not an indented block); edit it by hand."} =
               body(conn)["error"]

      missing = post_reserve("anthropic", %{"percent" => 95}, :no_orchestrator, file: Path.join(tmp_dir, "missing.yml"))
      assert missing.status == 502
      assert body(missing)["error"]["message"] =~ ":enoent"
    end

    test "the new reserve reaches the orchestrator in the same call, and the settings read show it" do
      {:ok, orchestrator} = StateOrchestrator.start_link(%Orchestrator.State{repo_key: "default", max_concurrent_agents: 1})
      assert :sys.get_state(orchestrator).reserves == %{}

      conn = post_reserve("anthropic", %{"percent" => 95}, orchestrator)
      assert conn.status == 200
      assert :sys.get_state(orchestrator).reserves == %{"anthropic" => 0.95}
      assert Providers.reserves(Config.settings!()) == %{"anthropic" => 0.95}

      assert post_reserve("anthropic", %{"percent" => nil}, orchestrator).status == 200
      assert :sys.get_state(orchestrator).reserves == %{}
      assert Orchestrator.reserves_changed(orchestrator) == {:ok, %{}}
    end

    test "with no orchestrator running the reserve is still written" do
      assert Orchestrator.reserves_changed(:no_orchestrator) == :unavailable
      assert {:ok, %{reserve: 0.6}} = ProviderReserves.set("anthropic", 60, orchestrator: :no_orchestrator)
      assert Providers.reserves(Config.settings!()) == %{"anthropic" => 0.6}
    end
  end

  defp post_reserve(provider, params, orchestrator, provider_reserves \\ []) do
    params = Map.put(params, "provider", provider)

    conn(:post, "/api/v1/control/providers/#{provider}/reserve", Jason.encode!(params))
    |> put_req_header("content-type", "application/json")
    |> assign(:orchestrator, orchestrator)
    |> assign(:provider_reserves, provider_reserves)
    |> Map.put(:params, params)
    |> Map.put(:body_params, params)
    |> ControlApiController.provider_reserve(params)
  end

  defp body(conn), do: Jason.decode!(conn.resp_body)
end
