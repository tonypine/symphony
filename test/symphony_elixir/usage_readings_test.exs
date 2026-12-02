defmodule SymphonyElixir.UsageReadingsTest do
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.UsageReadings

  @t0 ~U[2026-12-01 10:00:00.000000Z]
  @run %{id: "run-1", ticket_id: "issue-1", ticket: "TP-1", kind: "work", model: "claude-opus-5-5", effort: "high"}

  setup do
    :ok = RunStore.clear()
    on_exit(fn -> RunStore.clear() end)
    :ok
  end

  defp reading(attrs \\ %{}) do
    Map.merge(
      %{received_at: @t0, provider: "anthropic", window: "five_hour", utilization: 0.4312, resets_at: ~U[2026-12-01 14:00:00Z], status: "allowed", run: nil},
      attrs
    )
  end

  describe "the run store" do
    test "two identical readings of the same window are both kept, each with its own time" do
      later = DateTime.add(@t0, 60, :second)

      :ok = UsageReadings.record(reading(), @run)
      :ok = UsageReadings.record(reading(%{received_at: later}), @run)
      # The same instant twice is two rows, never an overwrite.
      :ok = UsageReadings.record(reading(%{received_at: later}), @run)

      assert [first, second, third] = RunStore.list_usage_readings()
      assert first == %{reading() | run: @run}
      assert second == %{reading(%{received_at: later}) | run: @run}
      assert third == second
    end

    test "lists in time order, narrowed by provider, window, since and until" do
      :ok = RunStore.append_usage_reading(reading(%{received_at: DateTime.add(@t0, 120, :second), window: "seven_day"}))
      :ok = RunStore.append_usage_reading(reading())
      :ok = RunStore.append_usage_reading(reading(%{received_at: DateTime.add(@t0, 60, :second), provider: "opencode-go"}))

      assert [@t0, t60, t120] = Enum.map(RunStore.list_usage_readings(), & &1.received_at)
      assert t60 == DateTime.add(@t0, 60, :second)
      assert t120 == DateTime.add(@t0, 120, :second)

      assert [%{received_at: @t0}, %{window: "seven_day"}] = RunStore.list_usage_readings(provider: "anthropic")
      assert [%{provider: "opencode-go"}] = RunStore.list_usage_readings(provider: "opencode-go")
      assert [%{window: "seven_day"}] = RunStore.list_usage_readings(window: "seven_day")
      assert [%{provider: "opencode-go"}, %{window: "seven_day"}] = RunStore.list_usage_readings(since: t60)
      assert [%{received_at: @t0}, %{provider: "opencode-go"}] = RunStore.list_usage_readings(until: t60)
      assert [%{provider: "opencode-go"}] = RunStore.list_usage_readings(since: t60, until: t60)
    end

    test "readings received more than 90 days before the newest are dropped, newer ones kept" do
      :ok = RunStore.append_usage_reading(reading(%{received_at: DateTime.add(@t0, -91 * 86_400, :second), utilization: 0.1}))
      :ok = RunStore.append_usage_reading(reading(%{received_at: DateTime.add(@t0, -89 * 86_400, :second), utilization: 0.2}))
      assert length(RunStore.list_usage_readings()) == 2

      :ok = RunStore.append_usage_reading(reading(%{utilization: 0.3}))

      assert [0.2, 0.3] = Enum.map(RunStore.list_usage_readings(), & &1.utilization)
    end

    test "a reading without its time, provider or window is refused, and recording it is logged, not raised" do
      assert RunStore.append_usage_reading(%{provider: "anthropic"}) == {:error, :invalid_usage_reading}

      log = capture_log(fn -> assert UsageReadings.record(reading(%{window: nil}), @run) == :ok end)

      assert log =~ "Usage reading not stored provider=anthropic window= run_id=\"run-1\" issue_identifier=\"TP-1\""
      assert RunStore.list_usage_readings() == []
    end
  end

  describe "building readings" do
    test "a run's allowed window is Anthropic's, with its utilization as reported" do
      seen = %{window: "seven_day", status: "allowed_warning", resets_at: ~U[2026-12-05 00:00:00Z], utilization: 0.83456}

      assert UsageReadings.from_window(seen, @t0) == %{
               received_at: @t0,
               provider: "anthropic",
               window: "seven_day",
               utilization: 0.83456,
               resets_at: ~U[2026-12-05 00:00:00Z],
               status: "allowed_warning",
               run: nil
             }
    end

    test "a limit hit naming a usage window is a reading with its status; another limit is none" do
      info = %{"status" => "rejected", "resetsAt" => 1_759_528_800, "rateLimitType" => "seven_day_opus", "utilization" => 1}

      assert %{provider: "anthropic", window: "seven_day_opus", status: "rejected", utilization: 1, resets_at: ~U[2025-10-03 22:00:00Z], received_at: @t0} =
               UsageReadings.from_rate_limit_info(info, @t0)

      assert %{utilization: nil, resets_at: nil} = UsageReadings.from_rate_limit_info(%{"rateLimitType" => "five_hour", "utilization" => "full"}, @t0)
      assert %{resets_at: nil} = UsageReadings.from_rate_limit_info(%{"rateLimitType" => "five_hour", "resetsAt" => 999_999_999_999_999}, @t0)
      assert UsageReadings.from_rate_limit_info(%{"rateLimitType" => "per_minute", "utilization" => 1.05}, @t0) == nil
      assert UsageReadings.from_rate_limit_info(%{"status" => "rejected"}, @t0) == nil
    end

    test "the run of a running entry: its id, ticket, kind, model and effort" do
      profile = %{kind: :code_review, model: "claude-sonnet-5-5", effort: "medium"}
      entry = %{run_id: "run-9", identifier: "TP-9", issue: %Issue{id: "issue-9", identifier: "TP-9"}, run_profile: profile}

      assert UsageReadings.run(entry) == %{id: "run-9", ticket_id: "issue-9", ticket: "TP-9", kind: "code_review", model: "claude-sonnet-5-5", effort: "medium"}
      assert UsageReadings.run(%{run_id: "run-0"}) == %{id: "run-0", ticket_id: nil, ticket: nil, kind: nil, model: nil, effort: nil}
    end
  end

  test "a direct read of a provider stores one reading per window, with no run" do
    windows = %{
      "seven_day" => %{status: "allowed", utilization: 0.61, resets_at: ~U[2026-12-07 00:00:00Z]},
      "five_hour" => %{status: "rejected", utilization: 1.0, resets_at: ~U[2026-12-01 12:00:00Z]},
      :unknown => %{status: "allowed"}
    }

    assert UsageReadings.record_read("opencode-go", windows, @t0) == :ok

    assert [
             %{provider: "opencode-go", window: "five_hour", status: "rejected", utilization: 1.0, run: nil, received_at: @t0},
             %{provider: "opencode-go", window: "seven_day", status: "allowed", utilization: 0.61, resets_at: ~U[2026-12-07 00:00:00Z], run: nil}
           ] = RunStore.list_usage_readings()
  end

  test "a run's hook stores the readings with the run and passes every other message on" do
    test = self()
    on_message = UsageReadings.recording(fn message -> send(test, {:forwarded, message}) end, @run)

    on_message.({:usage_reading, reading()})
    on_message.({:agent_text, "hi"})

    assert_received {:forwarded, {:agent_text, "hi"}}
    refute_received {:forwarded, {:usage_reading, _reading}}
    assert [%{run: @run}] = RunStore.list_usage_readings()
  end

  test "the read API's shape" do
    assert UsageReadings.json(reading(%{run: @run})) == %{
             received_at: "2026-12-01T10:00:00.000000Z",
             provider: "anthropic",
             window: "five_hour",
             utilization: 0.4312,
             resets_at: "2026-12-01T14:00:00Z",
             status: "allowed",
             run: @run
           }

    assert %{resets_at: nil} = UsageReadings.json(reading(%{resets_at: nil}))
  end
end
