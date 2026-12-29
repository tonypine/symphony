defmodule SymphonyElixir.Linear.ReachabilityTest do
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.Linear.RateLimit

  @now_ms 1_790_000_000_000
  @query "query Viewer { viewer { id } }"
  @timeout %Req.TransportError{reason: :timeout}
  @no_answer {:error, {:linear_api_request, @timeout}}

  # Both gates are shared by the whole node, and this module's clock is not the real one.
  setup do
    RateLimit.reset()

    on_exit(fn ->
      RateLimit.reset()
      Reachability.reset()
    end)

    write_workflow_file!(Workflow.workflow_file_path(), tracker_api_token: "token", tracker_endpoint: "http://127.0.0.1:9/graphql")
    :ok
  end

  test "after two requests without an answer, the others fail at once and one goes out every half minute" do
    log =
      capture_log(fn ->
        assert request(@now_ms, {:error, @timeout}) == {@no_answer, :sent}
        # One lost answer says nothing about the next request.
        assert request(@now_ms, {:error, @timeout}) == {@no_answer, :sent}
      end)

    assert log =~ "Linear can't be reached; its requests are refused at once"

    assert request(@now_ms, answer(200)) == {@no_answer, :not_sent}
    assert request(@now_ms + 29_999, answer(200)) == {@no_answer, :not_sent}

    capture_log(fn -> assert request(@now_ms + 30_000, {:error, @timeout}) == {@no_answer, :sent} end)
    assert request(@now_ms + 59_999, answer(200)) == {@no_answer, :not_sent}

    log =
      capture_log([level: :info], fn ->
        assert request(@now_ms + 60_000, answer(200)) == {{:ok, %{"data" => %{}}}, :sent}
      end)

    assert log =~ "Linear answers again; its requests go out"
    assert request(@now_ms + 60_001, answer(200)) == {{:ok, %{"data" => %{}}}, :sent}
  end

  test "an answer between two lost ones keeps the way open, an error status included" do
    capture_log(fn ->
      assert {@no_answer, :sent} = request(@now_ms, {:error, @timeout})
      assert {{:error, {:linear_api_status, 503, _body}}, :sent} = request(@now_ms, answer(503))
      assert {@no_answer, :sent} = request(@now_ms, {:error, @timeout})
    end)

    assert {{:ok, _body}, :sent} = request(@now_ms, answer(200))
  end

  test "one caller finds out whether Linear is back; the ones beside it are refused" do
    assert Reachability.record_no_answer(@timeout, @now_ms) == :ok
    assert Reachability.record_no_answer(@timeout, @now_ms) == :unreachable
    refused_until_ms = @now_ms + 30_000

    assert Reachability.check(refused_until_ms) == :ok
    assert Reachability.check(refused_until_ms) == @no_answer
    # A caller that read the refusal before the first one took its place.
    assert Reachability.claim_request_for_test(refused_until_ms, refused_until_ms) == @no_answer
  end

  defp request(now_ms, response) do
    parent = self()

    request_fun = fn _payload, _headers ->
      send(parent, :sent)
      response
    end

    result = Client.graphql(@query, %{}, request_fun: request_fun, now_ms_fun: fn -> now_ms end)

    receive do
      :sent -> {result, :sent}
    after
      0 -> {result, :not_sent}
    end
  end

  defp answer(status), do: {:ok, %{status: status, headers: %{}, body: %{"data" => %{}}}}
end
