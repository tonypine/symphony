defmodule SymphonyElixir.Harnesses.EventStreamUsageLimitTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.ClaudeCode.AppServer
  alias SymphonyElixir.Harnesses.EventStream

  @fallback_refusal ~s|{"type":"result","subtype":"success","is_error":true,"result":"API Error: Request rejected (429) · OpenCode Go usage limit reached (weekly, resets in 15h 11m).","session_id":"sess-1"}|
  @claude_rejection ~s({"type":"rate_limit_event","rate_limit_info":{"status":"rejected","resetsAt":1759528800,"rateLimitType":"five_hour","utilization":1.0},"session_id":"sess-1"})

  defp read(lines, provider) do
    script = Enum.map_join(lines, "; ", &"printf '%s\\n' '#{&1}'") <> "; exit 1"
    port = Port.open({:spawn_executable, "/bin/sh"}, [:binary, :exit_status, {:line, 4096}, args: ["-c", script]])
    EventStream.read(port, fn _event -> :ok end, 10_000, 0, parse: &AppServer.parse_event/1, provider: provider, label: "Claude")
  end

  test "a usage limit in the result text of a run on a fallback provider is that provider's, with its own reset" do
    before = DateTime.utc_now()

    assert {:error, {:usage_limited, info}} = read([@fallback_refusal], "opencode-go")
    assert %{provider: "opencode-go", window: "seven_day", source: :result_text, resets_at: %DateTime{} = resets_at} = info

    assert DateTime.diff(resets_at, before) in (15 * 3600 + 11 * 60)..(15 * 3600 + 11 * 60 + 10)
  end

  test "a limit hit that names a usage window is sent on as a usage reading with its status; another limit is not" do
    per_minute = ~s({"type":"rate_limit_event","rate_limit_info":{"status":"exceeded","rateLimitType":"per_minute","utilization":1.05},"session_id":"sess-1"})

    stream_messages([per_minute])
    refute_received {:message, {:usage_reading, _reading}}

    stream_messages([@claude_rejection])
    assert_received {:message, {:usage_reading, reading}}
    assert %{provider: "anthropic", window: "five_hour", status: "rejected", utilization: 1.0, run: nil} = reading
    assert reading.resets_at == ~U[2025-10-03 22:00:00Z]
  end

  defp stream_messages(lines) do
    test = self()
    script = Enum.map_join(lines, "; ", &"printf '%s\\n' '#{&1}'") <> "; exit 1"
    port = Port.open({:spawn_executable, "/bin/sh"}, [:binary, :exit_status, {:line, 4096}, args: ["-c", script]])

    ExUnit.CaptureLog.capture_log(fn ->
      EventStream.read(port, &send(test, {:message, &1}), 10_000, 0, parse: &AppServer.parse_event/1, provider: "openrouter", label: "Claude")
    end)
  end

  test "the Claude subscription's own rejection stays Anthropic's whatever provider the run is on" do
    assert {:error, {:usage_limited, %{provider: "anthropic", window: "five_hour", source: :rate_limit_event}}} =
             read([@claude_rejection, @fallback_refusal], "openrouter")
  end

  test "each read names its token counts, which start from zero, with a series of its own" do
    usage = ~s({"type":"assistant","message":{"id":"msg-1","usage":{"input_tokens":3,"output_tokens":2}},"session_id":"sess-1"})
    series = fn -> usage_series_of_read([usage]) end

    assert [first | _] = series.()
    assert [second | _] = series.()
    assert is_integer(first) and is_integer(second) and first != second
  end

  defp usage_series_of_read(lines) do
    test = self()
    script = Enum.map_join(lines, "; ", &"printf '%s\\n' '#{&1}'") <> "; exit 1"
    port = Port.open({:spawn_executable, "/bin/sh"}, [:binary, :exit_status, {:line, 4096}, args: ["-c", script]])

    ExUnit.CaptureLog.capture_log(fn ->
      EventStream.read(port, &send(test, {:message, &1}), 10_000, 0, parse: &AppServer.parse_event/1, provider: "anthropic", label: "Claude")
    end)

    receive_series([])
  end

  defp receive_series(acc) do
    receive do
      {:message, {:token_usage, %{usage_series: series}}} -> receive_series([series | acc])
      {:message, _other} -> receive_series(acc)
    after
      0 -> Enum.reverse(acc)
    end
  end
end
