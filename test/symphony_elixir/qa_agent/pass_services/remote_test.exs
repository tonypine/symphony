defmodule SymphonyElixir.QaAgent.PassServices.RemoteTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.QaAgent.PassServices.Remote
  alias SymphonyElixir.Runner.ReportBuffer

  setup do
    root = Path.join(System.tmp_dir!(), "pass-services-remote-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf(root) end)
    %{root: root, context: %{run_id: "run-2", pass_file: Path.join([root, "state", "qa-pass.term"]), ticket_context: %{interrupted_run: %{run_id: "run-1"}, artifact_max_bytes: 1_000_000}}}
  end

  test "keeps where the pass stands in its file, and a restart of the same or an interrupted run goes on", %{context: context} do
    assert Remote.get_pass(context) == nil
    assert :ok = Remote.put_pass(context, %{run_id: "run-2", next: "walk"})
    assert Remote.get_pass(context) == %{run_id: "run-2", next: "walk"}
    assert :ok = Remote.delete_pass(context)
    assert :ok = Remote.delete_pass(context)
    assert Remote.get_pass(context) == nil

    File.write!(context.pass_file, "not a term")
    assert Remote.get_pass(context) == nil
    File.write!(context.pass_file, :erlang.term_to_binary([:not, :a, :map]))
    assert Remote.get_pass(context) == nil

    assert Remote.restart_interrupted?(context, "run-2")
    assert Remote.restart_interrupted?(context, "run-1")
    refute Remote.restart_interrupted?(context, "run-0")
  end

  test "a file that cannot be removed is said", %{context: context} do
    File.mkdir_p!(context.pass_file)
    assert {:error, _reason} = Remote.delete_pass(context)
  end

  test "keeps the Gallery's pictures as the pass's evidence", %{root: root, context: context} do
    buffer = :"remote_services_buffer_#{System.unique_integer([:positive])}"
    start_supervised!({ReportBuffer, directory: Path.join(root, "buffer"), name: buffer})
    File.mkdir_p!(Path.join(root, "qa-evidence"))
    File.write!(Path.join(root, "qa-evidence/row.png"), <<0x89, "PNG\r\n", 0x1A, "\n", 0::64>>)
    context = Map.merge(context, %{workspace: root, report_buffer: buffer})

    assert Remote.keep_pictures(context, ["qa-evidence/row.png"], "The Gallery") == {:ok, 1}
    assert Remote.keep_pictures(context, ["qa-evidence/gone.png"], "The Gallery") == {:ok, 0}
  end

  test "the text around a prompt is what Symphony computed at dispatch" do
    job = %{prompt_parts: %{intro: " Intro. ", issue: "Issue."}, design_checks: [%{id: "c1"}]}
    assert Remote.turn_prompt(job, fn -> "built" end) == "built"
    assert Remote.prompt_parts(job, nil, [:intro, :conductor, :issue]) == "Intro.\n\nIssue."
    assert Remote.prompt_parts(%{}, nil, [:intro]) == ""
    assert Remote.design_checks(job) == [%{id: "c1"}]
    assert Remote.design_checks(%{}) == []
  end

  test "the pages are the product's page launch settings" do
    job = %{pages: ["home", "settings"]}
    assert Remote.pages_text(job) =~ "`home`, `settings`"
    assert Remote.pages_text(%{}) =~ "none declared"

    assert Remote.page_start(job, "home") == %{view: "home"}
    assert Remote.page_start(job, "nowhere") == nil
    assert Remote.page_start(job, %{"view" => "home", "ticket" => "TP-1"}) == %{view: "home", ticket: "TP-1"}
    assert Remote.page_start(job, %{view: "nowhere", ticket: "TP-1"}) == %{ticket: "TP-1"}
    assert Remote.page_start(job, %{view: "settings"}) == %{view: "settings"}
    assert Remote.page_start(job, %{view: "nowhere"}) == nil
    assert Remote.page_start(job, 7) == nil

    assert Remote.page_start_text(job, %{view: "home", ticket: "TP-1"}) == "TP-1's page over home"
    assert Remote.page_start_text(job, %{ticket: "TP-1"}) == "TP-1's page"
    assert Remote.page_start_text(job, %{view: "home"}) == "home"
  end
end
