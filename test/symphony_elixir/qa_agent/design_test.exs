defmodule SymphonyElixir.QaAgent.DesignTest do
  use SymphonyElixir.TestSupport

  import ExUnit.CaptureLog

  alias SymphonyElixir.{Artifacts, TicketEvents}
  alias SymphonyElixir.Artifacts.Store
  alias SymphonyElixir.QaAgent.Design

  setup do
    :ok = RunStore.clear()
    dir = Path.join(System.tmp_dir!(), "qa-design-test-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf(dir) end)
    %{dir: dir}
  end

  test "copies the design files on the ticket's and the parent's records, the ticket's first", %{dir: dir} do
    :ok = RunStore.put_ticket_state(%{repo_key: "default", issue_id: "issue-qa", issue_identifier: "TP-900", parent: %{identifier: "TP-899"}})
    :ok = RunStore.put_ticket_state(%{repo_key: "default", issue_id: "issue-parent", issue_identifier: "TP-899"})

    stored!("issue-qa", "TP-900", [{"Before and after.png", ".png", "shot"}])
    stored!("issue-parent", "TP-899", [{"screens.html", ".html", "<html>screens</html>"}, {"Flow diagram", ".svg", "<svg/>"}])

    assert [
             %{issue: "TP-900", title: "Before and after.png", path: shot},
             %{issue: "TP-899", title: "screens.html", path: screens},
             %{issue: "TP-899", title: "Flow diagram", path: flow}
           ] = Design.fetch(issue(), dir)

    assert shot == Path.join([dir, "design", "TP-900-Before_and_after.png"])
    assert screens == Path.join([dir, "design", "TP-899-screens.html"])
    assert flow == Path.join([dir, "design", "TP-899-Flow_diagram.svg"])
    assert File.read!(screens) == "<html>screens</html>"
  end

  test "names a file without a usable title, falls back to the ticket's identifier and skips a file gone from the store", %{dir: dir} do
    [gone] = stored!("issue-qa", nil, [{"???", ".webp", "img"}, {"gone.png", ".png", "gone"}]) |> Enum.drop(1)
    File.rm!(Store.path(gone))

    log = capture_log(fn -> send(self(), {:fetched, Design.fetch(issue(), dir)}) end)

    assert_received {:fetched, [%{path: path, issue: "TP-900"}]}
    assert Path.basename(path) == "TP-900-file.webp"
    assert log =~ ~s(QA could not place the design file "gone.png" of TP-900: :expired)
  end

  test "a ticket filed before its design files were kept, or without an id, gets none", %{dir: dir} do
    assert Design.fetch(issue(), dir) == []
    assert Design.fetch(%{issue() | id: nil}, dir) == []
    refute File.exists?(Path.join(dir, "design"))
  end

  # Keeps `files` ({title, extension, bytes}) in the artifact store and names them on the ticket's
  # record, as `SymphonyElixir.DesignAttachments.store/3` does at filing. Returns their artifact ids.
  defp stored!(issue_id, identifier, files) do
    stored =
      for {title, extension, bytes} <- files do
        source = Path.join(System.tmp_dir!(), "qa-design-source-#{System.unique_integer([:positive])}#{extension}")
        File.write!(source, bytes)
        on_exit(fn -> File.rm(source) end)
        {:ok, %{id: id}} = Artifacts.ingest(source, %{repo_key: "default", issue_id: issue_id, kind: "file", label: title}, roots: [System.tmp_dir!()])
        %{title: title, extension: extension, artifact: id}
      end

    payload = if identifier, do: %{files: stored, identifier: identifier}, else: %{files: stored}
    {:ok, _event} = TicketEvents.record("default", issue_id, "design.stored", payload, artifacts: Enum.map(stored, & &1.artifact))
    Enum.map(stored, & &1.artifact)
  end

  defp issue, do: %Issue{id: "issue-qa", identifier: "TP-900", title: "Add a check command"}
end
