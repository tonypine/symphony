defmodule SymphonyElixir.ClaudeCode.UsageTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.ClaudeCode.Usage

  @fixtures Path.expand("../../fixtures/claude_code_usage", __DIR__)

  # The signed-in answer in `signed_in.jsonl` was captured live on 2026-12-02 with Claude Code
  # 2.1.334 (`get_usage` with `skip_behaviors: true`, on a Max plan, the model's name replaced by
  # placeholders). That plan's answer holds `seven_day` alone; its other windows are `null`. The
  # lines before the answer in that file were added to test the skipping of other output.
  @captured_windows %{
    "seven_day" => %{status: "allowed", utilization: 0.61, resets_at: ~U[2026-12-07 16:00:00.404561Z]}
  }

  # Derived, not captured: the captured answer with its `null` windows filled in, so one answer
  # holds all four windows.
  @four_windows %{
    "five_hour" => %{status: "allowed", utilization: 0.37, resets_at: ~U[2026-12-02 10:00:00.000000Z]},
    "seven_day" => %{status: "allowed", utilization: 0.61, resets_at: ~U[2026-12-07 16:00:00.404561Z]},
    "seven_day_opus" => %{status: "rejected", utilization: 1.0, resets_at: ~U[2026-12-07 16:00:00.000000Z]},
    "seven_day_sonnet" => %{status: "allowed", utilization: 0.03, resets_at: ~U[2026-12-06 12:00:00.000000Z]}
  }

  # The `response` of the CLI's control response, as `signed_in.jsonl` holds it.
  defp signed_in_answer do
    {:ok, %{"response" => %{"response" => answer}}} =
      Path.join(@fixtures, "signed_in.jsonl") |> File.read!() |> String.split("\n", trim: true) |> List.last() |> Jason.decode()

    answer
  end

  defp four_window_answer do
    update_in(signed_in_answer(), ["rate_limits"], fn rate_limits ->
      Map.merge(rate_limits, %{
        "five_hour" => %{"utilization" => 37.0, "resets_at" => "2026-12-02T10:00:00.000000+00:00"},
        "seven_day_opus" => %{"utilization" => 100.0, "resets_at" => "2026-12-07T16:00:00.000000+00:00"},
        "seven_day_sonnet" => %{"utilization" => 3.0, "resets_at" => "2026-12-06T12:00:00.000000+00:00"}
      })
    end)
  end

  defp answering(response) do
    test = self()

    fn command, request, opts ->
      send(test, {:requested, command, request, opts})
      response
    end
  end

  # A stand-in for the claude CLI: it saves the request it is sent, answers with a fixture (its
  # `REQUEST_ID` replaced by the request's id), then waits for its input to close, as the CLI does.
  defp fake_cli(context, body) do
    dir = Path.join(System.tmp_dir!(), "claude-usage-test-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)

    script = Path.join(dir, "fake-claude")
    File.write!(script, "#!/bin/sh\n" <> String.replace(body, "REQUEST_FILE", Path.join(dir, "request.json")))
    File.chmod!(script, 0o755)
    Map.merge(context, %{script: script, request_file: Path.join(dir, "request.json")})
  end

  defp answering_with(fixture) do
    """
    IFS= read -r line
    printf '%s\\n' "$line" > REQUEST_FILE
    printf '%s\\n' "$*" >> REQUEST_FILE
    id=$(printf '%s' "$line" | sed 's/.*"request_id":"\\([^"]*\\)".*/\\1/')
    sed "s/REQUEST_ID/$id/g" #{Path.join(@fixtures, fixture)}
    IFS= read -r rest
    """
  end

  describe "read/1 with the outside call swapped" do
    test "returns the four windows from the CLI's usage answer, with no Claude run in progress" do
      assert Usage.read(request_fun: answering({:ok, four_window_answer()})) == {:ok, @four_windows}

      assert_received {:requested, "claude", %{"type" => "control_request", "request_id" => "symphony-usage-" <> _id, "request" => request}, _opts}
      assert request == %{"subtype" => "get_usage", "skip_behaviors" => true}
    end

    test "reads the live-captured signed-in answer: its null windows are left out" do
      assert Usage.read(request_fun: answering({:ok, signed_in_answer()})) == {:ok, @captured_windows}
    end

    test "returns only the windows a partial answer holds" do
      answer = put_in(signed_in_answer(), ["rate_limits"], %{"five_hour" => %{"utilization" => 12, "resets_at" => "2026-12-02T10:00:00Z"}, "seven_day" => nil})

      assert Usage.read(request_fun: answering({:ok, answer})) ==
               {:ok, %{"five_hour" => %{status: "allowed", utilization: 0.12, resets_at: ~U[2026-12-02 10:00:00Z]}}}
    end

    test "a failed call, a raising one and an exiting one are errors" do
      assert Usage.read(request_fun: answering({:error, :timeout})) == {:error, :timeout}
      assert {:error, %RuntimeError{message: "boom"}} = Usage.read(request_fun: fn _command, _request, _opts -> raise "boom" end)
      assert Usage.read(request_fun: fn _command, _request, _opts -> exit(:gone) end) == {:error, {:exit, :gone}}
    end

    test "with no request function, the app env's (offline in tests) is used" do
      assert Usage.read() == {:error, :rate_limits_unavailable}
    end
  end

  describe "parse/1" do
    test "reads the answer decoded or as JSON text" do
      assert Usage.parse(Jason.encode!(four_window_answer())) == {:ok, @four_windows}
      assert Usage.parse(Jason.encode!(signed_in_answer())) == {:ok, @captured_windows}
    end

    test "a utilization outside the documented 0-100 leaves its window out, and is an error when none is left" do
      in_range = %{"utilization" => 100, "resets_at" => "2026-12-05T08:00:00Z"}
      above = %{"utilization" => 130, "resets_at" => "2026-12-02T10:00:00Z"}
      below = %{"utilization" => -5, "resets_at" => "2026-12-05T08:00:00Z"}

      assert Usage.parse(%{"rate_limits" => %{"five_hour" => above, "seven_day" => in_range}}) ==
               {:ok, %{"seven_day" => %{status: "rejected", utilization: 1.0, resets_at: ~U[2026-12-05 08:00:00Z]}}}

      assert Usage.parse(%{"rate_limits" => %{"five_hour" => above, "seven_day" => below}}) == {:error, :invalid_body}
    end

    test "an answer it can't read is an error, and an unreadable window is left out" do
      assert Usage.parse("not json") == {:error, :invalid_body}
      assert Usage.parse(%{"rate_limits" => %{}}) == {:error, :invalid_body}
      assert Usage.parse(%{"rate_limits" => %{"five_hour" => %{"utilization" => "37", "resets_at" => "2026-12-02T10:00:00Z"}}}) == {:error, :invalid_body}
      assert Usage.parse(%{"rate_limits" => %{"five_hour" => %{"utilization" => 37, "resets_at" => "tomorrow"}}}) == {:error, :invalid_body}
      assert Usage.parse(%{"rate_limits" => nil}) == {:error, :invalid_body}
      assert Usage.parse([]) == {:error, :invalid_body}

      assert {:ok, windows} =
               Usage.parse(%{"rate_limits" => %{"five_hour" => %{"utilization" => nil, "resets_at" => nil}, "seven_day" => %{"utilization" => 50, "resets_at" => "2026-12-05T08:00:00Z"}}})

      assert Map.keys(windows) == ["seven_day"]
    end

    # The live answer names its model by a placeholder; these give it a real model id.
    defp scoped_to(answer, model_id) do
      update_in(answer, ["rate_limits", "limits"], fn limits ->
        Enum.map(limits, fn
          %{"kind" => "weekly_scoped"} = limit -> put_in(limit, ["scope", "model", "id"], model_id)
          limit -> limit
        end)
      end)
    end

    test "a per-model weekly limit is read as its family's weekly window, beside the all-models week" do
      scoped = %{status: "allowed", utilization: 0.71, resets_at: ~U[2026-12-07 16:00:00.404794Z]}

      assert Usage.parse(scoped_to(signed_in_answer(), "claude-opus-4-5")) == {:ok, Map.put(@captured_windows, "seven_day_opus", scoped)}
      assert Usage.parse(scoped_to(signed_in_answer(), "claude-fable-5-2")) == {:ok, Map.put(@captured_windows, "seven_day_fable", scoped)}

      # A model that names no family (the capture's placeholder) adds no window.
      for model_id <- ["<model id>", "claude", "4-5", nil] do
        assert Usage.parse(scoped_to(signed_in_answer(), model_id)) == {:ok, @captured_windows}
      end
    end

    test "a family named by both a window and a scoped limit keeps the higher utilization" do
      answer =
        four_window_answer()
        |> update_in(["rate_limits", "limits"], fn limits ->
          limits ++
            [
              %{"kind" => "weekly_scoped", "percent" => 71, "resets_at" => "2026-12-07T16:00:00Z", "scope" => %{"model" => %{"id" => "claude-opus-4-5"}}},
              %{"kind" => "weekly_scoped", "percent" => 50, "resets_at" => "2026-12-06T12:00:00Z", "scope" => %{"model" => %{"id" => "claude-sonnet-4-5"}}},
              %{"kind" => "weekly_scoped", "percent" => 140, "resets_at" => "2026-12-06T12:00:00Z", "scope" => %{"model" => %{"id" => "claude-haiku-4-5"}}}
            ]
        end)

      assert {:ok, windows} = Usage.parse(answer)
      assert windows["seven_day_opus"] == @four_windows["seven_day_opus"]
      assert windows["seven_day_sonnet"] == %{status: "allowed", utilization: 0.5, resets_at: ~U[2026-12-06 12:00:00Z]}
      refute Map.has_key?(windows, "seven_day_haiku")
    end

    test "a limits list that isn't a list is ignored" do
      assert Usage.parse(put_in(signed_in_answer(), ["rate_limits", "limits"], %{})) == {:ok, @captured_windows}
    end

    test "an answer without a plan login says so" do
      assert Usage.parse(%{"rate_limits_available" => false, "rate_limits" => nil}) == {:error, :rate_limits_unavailable}
    end
  end

  describe "default_request/1" do
    @qa_env %{"SYMPHONY_BAR_QA_ROOT" => "/tmp/qa-root", "SYMPHONY_QA_OPENROUTER_URL" => "http://127.0.0.1:4999/api"}

    test "in QA mode the read is answered locally, without starting a Claude process" do
      request = Usage.default_request(@qa_env)
      # A command that does not exist: the answer comes without running anything.
      assert {:ok, answer} = request.("/no/such/claude", Usage.control_request("r1"), [])
      assert {:ok, %{"five_hour" => %{utilization: 0.3}, "seven_day" => %{utilization: 0.61}} = windows} = Usage.parse(answer)
      assert Map.keys(windows) == ["five_hour", "seven_day"]
      assert Usage.read(request_fun: request, command: "/no/such/claude") == {:ok, windows}
    end

    test "outside QA mode it is the CLI call" do
      assert Usage.default_request(%{}) == (&Usage.request/3)
    end
  end

  describe "request/3 against a stand-in CLI" do
    setup context do
      fake_cli(context, answering_with(context[:fixture] || "signed_in.jsonl"))
    end

    test "sends the get_usage control request on stream-json and reads the matching answer past other lines", %{script: script, request_file: request_file} do
      assert Usage.read(request_fun: &Usage.request/3, command: script) == {:ok, @captured_windows}
      refute_received {_port, {:data, _data}}
      refute_received {_port, {:exit_status, _status}}

      [request_line, args_line] = request_file |> File.read!() |> String.split("\n", trim: true)
      assert %{"type" => "control_request", "request" => %{"subtype" => "get_usage", "skip_behaviors" => true}} = Jason.decode!(request_line)
      assert args_line == "-p --input-format stream-json --output-format stream-json --verbose"
    end

    @tag fixture: "signed_out.jsonl"
    test "a CLI not signed in to a plan is an error", %{script: script} do
      assert Usage.read(request_fun: &Usage.request/3, command: script) == {:error, :rate_limits_unavailable}
    end

    @tag fixture: "refused.jsonl"
    test "a CLI that refuses the request is an error", %{script: script} do
      assert Usage.read(request_fun: &Usage.request/3, command: script) ==
               {:error, {:control_error, "Unsupported control request subtype: get_usage"}}
    end

    @tag fixture: "malformed.jsonl"
    test "a control response without an answer is an error", %{script: script} do
      assert Usage.read(request_fun: &Usage.request/3, command: script) == {:error, :invalid_body}
    end
  end

  describe "request/3 when the CLI does not answer" do
    test "a CLI that exits first is an error with its status", context do
      %{script: script} = fake_cli(context, "IFS= read -r line\necho 'session hook output'\nexit 3\n")
      assert Usage.read(request_fun: &Usage.request/3, command: script) == {:error, {:exit_status, 3}}
    end

    test "a CLI that never answers times out", context do
      %{script: script} = fake_cli(context, "IFS= read -r line\nIFS= read -r rest\n")
      assert Usage.read(request_fun: &Usage.request/3, command: script, timeout_ms: 100) == {:error, :timeout}
    end

    test "a crash while it runs the CLI is an error, not an exit of the caller", context do
      %{script: script} = fake_cli(context, "IFS= read -r line\n")
      # A request that can't be encoded raises inside the task that owns the CLI's port.
      unencodable = Map.put(Usage.control_request("r1"), "bad", {:not, :json})

      assert {:error, %Protocol.UndefinedError{}} = Usage.request(script, unencodable, [])
      assert Process.alive?(self())
    end

    test "a missing CLI is an error" do
      missing = Path.join(System.tmp_dir!(), "no-such-claude-#{System.unique_integer([:positive])}")
      assert Usage.request(missing, Usage.control_request("r1"), []) == {:error, {:command_not_found, missing}}
    end
  end

  test "names its provider and formats each reason for the log" do
    assert Usage.provider() == "anthropic"

    assert Usage.format_reason(:rate_limits_unavailable) == "Claude Code is not signed in to a Claude plan"
    assert Usage.format_reason(:invalid_body) == "unexpected usage answer"
    assert Usage.format_reason(:timeout) == "Claude Code did not answer in time"
    assert Usage.format_reason({:command_not_found, "claude"}) == "claude was not found"
    assert Usage.format_reason({:exit_status, 1}) == "Claude Code exited with status 1 before answering"
    assert Usage.format_reason({:control_error, "no"}) == "Claude Code refused the usage request: no"
    assert Usage.format_reason(%RuntimeError{message: "boom"}) == "boom"
    assert Usage.format_reason({:exit, :gone}) == "{:exit, :gone}"
  end
end
