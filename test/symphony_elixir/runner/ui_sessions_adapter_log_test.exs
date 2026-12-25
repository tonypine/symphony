defmodule SymphonyElixir.Runner.UiSessionsAdapterLogTest do
  # The run's secrets are held for the whole runner (`SecretRedaction.hold/1`): not beside other tests.
  use ExUnit.Case, async: false

  alias SymphonyElixir.Runner.{SecretRedaction, UiSessions}

  @secret "s3cr3t-adapter-log-value"

  setup do
    folder = Path.join(System.tmp_dir!(), "adapter-log-#{System.unique_integer([:positive])}")
    File.mkdir_p!(folder)
    SecretRedaction.hold([@secret])

    on_exit(fn ->
      SecretRedaction.hold([])
      File.rm_rf(folder)
    end)

    %{path: Path.join(folder, "adapter.log")}
  end

  test "the adapter's log is read with the run's secrets taken out", %{path: path} do
    File.write!(path, "2026-12-23T04:00:00Z request open id=3 app_crashed 12ms (#{@secret})\n")
    assert {:ok, read} = UiSessions.read_adapter_log(%{path: path, fetch: nil})
    assert read == "2026-12-23T04:00:00Z request open id=3 app_crashed 12ms ([redacted])\n"
  end

  test "a log not in the sandbox is read back from the host, redacted too, and one that cannot be says why", %{path: path} do
    fetch = fn "adapter.log" -> {:ok, "request look id=4 ok 30ms #{@secret}\n"} end
    assert UiSessions.read_adapter_log(%{path: path, fetch: fetch}) == {:ok, "request look id=4 ok 30ms [redacted]\n"}

    refused = fn "adapter.log" -> {:error, {:evidence_refused, 404, "no such file"}} end
    assert UiSessions.read_adapter_log(%{path: path, fetch: refused}) == {:error, "adapter.log: evidence refused 404: no such file"}

    File.mkdir_p!(path)
    assert UiSessions.read_adapter_log(%{path: path, fetch: nil}) == {:error, "adapter.log: illegal operation on a directory"}
  end
end
