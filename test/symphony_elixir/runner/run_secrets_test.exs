defmodule SymphonyElixir.Runner.RunSecretsTest do
  @moduledoc "What Symphony gets of a run whose app, checks and agent printed a secret, through the runner's own pieces."
  # The run's values are held for the whole runner.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias SymphonyElixir.Config.Schema.Phases.Step
  alias SymphonyElixir.PhaseSteps
  alias SymphonyElixir.PhaseSteps.RemoteSink
  alias SymphonyElixir.RemoteRuns.TicketContext
  alias SymphonyElixir.RepoManifest
  alias SymphonyElixir.RepoManifest.Product
  alias SymphonyElixir.RepoManifest.Product.{App, Ui}
  alias SymphonyElixir.Runner.{Mcp, QaEvidence, ReportBuffer, RunApiClient, SecretRedaction, UiSessions}
  alias SymphonyElixir.UiDriver.FakeAdapter.FixtureApp
  alias SymphonyElixir.UiDriver.Session

  @secret "tok-123/with\"quote"

  setup do
    unique = System.unique_integer([:positive])
    root = Path.join(System.tmp_dir!(), "run-secrets-#{unique}")
    File.mkdir_p!(root)
    buffer = :"secrets_buffer_#{unique}"
    client = :"secrets_client_#{unique}"
    test = self()

    plug = fn conn ->
      {:ok, raw, conn} = Plug.Conn.read_body(conn)
      body = Jason.decode!(raw)
      send(test, {:sent, conn.request_path, body})

      answer =
        case body do
          %{"reports" => reports} -> %{"applied_through" => List.last(reports)["seq"]}
          _tool_or_question -> %{"question_id" => "q-1", "content" => [], "isError" => false}
        end

      Req.Test.json(conn, answer)
    end

    start_supervised!({ReportBuffer, directory: Path.join(root, "buffer"), name: buffer, on_append: fn -> RunApiClient.flush(client) end})
    api = [api_url: "https://symphony.test/run-api/run-1", run_token: fn -> "token" end, on_stop: &send(test, {:refused, &1}), req_options: [plug: plug]]
    start_supervised!({RunApiClient, [name: client, buffer: buffer] ++ api})

    SecretRedaction.hold(SecretRedaction.values(["TOKEN"], fn "TOKEN" -> @secret end))

    on_exit(fn ->
      SecretRedaction.hold([])
      File.rm_rf(root)
    end)

    context = %{run_id: "run-1", identifier: "TP-1", report_buffer: buffer, run_api: client, ticket_context: TicketContext.empty()}
    %{root: root, context: context}
  end

  # Every request Symphony got, with the files the reports carry.
  defp sent(context) do
    :ok = RunApiClient.await_delivered(context.context.run_api, 5_000)
    requests()
  end

  defp requests do
    receive do
      {:sent, path, body} -> [{path, body} | requests()]
    after
      0 -> []
    end
  end

  defp files(requests) do
    for {_path, %{"reports" => reports}} <- requests,
        %{"artifact" => file, "artifact_meta" => meta} when is_binary(file) <- reports,
        do: {meta["label"], Base.decode64!(file)}
  end

  test "a step's question quotes its output, and its output and transcript are files", context do
    step = %Step{id: "tests", title: "Tests", mode: "machine", no_result_limit: 2}
    output = "connecting with #{@secret}\n"
    request = PhaseSteps.question(step, context.context, output)
    assert request.why =~ "tok-123"
    assert {:ok, "q-1"} = RemoteSink.ask_question(context.context, request, "tests")

    [kept] = RemoteSink.keep_artifact(context.context, output, %{kind: "step_output", label: "Tests output", extension: ".log"})
    line = Jason.encode!(%{kind: "result", text: output}) <> "\n"
    [said] = RemoteSink.keep_artifact(context.context, line, %{kind: "transcript", label: "Code transcript", extension: ".ndjson"})
    failed = %{step_id: "tests", title: "Tests", mode: "machine", outcome: "failed", returns_to: "code", reason: "refused #{@secret}"}
    RemoteSink.record_event(context.context, "step.completed", failed, artifacts: [kept])
    RemoteSink.record_event(context.context, "note", %{text: "x"}, artifacts: [said])
    binary = %{kind: "file", label: "core.bin", extension: ".bin"}
    capture_log(fn -> assert RemoteSink.keep_artifact(context.context, <<255>> <> @secret, binary) == [] end)

    requests = sent(context)
    assert [{_path, %{"why" => why}}] = for({path, _body} = request <- requests, path =~ "questions", do: request)
    assert why =~ "The last lines it printed: connecting with [redacted]"
    assert {"Tests output", "connecting with [redacted]\n"} in files(requests)
    assert [{"Code transcript", said}] = Enum.filter(files(requests), &(elem(&1, 0) == "Code transcript"))
    assert Jason.decode!(said) == %{"kind" => "result", "text" => "connecting with [redacted]\n"}
    refute inspect(requests, limit: :infinity, printable_limit: :infinity) =~ "tok-123"
    notes = for {_path, %{"reports" => reports}} <- requests, %{"type" => "note", "payload" => %{"text" => text}} <- reports, do: text
    assert Enum.any?(notes, &(&1 =~ "core.bin could not be kept: it holds the value of one of the run's secrets"))

    # The runner's own record is what was said.
    assert %{"payload" => %{"reason" => "refused " <> @secret}} = Enum.find(ReportBuffer.journal(context.context.report_buffer), &(&1["type"] == "step.completed"))
  end

  test "a QA pass's app log, a copy of it and a report that quotes it, kept by a verdict or by the agent", context do
    evidence = Path.join(context.root, "evidence")
    fake = FixtureApp.start(evidence_directory: evidence)

    open_session = fn _product ->
      {:ok, session} = Session.open(fake.connect)
      {:ok, %{session: session, adapter: "web-fake", capabilities: Session.hello(session).capabilities}}
    end

    start = %{"run" => "echo \"token=$TOKEN\"; touch up; while [ ! -f quit ]; do sleep 0.05; done; exit 9", "source" => "package.json"}
    app = %App{start: start, foreground: true, ready: "test -f up", secrets: ["TOKEN"]}
    web = %Product{name: "Web", kind: :frontend, platform: :web, ui: %Ui{target: %{base_url: "http://app.test"}}, app: app}
    keep = &RemoteSink.keep_ui_evidence(context.context, &1)
    options = [manifest: %RepoManifest{version: 6, products: [web]}, workspace: context.root, evidence_directory: evidence, open_session: open_session, keep_evidence: keep]
    {:ok, pass} = UiSessions.start_link(options ++ [secrets: fn "TOKEN" -> @secret end])
    assert %{"success" => true} = UiSessions.call_tool(pass, "ui_start_app", %{"window" => %{"width" => 1280, "height" => 800}})
    File.write!(Path.join(context.root, "quit"), "")
    crashed_log = await_crash(pass)

    [raw] = Path.wildcard(Path.join(QaEvidence.log_folder(evidence), "app-Web.log"))
    assert File.read!(raw) =~ "tok-123"
    refute File.read!(Path.join(evidence, crashed_log)) =~ "tok-123"
    File.cp!(raw, Path.join(evidence, "notes.md"))
    File.write!(Path.join(evidence, "report.json"), Jason.encode!(%{"printed" => @secret}))
    finding = %{"step" => "Open", "actual" => "it quit, saying #{@secret}", "expected" => "it runs", "evidence" => ["notes.md"]}
    assert %{"success" => true} = UiSessions.call_tool(pass, "qa_verdict", %{"verdict" => "fail", "findings" => [finding]})
    assert %{kept: ["report.json"]} = UiSessions.keep_files(pass, ["report.json"])
    assert %{"success" => true} = UiSessions.call_tool(pass, "ui_keep_file", %{"path" => Path.join(evidence, "notes.md")})
    # Not text, so the secret can't be taken out of it: refused, naming the file.
    File.write!(Path.join(evidence, "store.bin"), <<0, @secret::binary>>)
    assert %{"success" => false, "output" => refused} = UiSessions.call_tool(pass, "ui_keep_file", %{"path" => Path.join(evidence, "store.bin")})
    assert refused =~ "store.bin is not kept: "

    requests = sent(context)
    files = files(requests)
    assert {"app-Web.log", "token=[redacted]\n"} in files
    assert {"notes.md", "token=[redacted]\n"} in files
    assert {"report.json", ~s({"printed":"[redacted]"})} in files
    refute inspect([requests, files], limit: :infinity, printable_limit: :infinity) =~ "tok-123"
  end

  defp await_crash(pass) do
    %{"output" => output} = UiSessions.call_tool(pass, "ui_app_status", %{})

    case Jason.decode!(output) do
      %{"state" => "crashed", "crash_reports" => [log]} -> log
      _running -> Process.sleep(20) && await_crash(pass)
    end
  end

  test "a tool's arguments and the files the ledger tool attaches; one that is not text is refused when it holds a secret", context do
    options = [run_api: context.context.run_api, report_buffer: context.context.report_buffer, workspace: context.root]
    forward = Mcp.session_options(%{"run_id" => "run-1", "manifest" => %{"version" => 5}}, "code", options)[:forward_tool]
    [log, picture] = for name <- ["copy.txt", "shown.png"], do: Path.join(context.root, name)
    png = <<0x89, "PNG\r\n", 0x1A, "\n", 0, 255>>
    File.write!(log, "token=#{@secret}\n")
    File.write!(picture, png)
    record = %{"type" => "note", "payload" => %{"text" => "It printed #{@secret}"}, "artifacts" => [log, picture]}

    forward.("ticket_record", record)
    assert [{_path, %{"payload" => %{"text" => "It printed [redacted]"}, "artifact_files" => [%{"name" => "copy.txt", "bytes" => sent}, %{"bytes" => sent_picture}]}}] = requests()
    assert Base.decode64!(sent) == "token=[redacted]\n"
    assert Base.decode64!(sent_picture) == png

    File.write!(picture, png <> @secret)
    assert %{"success" => false, "output" => output} = forward.("ticket_record", record)
    assert %{"reason" => "invalid_artifact", "path" => ^picture, "message" => message} = Jason.decode!(output)["error"]
    assert message =~ "it holds the value of one of the run's secrets"
    assert requests() == []
  end
end
