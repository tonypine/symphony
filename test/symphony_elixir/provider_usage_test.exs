defmodule SymphonyElixir.ProviderUsageTest do
  use ExUnit.Case, async: false

  import SymphonyElixir.TestSupport, only: [eventually: 1]

  import ExUnit.CaptureLog

  alias SymphonyElixir.ProviderUsage

  @windows %{"seven_day" => %{status: "allowed", utilization: 0.5, resets_at: ~U[2026-11-28 00:00:00Z]}}
  @later %{"seven_day" => %{status: "allowed", utilization: 0.7, resets_at: ~U[2026-11-28 00:00:00Z]}}

  # A reader that tells the test each read it starts and answers what the test sends it, so a read
  # stays in flight until the test lets it end.
  defp gated_reader do
    test = self()

    fn provider ->
      send(test, {:read, provider, self()})

      receive do
        {:answer, result} -> result
      end
    end
  end

  defp answering(results) do
    test = self()
    {:ok, agent} = Agent.start_link(fn -> results end)

    fn provider ->
      send(test, {:read, provider})
      Agent.get_and_update(agent, fn [result | rest] -> {result, rest} end)
    end
  end

  defp start_reader(reader, opts \\ []) do
    name = Module.concat(__MODULE__, "Reader#{System.unique_integer([:positive])}")
    start_supervised!({ProviderUsage, Keyword.merge([name: name, reader: reader], opts)})
    name
  end

  # The windows once a read asked for now ended, whichever way it did.
  defp read(server, provider) do
    :ok = ProviderUsage.request(provider, server: server, subscriber: self())
    assert_receive {:provider_usage_read, ^provider, _result}
    :sys.get_state(server)
    ProviderUsage.latest(provider, server: server)
  end

  test "every finished read is stored once as one reading per window, with no run; a failed read stores none" do
    File.rm_rf!(SymphonyElixir.Paths.usage_readings_dir())
    server = start_reader(answering([{:ok, @windows}, {:error, :timeout}]))
    before = DateTime.utc_now()

    read(server, "opencode-go")
    read(server, "opencode-go")

    assert [%{provider: "opencode-go", window: "seven_day", status: "allowed", utilization: 0.5, resets_at: ~U[2026-11-28 00:00:00Z], run: nil} = reading] =
             SymphonyElixir.UsageReadingFiles.list()

    assert DateTime.compare(reading.received_at, before) in [:gt, :eq]
  end

  test "Symphony reads Anthropic's and OpenCode Go's usage from the provider" do
    assert ProviderUsage.providers() == ["anthropic", "opencode-go"]
  end

  test "each ask reads the provider: a changed answer is the latest reading, and showing it reads nothing" do
    server = start_reader(answering([{:ok, @windows}, {:ok, @later}]))

    assert read(server, "opencode-go") == @windows
    assert_received {:read, "opencode-go"}
    assert ProviderUsage.latest("opencode-go", server: server) == @windows
    refute_received {:read, _provider}
    assert read(server, "opencode-go") == @later
    assert_received {:read, "opencode-go"}
  end

  test "asks that arrive while a read is in flight share it: one request, one answer" do
    server = start_reader(gated_reader())
    for _ask <- 1..3, do: :ok = ProviderUsage.request("anthropic", server: server, subscriber: self())

    assert_receive {:read, "anthropic", reader}
    :sys.get_state(server)
    refute_received {:read, "anthropic", _reader}

    send(reader, {:answer, {:ok, @windows}})
    assert_receive {:provider_usage_read, "anthropic", {:ok, @windows}}
    :sys.get_state(server)
    refute_received {:read, _provider, _reader}
    refute_received {:provider_usage_read, _provider, _result}
  end

  test "every finished read goes to the subscribers, whoever asked, and stops when one exits" do
    server = start_reader(answering([{:ok, @windows}, {:error, :timeout}, {:ok, @later}]))
    assert ProviderUsage.subscribe(server) == :ok
    assert ProviderUsage.subscribe(server) == :ok

    :ok = ProviderUsage.request("opencode-go", server: server)
    assert_receive {:provider_usage_read, "opencode-go", {:ok, @windows}}
    refute_received {:provider_usage_read, _provider, _result}

    :ok = ProviderUsage.request("opencode-go", server: server)
    assert_receive {:provider_usage_read, "opencode-go", {:error, :timeout}}

    subscriber = spawn(fn -> ProviderUsage.subscribe(server) end)
    ref = Process.monitor(subscriber)
    assert_receive {:DOWN, ^ref, :process, ^subscriber, _reason}
    assert eventually(fn -> map_size(:sys.get_state(server).subscribers) == 1 end)
  end

  test "an ask that carries a subscriber subscribes it first, once, so a reader that restarted still answers it" do
    server = start_reader(answering([{:ok, @windows}, {:ok, @later}]))

    :ok = ProviderUsage.request("opencode-go", server: server, subscriber: self())
    assert_receive {:provider_usage_read, "opencode-go", {:ok, @windows}}

    :ok = ProviderUsage.request(nil, server: server, subscriber: self())
    :ok = ProviderUsage.request("opencode-go", server: server, subscriber: self())
    assert_receive {:provider_usage_read, "opencode-go", {:ok, @later}}
    refute_received {:provider_usage_read, _provider, _result}
    assert Map.keys(:sys.get_state(server).subscribers) == [self()]
  end

  test "a failed read answers the latest reading, a read's or a run's, and none before either" do
    results = [{:error, :timeout}, {:ok, @windows}, {:error, {:http_status, 500}}, {:error, :timeout}]
    server = start_reader(answering(results))

    # Nothing read yet and nothing reported by a run.
    assert read(server, "anthropic") == %{}

    assert read(server, "anthropic") == @windows
    assert read(server, "anthropic") == @windows

    # A run's reading counts at its time, merged window by window.
    five_hour = %{"five_hour" => %{status: "allowed_warning", utilization: 0.8, resets_at: ~U[2026-11-25 15:00:00Z]}}
    :ok = ProviderUsage.remember("anthropic", five_hour, server: server)
    assert read(server, "anthropic") == Map.merge(@windows, five_hour)
    assert ProviderUsage.latest("anthropic", server: server) == Map.merge(@windows, five_hour)
  end

  test "a run's reading is shown when the provider was never read" do
    server = start_reader(answering([{:error, :timeout}]))
    :ok = ProviderUsage.remember("anthropic", @windows, server: server)
    assert read(server, "anthropic") == @windows
  end

  test "while a read runs the latest reading is the one before it" do
    server = start_reader(gated_reader())
    :ok = ProviderUsage.remember("anthropic", @windows, server: server)
    :ok = ProviderUsage.request("anthropic", server: server, subscriber: self())

    assert_receive {:read, "anthropic", reader}
    assert ProviderUsage.latest("anthropic", server: server) == @windows
    send(reader, {:answer, {:ok, @later}})
    assert_receive {:provider_usage_read, "anthropic", {:ok, @later}}
    :sys.get_state(server)
    assert ProviderUsage.latest("anthropic", server: server) == @later
  end

  test "a read that crashes is a failed read" do
    server = start_reader(fn _provider -> exit(:boom) end)

    capture_log(fn ->
      :ok = ProviderUsage.request("opencode-go", server: server, subscriber: self())
      assert_receive {:provider_usage_read, "opencode-go", {:error, {:exit, :boom}}}
    end)
  end

  test "a message that answers no read in flight changes nothing" do
    server = start_reader(answering([]))
    before = :sys.get_state(server)
    send(server, {make_ref(), {:ok, @windows}})
    send(server, {:DOWN, make_ref(), :process, self(), :normal})
    send(server, :stray)
    assert :sys.get_state(server) == before
  end

  test "a provider whose usage Symphony doesn't read starts no read" do
    server = start_reader(answering([]))
    :ok = ProviderUsage.request("openai", server: server)
    :ok = ProviderUsage.request(nil, server: server)
    :sys.get_state(server)
    refute_received {:read, _provider}
  end

  test "a read that can't start is logged, and leaves the latest reading" do
    server = start_reader(answering([]), supervisor: Module.concat(__MODULE__, NoSuchTaskSupervisor))

    log =
      capture_log(fn ->
        :ok = ProviderUsage.request("opencode-go", server: server)
        assert ProviderUsage.latest("opencode-go", server: server) == %{}
      end)

    assert log =~ "Provider usage read not started provider=opencode-go"
    refute_received {:read, _provider}
  end

  test "a reader that isn't running answers nothing and refuses a subscriber" do
    missing = Module.concat(__MODULE__, NotRunning)
    assert ProviderUsage.latest("anthropic", server: missing) == %{}
    assert ProviderUsage.subscribe(missing) == {:error, :not_running}
    assert ProviderUsage.request("anthropic", server: missing) == :ok
  end

  test "the reader the app env names is used when none is given" do
    Application.put_env(:symphony_elixir, :provider_usage_reader, answering([{:ok, @windows}]))
    on_exit(fn -> Application.delete_env(:symphony_elixir, :provider_usage_reader) end)

    server = start_reader(nil)
    assert read(server, "opencode-go") == @windows
  end

  test "with no reader set, each provider's own read is used, offline in tests" do
    previous = System.get_env("OPENCODE_API_KEY")
    on_exit(fn -> if previous, do: System.put_env("OPENCODE_API_KEY", previous), else: System.delete_env("OPENCODE_API_KEY") end)
    System.put_env("OPENCODE_API_KEY", "sk-go-test-key")

    assert ProviderUsage.read("opencode-go") == {:error, :network_disabled_in_tests}
    assert ProviderUsage.read("anthropic") == {:error, :rate_limits_unavailable}
  end

  test "a failed read is a warning naming the provider and why; nothing to read with is only a debug line" do
    log = capture_log(fn -> ProviderUsage.log_failure("opencode-go", {:http_status, 401}) end)
    assert log =~ "Provider usage read failed; keeping the last windows provider=opencode-go"
    assert log =~ "HTTP 401 (the key is not valid)"

    log = capture_log(fn -> ProviderUsage.log_failure("anthropic", :timeout) end)
    assert log =~ "provider=anthropic reason=\"Claude Code did not answer in time\""

    for {provider, reason} <- [{"opencode-go", :no_key}, {"anthropic", :rate_limits_unavailable}] do
      assert ProviderUsage.log_failure(provider, reason) == :ok
      log = capture_log([level: :debug], fn -> ProviderUsage.log_failure(provider, reason) end)
      refute log =~ "[warning]"
    end
  end
end
