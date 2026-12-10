defmodule SymphonyElixir.RemoteRuns.TransferLimitsTest do
  use ExUnit.Case, async: false

  alias SymphonyElixir.RemoteRuns.TransferLimits

  test "a report carrying the largest artifact a remote run keeps stays under Cloudflare's 100 MB" do
    largest = TransferLimits.artifact_max_bytes(1_000_000_000)
    report = div(largest * 4, 3) + 4 + TransferLimits.envelope_bytes()
    assert report <= TransferLimits.body_max_bytes()
    assert TransferLimits.body_max_bytes() < TransferLimits.request_max_bytes()
    assert TransferLimits.request_max_bytes() == 100_000_000
    # One byte more would not fit.
    assert div((largest + 3) * 4, 3) + 4 + TransferLimits.envelope_bytes() > TransferLimits.body_max_bytes()

    # A smaller configured limit is kept as it is.
    assert TransferLimits.artifact_max_bytes(26_214_400) == 26_214_400
    assert TransferLimits.artifact_max_bytes() == 26_214_400
  end

  test "a long answer waits and keeps alive well under Cloudflare's 100 s" do
    assert TransferLimits.response_wait_ms() == 60_000
    assert TransferLimits.keep_alive_ms() == 20_000
    assert TransferLimits.response_wait_ms() < 100_000
    # The command stream sends a keep-alive well within the same 100 s.
    assert SymphonyElixirWeb.AgentCommandStreamController.keep_alive_ms() == 15_000
  end

  test "the waits are set for a test through the application's environment" do
    Application.put_env(:symphony_elixir, :run_api_response_wait_ms, 5)
    Application.put_env(:symphony_elixir, :run_api_keep_alive_ms, 6)

    on_exit(fn ->
      Application.delete_env(:symphony_elixir, :run_api_response_wait_ms)
      Application.delete_env(:symphony_elixir, :run_api_keep_alive_ms)
    end)

    assert {TransferLimits.response_wait_ms(), TransferLimits.keep_alive_ms()} == {5, 6}
  end
end
