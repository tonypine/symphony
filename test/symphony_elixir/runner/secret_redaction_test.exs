defmodule SymphonyElixir.Runner.SecretRedactionTest do
  # The run's values are held for the whole runner.
  use ExUnit.Case, async: false

  alias SymphonyElixir.AgentTools.CodeStep
  alias SymphonyElixir.CommandOutput
  alias SymphonyElixir.PhaseSteps
  alias SymphonyElixir.PhaseSteps.{StepAnswer, Transcript}
  alias SymphonyElixir.QaAgent.StepPayload
  alias SymphonyElixir.RemoteRuns.Report
  alias SymphonyElixir.Runner.SecretRedaction
  alias SymphonyElixir.TestRunner
  alias SymphonyElixir.TicketEvents.Types

  setup do
    on_exit(fn -> SecretRedaction.hold([]) end)
  end

  defp values(held), do: SecretRedaction.values(Map.keys(held) ++ ["NONE"], &held[&1])
  defp hold(held), do: held |> values() |> SecretRedaction.hold()
  defp artifact(bytes, kind), do: %{"artifact" => Base.encode64(bytes), "artifact_meta" => %{"kind" => kind, "label" => "x", "extension" => ".log"}}

  test "a value is taken out as it is, and as JSON writes it, in a file that quotes the JSON too; one no one holds is none" do
    quoting = ~s(pass"word\\1)
    values = values(%{"KEY" => quoting, "EMPTY" => ""})
    in_file = Jason.encode!(%{"key" => quoting})

    assert SecretRedaction.redact("key=#{quoting}.", values) == "key=[redacted]."
    assert SecretRedaction.redact(in_file, values) == ~s({"key":"[redacted]"})
    assert SecretRedaction.redact(Jason.encode!(%{"read" => in_file}), values) == Jason.encode!(%{"read" => ~s({"key":"[redacted]"})})
    assert SecretRedaction.redact("nothing", values(%{})) == "nothing"
    # A value JSON cannot write is looked for as it is.
    assert SecretRedaction.redact("key=" <> <<255>> <> "tok-123456", values(%{"BYTES" => <<255>> <> "tok-123456"})) == "key=[redacted]"
  end

  test "a value that ends with a line break is taken out where it is printed without it" do
    values = values(%{"TOKEN" => "tok-123456\n", "WINDOWS" => "\twin-123456\r\n"})
    assert SecretRedaction.redact("token=tok-123456 (win-123456)\n", values) == "token=[redacted] ([redacted])\n"
  end

  test "of a value of several lines, each line printed apart is taken out, and the whole as one" do
    key = "-----BEGIN KEY-----\nMIIEvQIBADANBgkq\r\n\n  hkiG9w0BAQEF  \n-----END KEY-----\n"
    values = values(%{"KEY" => key})

    assert SecretRedaction.redact("key: #{key}", values) == "key: [redacted]\n"
    assert SecretRedaction.redact("1| MIIEvQIBADANBgkq\n2| hkiG9w0BAQEF\n", values) == "1| [redacted]\n2| [redacted]\n"
    assert SecretRedaction.redact(Jason.encode!(%{"key" => key}), values) == ~S({"key":"[redacted]\n"})
  end

  test "values that overlap leave no rest of either, and what stands in a value's place is not looked in again" do
    values = values(%{"FIRST" => "abcdefgh", "SECOND" => "efghijkl", "LONGER" => "abcdefgh-1", "WORD" => "redacted"})
    assert SecretRedaction.redact("abcdefghijkl, abcdefgh-1, abcdefgh", values) == "[redacted], [redacted], [redacte"
  end

  test "a secret too short to look for is left in a text, and named" do
    held = %{"FLAG" => " true\n", "TOKEN" => "tok-123456", "EMPTY" => "\n"}
    assert SecretRedaction.redact("true: tok-123456", values(held)) == "true: [redacted]"
    assert SecretRedaction.too_short(["FLAG", "TOKEN", "EMPTY", "NONE", "FLAG"], &held[&1]) == ["FLAG"]
  end

  test "a file that is not text is refused when it holds a value, and a request that carries one says why in its place" do
    hold(%{"TOKEN" => "tok-123456"})

    for start <- [<<0x89, "PNG\r\n", 0x1A, "\n">>, "%PDF-1.7\n", "PK" <> <<3, 4, 0, 0>>, <<255, 254>>] do
      assert SecretRedaction.check_file(start <> "seen") == :ok
      assert {:error, "it holds the value of one of the run's secrets, which cannot be taken out" <> _} = SecretRedaction.check_file(start <> "tok-123456")

      assert SecretRedaction.redact_request(artifact(start <> "seen", "screenshot")) == artifact(start <> "seen", "screenshot")
      assert %{"artifact" => instead, "artifact_meta" => %{"kind" => "file", "extension" => ".txt"}} = SecretRedaction.redact_request(artifact(start <> "tok-123456", "screenshot"))
      assert Base.decode64!(instead) =~ "This file is not here: it holds the value of one of the run's secrets"
    end

    assert SecretRedaction.check_file("é: tok-123456") == :ok
    assert SecretRedaction.redact_request(artifact("é: tok-123456", "log")) == artifact("é: [redacted]", "log")
  end

  test "a secret that is a common word changes no identifier, in a report, a transcript or a tool's arguments" do
    hold(%{"WORD" => "password"})
    result = %{"status" => "fail", "actual" => "the password field is empty"}

    payload = %{
      "step_id" => "password_reset",
      "returns_to" => "password_code",
      "failed_files" => ["test/password_test.exs"],
      "files_without_result" => ["test/password_b_test.exs"],
      "tests_without_result" => ["test/password_test.exs: resets a password"],
      "failed_then_skipped" => ["test/password_test.exs: resets a password"],
      "workspace_state" => "password",
      "tests_not_run" => [%{"file" => "a", "name" => "resets a password"}],
      "reason" => "no password",
      "result" => result
    }

    assert SecretRedaction.redact_request(%{reports: [%{type: "step.completed", seq: 1, payload: payload}]}) == %{
             "reports" => [
               %{
                 "type" => "step.completed",
                 "seq" => 1,
                 "payload" => %{payload | "reason" => "no [redacte", "result" => %{result | "actual" => "the [redacte field is empty"}}
               }
             ]
           }

    line = fn text -> ~s({"file":"lib/password.ex","text":"#{text}"}) end
    transcript = line.("read password") <> "\nno entry password\n"
    assert SecretRedaction.redact_request(artifact(transcript, "transcript")) == artifact(line.("read [redacte") <> "\nno entry [redacte\n", "transcript")
    assert SecretRedaction.redact_request(%{"payload" => %{"check_ids" => ["password_1"]}, "unknown" => ["password"]}) == %{"payload" => %{"check_ids" => ["password_1"]}, "unknown" => ["[redacte"]}
  end

  # Symphony refuses an event with an enum's value changed, and its whole batch.
  test "every enum of an event a runner or its agent records is sent as it is" do
    types = Enum.uniq(Report.reportable_types() ++ Enum.flat_map(Types.agent_run_kinds(), &Types.agent_types/1))
    keys = for type <- types, %{required: required, optional: optional} <- [Types.schema(type)], field <- required ++ optional, key <- enum_keys(field), uniq: true, do: key
    assert "outcome" in keys and "status" in keys
    # `why` is the words of a question too, and those may quote a secret.
    assert Enum.reject(keys, &SecretRedaction.exempt?/1) == ["why"]
  end

  defp enum_keys(%{type: "enum", name: name}), do: [name]
  defp enum_keys(%{type: "map", fields: fields}), do: Enum.flat_map(fields, &enum_keys/1)
  defp enum_keys(%{type: "list", item: item} = field), do: item |> Map.put_new(:name, field[:name]) |> enum_keys()
  defp enum_keys(%{type: "any_of", of: specs} = field), do: Enum.flat_map(specs, &enum_keys(Map.put_new(&1, :name, field[:name])))
  defp enum_keys(_field), do: []

  # The value stands at each place around the cut in turn. What is left of the text once the whole values are out
  # holds no part of one.
  test "a text cut on its way out never ends or starts in a part of a secret" do
    secret = "Zq7Xv9Kw3Rt5"
    hold(%{"TOKEN" => secret})
    tool_result = fn text -> Jason.encode!(%{type: "user", message: %{content: [%{type: "tool_result", tool_use_id: "1", content: text}]}}) <> "\n" end

    cuts = %{
      first: {60, &SecretRedaction.first_characters(&1, 60)},
      last: {-60, &SecretRedaction.last_characters(&1, 60)},
      last_bytes: {-60, &SecretRedaction.last_bytes(&1, 60)},
      # 164 bytes of two-byte characters at either end.
      output_head: {82, &CommandOutput.keep_head_and_tail(&1, 400)},
      output_tail: {-82, &CommandOutput.keep_head_and_tail(&1, 400)},
      step_reason: {300, &StepAnswer.reason/1},
      qa_reason: {4_000, &StepPayload.reason(&1).reason_detail},
      qa_answer: {1_500, &StepPayload.result(%{"status" => "fail", "expected" => "x", "actual" => &1}).actual},
      transcript: {500, &(&1 |> tool_result.() |> Transcript.lines() |> hd() |> Map.fetch!(:text))},
      failure_reason: {300, &PhaseSteps.failure_reason/1},
      command_error: {500, &(CodeStep.command_errors([%{runner: "x", reason: "x", lines: [&1]}]) |> List.last())},
      coverage_gap: {500, &hd(TestRunner.coverage_gap_lines(%{errors: [%{coverage_gap: true, lines: [&1]}]}, 1))}
    }

    for {name, {cut, cut_text}} <- cuts, offset <- -14..2 do
      at = if cut > 0, do: cut + offset, else: 200
      text = String.duplicate("é", at) <> secret <> String.duplicate("é", if(cut > 0, do: 5_000, else: -cut + offset))
      sent = SecretRedaction.redact_request(%{"text" => cut_text.(text)})["text"]
      parts = for size <- 3..12, start <- 0..(12 - size), do: String.slice(secret, start, size)
      refute String.contains?(sent, parts), "#{name} cut #{offset} from the value leaves a part of it: #{String.slice(sent, -40, 40)}"
    end
  end

  test "a command's whole output in a file the agent reads holds none of them" do
    hold(%{"TOKEN" => "tok-123456"})
    folder = Path.join(System.tmp_dir!(), "whole-output-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf(folder) end)
    path = CommandOutput.write_whole(%{answer_dir: folder}, "out.log", "token=tok-123456\nfailed\n")
    assert File.read!(path) == "token=[redacted]\nfailed\n"
  end

  # What a tool cut itself, or a cut no one thought of.
  test "a part of a secret left by a cut made elsewhere is taken out where the text was cut" do
    secret = "Zq7Xv9Kw3Rt5Bn2Mc8Lp4"
    hold(%{"TOKEN" => secret})
    {opening, closing} = {String.slice(secret, 0, 16), String.slice(secret, -16, 16)}

    for {cut, sent} <- [
          {"key #{opening}", "key [redacted]"},
          {"key #{opening}…", "key [redacted]…"},
          {"key #{opening}\n[... truncated ...]\n#{closing} read", "key [redacted]\n[... truncated ...]\n[redacted] read"},
          {"…#{closing} read", "…[redacted] read"},
          {"#{closing}: #{secret}", "[redacted]: [redacted]"},
          # No cut: it only begins as the value does.
          {"#{opening}-else read", "#{opening}-else read"}
        ] do
      assert SecretRedaction.redact_request(%{"text" => cut}) == %{"text" => sent}
      assert SecretRedaction.redact_request(artifact(cut, "log")) == artifact(sent, "log")
    end
  end

  test "ordinary words that are also parts of a secret stay" do
    address = "postgres://app:pw@localhost:5432/mayor_test"
    hold(%{"DATABASE_URL" => address})

    for text <- ["The test needs postgres", "It reads the database `mayor_test` first", "postgres… and mayor_test"] do
      assert SecretRedaction.redact_request(%{"text" => text}) == %{"text" => text}
    end

    assert SecretRedaction.redact_request(%{"text" => "connecting to #{String.slice(address, 0, 24)}…"}) == %{"text" => "connecting to [redacted]…"}
  end

  # Symphony refuses a report with a text over its limit, and the run ends.
  test "a text at its limit is still within it once a secret shorter than its marker is taken out" do
    for secret <- ["hunter", "日本語"] do
      hold(%{"PIN" => secret})
      text = String.duplicate("x", 4_000 - String.length(secret)) <> secret
      report = fn text -> %{"type" => "note", "seq" => 1, "at" => "2026-12-16T10:00:00.000Z", "payload" => %{"text" => text}} end
      assert {:error, _over} = Report.validate("run-1", [report.(text <> "x")])

      assert %{"reports" => [sent]} = SecretRedaction.redact_request(%{"reports" => [report.(text)]})
      refute sent["payload"]["text"] =~ secret
      assert {:ok, [_report]} = Report.validate("run-1", [sent])
    end
  end
end
