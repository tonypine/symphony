defmodule SymphonyElixir.RemoteRuns.RunTokenTest do
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.RemoteRuns.RunToken

  setup do
    :ok = RunStore.clear()
    on_exit(fn -> RunStore.clear() end)
  end

  test "a minted token opens its own run only, and Symphony keeps its digest, never the token" do
    {token, digest} = RunToken.mint("run-1")
    {other, _digest} = RunToken.mint("run-2")

    assert RunToken.verify("run-1", token) == :ok
    assert RunToken.verify("run-1", other) == :error
    assert RunToken.verify("run-3", token) == :error

    assert digest == :sha256 |> :crypto.hash(token) |> Base.encode16(case: :lower)
    assert RunStore.get_run_token_digest("run-1") == digest
    refute inspect(:mnesia.dirty_match_object({:symphony_run_store_totals, :_, :_})) =~ token
  end

  test "a revoked token opens nothing, and a token that is not a string is refused" do
    {token, _digest} = RunToken.mint("run-1")

    assert RunToken.revoke("run-1") == :ok
    assert RunToken.verify("run-1", token) == :error
    assert RunToken.verify("run-1", nil) == :error
  end
end
