defmodule SymphonyElixirWeb.ProvidersStateTest do
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.Providers
  alias SymphonyElixirWeb.Presenter

  # Answers the snapshot it is given.
  defmodule SnapshotOrchestrator do
    use GenServer, restart: :temporary

    def start_link(snapshot), do: GenServer.start_link(__MODULE__, snapshot)

    @impl true
    def init(snapshot), do: {:ok, snapshot}

    @impl true
    def handle_call(:snapshot, _from, snapshot), do: {:reply, snapshot, snapshot}
  end

  setup do
    write_workflow_file!(Workflow.workflow_file_path())
    :ok
  end

  defp orchestrator(snapshot) do
    start_supervised!({SnapshotOrchestrator, Map.merge(%{running: [], retrying: [], rate_limits: nil}, snapshot)})
  end

  # The latest reading of the running reader (`SymphonyElixir.ProviderUsage`), and none after the test.
  defp last_read(readings) do
    :sys.replace_state(SymphonyElixir.ProviderUsage, &%{&1 | latest: readings})
    on_exit(fn -> :sys.replace_state(SymphonyElixir.ProviderUsage, fn state -> %{state | latest: %{}} end) end)
  end

  defp usage_windows(payload, provider), do: Enum.find(payload.providers, &(&1.provider == provider)).usage_windows

  test "the state lists the providers with their times in ISO 8601, in use first, each with its latest usage reading" do
    last_read(%{"anthropic" => %{"five_hour" => %{status: "allowed_warning", utilization: 0.91, resets_at: ~U[2026-11-18 14:00:00Z]}}})

    providers =
      Providers.list(%{
        runs: [%{kind: :implementation, provider: "anthropic", fallback: nil}],
        pauses: %{"anthropic" => %{since: ~U[2026-11-18 09:00:00.123456Z]}},
        usage_limits: [%{provider: "anthropic", phase: :headroom, reserve: 0.85, resume_at: ~U[2026-11-18 14:05:00Z]}],
        usage_windows: %{{"anthropic", "five_hour"} => %{resets_at: ~U[2026-11-18 14:00:00Z], utilization: 0.91}},
        working: ["anthropic"],
        tokens_today: %{"anthropic" => 1_200},
        reserves: %{"anthropic" => 0.85}
      })

    payload = Presenter.state_payload(orchestrator(%{providers: providers}), 1_000)

    assert [
             %{
               provider: "anthropic",
               name: "Anthropic",
               in_use: true,
               paused: true,
               paused_since: "2026-11-18T09:00:00Z",
               held: true,
               held_until: "2026-11-18T14:05:00Z",
               usage_windows: [%{name: "five_hour", utilization: 0.91, resets_at: "2026-11-18T14:00:00Z"}],
               harnesses: ["claude"],
               kinds: ["implementation"],
               fallback_for: [],
               working: 1,
               tokens_today: 1_200,
               reserve: 0.85,
               at_reserve: true
             },
             %{provider: "openrouter", in_use: false, paused_since: nil, held_until: nil, usage_windows: []} | _rest
           ] = payload.providers

    assert payload |> Jason.encode!() |> Jason.decode!() |> Map.fetch!("providers") |> hd() |> Map.take(["reserve", "at_reserve"]) == %{"reserve" => 0.85, "at_reserve" => true}
  end

  test "with no run having reported, the state lists the windows last read, and asking for it starts no read" do
    test = self()
    failing = fn provider -> send(test, {:read, provider}) && {:error, :timeout} end
    Application.put_env(:symphony_elixir, :provider_usage_reader, failing)
    on_exit(fn -> Application.delete_env(:symphony_elixir, :provider_usage_reader) end)
    last_read(%{"anthropic" => %{"seven_day" => %{status: "allowed", utilization: 0.61, resets_at: ~U[2026-12-07 16:00:00Z]}}})

    # The snapshot has no windows: nothing reported usage.
    providers = Providers.list(%{runs: [%{kind: :implementation, provider: "anthropic", fallback: nil}]})
    orchestrator = orchestrator(%{providers: providers})
    payloads = for _request <- 1..3, do: Presenter.state_payload(orchestrator, 1_000)

    for payload <- payloads do
      assert usage_windows(payload, "anthropic") == [%{name: "seven_day", utilization: 0.61, resets_at: "2026-12-07T16:00:00Z"}]
      assert usage_windows(payload, "openrouter") == []
    end

    assert :sys.get_state(SymphonyElixir.ProviderUsage).in_flight == %{}
    refute_received {:read, _provider}
  end

  test "a reader with no reading (it restarted) leaves the snapshot's windows in place" do
    last_read(%{})

    windows = %{{"anthropic", "seven_day"} => %{status: "allowed", utilization: 0.7, resets_at: ~U[2026-12-07 16:00:00Z]}}
    providers = Providers.list(%{runs: [%{kind: :implementation, provider: "anthropic", fallback: nil}], usage_windows: windows})
    payload = Presenter.state_payload(orchestrator(%{providers: providers}), 1_000)

    assert usage_windows(payload, "anthropic") == [%{name: "seven_day", utilization: 0.7, resets_at: "2026-12-07T16:00:00Z"}]
  end

  test "a snapshot without providers gives an empty list" do
    assert Presenter.state_payload(orchestrator(%{}), 1_000).providers == []
  end
end
