defmodule SymphonyElixir.Runner.QaEvidenceTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias SymphonyElixir.Runner.QaEvidence

  setup do
    root = Path.join(System.tmp_dir!(), "qa-evidence-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf(root) end)
    %{folder: QaEvidence.folder(Path.join(root, "workspace"), "issue-1"), root: root}
  end

  test "the folder stands beside the clone, starts empty and goes with all it holds", %{folder: folder, root: root} do
    assert Path.dirname(folder) == root
    File.mkdir_p!(Path.join(folder, "gallery"))
    File.write!(Path.join(folder, "gallery/old-1.png"), "png")
    File.mkdir_p!(QaEvidence.log_folder(folder))
    assert QaEvidence.clear(folder) == :ok
    assert File.ls!(folder) == []
    assert QaEvidence.remove(folder) == :ok
    assert File.ls!(root) == []
  end

  test "a prompt names the folder by its marker, filled wherever it stands", %{folder: folder} do
    marker = "{{#{QaEvidence.marker_name()}}}"
    spec = %{"description" => "Write in #{marker}/", "required" => ["path", marker], "limit" => 1}
    assert QaEvidence.fill_prompt(spec, folder) == %{"description" => "Write in #{folder}/", "required" => ["path", folder], "limit" => 1}
  end

  test "a folder that cannot be removed is logged with why", %{folder: folder, root: root} do
    File.mkdir_p!(folder)
    File.chmod!(root, 0o500)
    log = capture_log(fn -> assert QaEvidence.remove(folder) == :ok end)
    File.chmod!(root, 0o700)
    assert log =~ "could not be removed" and log =~ "permission denied"
  end

  test "an entry names a file of the folder by its whole path, or by its path there when the file is there", %{folder: folder} do
    QaEvidence.clear(folder)
    File.write!(Path.join(folder, "look-1.png"), "png")
    gone = Path.join(folder, "gone.png")
    entries = ["look-1.png", " ./look-1.png ", Path.join(folder, "look-1.png"), gone, "other.png", "https://ci/7", "/etc/hosts", 7]
    assert QaEvidence.named_files(folder, entries) == ["look-1.png", "gone.png"]

    verdict = %{"steps" => [%{"evidence" => Enum.take(entries, 5)}], "findings" => ["a line", %{"evidence" => gone}], "needs_person" => false}
    assert Enum.sort(QaEvidence.evidence_entries(verdict)) == Enum.sort([gone | Enum.take(entries, 5)])

    assert QaEvidence.name_evidence(verdict, &QaEvidence.path_in(folder, &1)) == %{
             "steps" => [%{"evidence" => ["look-1.png", "look-1.png", "look-1.png", "gone.png", "other.png"]}],
             "findings" => ["a line", %{"evidence" => ["gone.png"]}],
             "needs_person" => false
           }

    assert QaEvidence.name_evidence(%{"evidence" => [7]}, &QaEvidence.path_in(folder, &1)) == %{"evidence" => [7]}
  end

  test "the marker is filled in a prompt and in every text of a tool's spec", %{folder: folder} do
    assert QaEvidence.fill_prompt("under `{{evidence_folder}}/`", folder) == "under `#{folder}/`"
    spec = %{"properties" => [%{"description" => "{{evidence_folder}}/ paths"}], "minItems" => 1}
    assert QaEvidence.fill_prompt(spec, folder) == %{"properties" => [%{"description" => "#{folder}/ paths"}], "minItems" => 1}
  end
end
