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

  # Each state reads the providers' usage through the running reader (`SymphonyElixir.ProviderUsage`)
  # with `reader`; the reader's latest reading is cleared before and after the test.
  defp reading_with(reader) do
    :sys.replace_state(SymphonyElixir.ProviderUsage, &%{&1 | latest: %{}})
    Application.put_env(:symphony_elixir, :provider_usage_reader, reader)

    on_exit(fn ->
      Application.delete_env(:symphony_elixir, :provider_usage_reader)
      :sys.replace_state(SymphonyElixir.ProviderUsage, &%{&1 | latest: %{}})
    end)
  end

  defp usage_windows(payload, provider), do: Enum.find(payload.providers, &(&1.provider == provider)).usage_windows

  test "the state lists the providers with their times in ISO 8601, in use first, each usage read when asked for" do
    reading_with(fn
      "anthropic" -> {:ok, %{"five_hour" => %{status: "allowed_warning", utilization: 0.91, resets_at: ~U[2026-11-18 14:00:00Z]}}}
      "opencode-go" -> {:error, :no_key}
    end)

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

  test "right after a start, with no run having reported, the state lists Anthropic's windows from the read" do
    test = self()

    reading_with(fn provider ->
      send(test, {:read, provider})
      if provider == "anthropic", do: {:ok, %{"seven_day" => %{status: "allowed", utilization: 0.61, resets_at: ~U[2026-12-07 16:00:00Z]}}}, else: {:error, :no_key}
    end)

    # The snapshot has no windows: nothing reported usage.
    providers = Providers.list(%{runs: [%{kind: :implementation, provider: "anthropic", fallback: nil}]})
    payload = Presenter.state_payload(orchestrator(%{providers: providers}), 1_000)

    assert_received {:read, "anthropic"}
    assert usage_windows(payload, "anthropic") == [%{name: "seven_day", utilization: 0.61, resets_at: "2026-12-07T16:00:00Z"}]
    assert usage_windows(payload, "openrouter") == []
  end

  test "the state takes OpenCode Go's windows from its usage API each time it is asked for" do
    {:ok, weekly} = Agent.start_link(fn -> [0.4, 0.92, 0.5] end)

    reading_with(fn
      "opencode-go" ->
        utilization = Agent.get_and_update(weekly, fn [next | rest] -> {next, rest} end)
        {:ok, %{"seven_day" => %{status: "allowed", utilization: utilization, resets_at: ~U[2026-12-05 00:00:00Z]}}}

      "anthropic" ->
        {:error, :rate_limits_unavailable}
    end)

    providers = Providers.list(%{runs: [%{kind: :implementation, provider: "opencode-go", fallback: nil}]})
    orchestrator = orchestrator(%{providers: providers})

    assert [%{name: "seven_day", utilization: 0.4}] = Presenter.state_payload(orchestrator, 1_000) |> usage_windows("opencode-go")
    assert [%{name: "seven_day", utilization: 0.92}] = Presenter.state_payload(orchestrator, 1_000) |> usage_windows("opencode-go")
    assert Presenter.state_payload(orchestrator, 1_000) |> usage_windows("anthropic") == []
  end

  test "a read that fails with no reading of its own (a reader that restarted) leaves the snapshot's windows in place" do
    reading_with(fn _provider -> {:error, :timeout} end)

    windows = %{{"anthropic", "seven_day"} => %{status: "allowed", utilization: 0.7, resets_at: ~U[2026-12-07 16:00:00Z]}}
    providers = Providers.list(%{runs: [%{kind: :implementation, provider: "anthropic", fallback: nil}], usage_windows: windows})
    payload = Presenter.state_payload(orchestrator(%{providers: providers}), 1_000)

    assert usage_windows(payload, "anthropic") == [%{name: "seven_day", utilization: 0.7, resets_at: "2026-12-07T16:00:00Z"}]
  end

  test "a snapshot without providers gives an empty list" do
    assert Presenter.state_payload(orchestrator(%{}), 1_000).providers == []
  end
end
