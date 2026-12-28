defmodule SymphonyElixir.Runner.TicketFilesTest do
  # The files attached to a run's ticket, put in its sandbox (SymphonyElixir.Runner.TicketFiles).
  use ExUnit.Case, async: true

  alias SymphonyElixir.Runner.TicketFiles

  setup do
    root = Path.join(System.tmp_dir!(), "runner-ticket-files-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    folder = TicketFiles.folder(Path.join(root, "workspace"), "issue-1")

    on_exit(fn ->
      System.cmd("chmod", ["-R", "u+w", root])
      File.rm_rf!(root)
    end)

    test = self()

    # Symphony's answer: the files by their SHA-256.
    download = fn contents ->
      by_sha256 = Map.new(contents, &{sha256(&1), &1})

      fn sha256, path ->
        send(test, {:fetched, sha256})
        File.write(path, Map.fetch!(by_sha256, sha256))
      end
    end

    %{root: root, folder: folder, download: download}
  end

  defp sha256(bytes), do: :sha256 |> :crypto.hash(bytes) |> Base.encode16(case: :lower)
  defp attachment(name, files), do: %{"name" => name, "files" => for({path, bytes} <- files, do: %{"path" => path, "sha256" => sha256(bytes), "bytes" => byte_size(bytes)})}
  defp mode(path), do: Bitwise.band(File.stat!(path).mode, 0o777)

  test "each attachment is a read-only folder beside the clone, and one content is fetched once", %{root: root, folder: folder, download: download} do
    attached = [attachment("prototype", [{"index.html", "<html>"}, {"photos/one [1].jpg", "photo"}, {"photos/two.jpg", "photo"}]), attachment("brief.pdf", [{"brief.pdf", "pdf"}])]
    assert TicketFiles.sync(attached, folder, download.(["<html>", "photo", "pdf"])) == :ok

    assert folder == Path.join(root, "ticket-files-issue-1")
    assert File.read!(Path.join(folder, "prototype/index.html")) == "<html>"
    assert File.read!(Path.join(folder, "prototype/photos/one [1].jpg")) == "photo"
    assert File.read!(Path.join(folder, "prototype/photos/two.jpg")) == "photo"
    assert File.read!(Path.join(folder, "brief.pdf/brief.pdf")) == "pdf"
    assert mode(Path.join(folder, "prototype/index.html")) == 0o444
    assert mode(Path.join(folder, "prototype/photos")) == 0o555
    assert {:error, :eacces} = File.write(Path.join(folder, "prototype/index.html"), "changed")

    photo = sha256("photo")
    assert_received {:fetched, ^photo}
    refute_received {:fetched, ^photo}
  end

  test "a page that embeds its files gets a readable copy beside it, read-only, and an attached file of that name stays", %{folder: folder, download: download} do
    page = "<p>photo <img src=\"data:image/webp;base64,#{String.duplicate("A", 400)}\"></p>"
    attached = [attachment("prototype", [{"index.html", page}, {"taken.html", page}, {"taken.readable.html", "theirs"}, {"plain.html", "<p>"}])]
    assert TicketFiles.sync(attached, folder, download.([page, "theirs", "<p>"])) == :ok

    assert File.read!(Path.join(folder, "prototype/index.html")) == page
    assert File.read!(Path.join(folder, "prototype/index.readable.html")) == "<p>photo <img src=\"data:image/webp (1 KB left out)\"></p>"
    assert mode(Path.join(folder, "prototype/index.readable.html")) == 0o444
    assert File.read!(Path.join(folder, "prototype/taken.readable.html")) == "theirs"
    refute File.exists?(Path.join(folder, "prototype/plain.readable.html"))
  end

  test "the next run gets the newer version whole, fetches only what is new and loses what is gone", %{folder: folder, download: download} do
    assert TicketFiles.sync([attachment("prototype", [{"index.html", "one"}, {"old.css", "css"}, {"same.js", "js"}])], folder, download.(~w(one css js))) == :ok
    for content <- ~w(one css js), do: assert_received({:fetched, _sha256}, content)

    # An agent that got round the read-only mode does not change what the next run reads.
    File.chmod!(Path.join(folder, "prototype/same.js"), 0o644)
    assert TicketFiles.sync([attachment("prototype", [{"index.html", "two"}, {"lib/same.js", "js"}])], folder, download.(~w(two js))) == :ok

    assert File.read!(Path.join(folder, "prototype/index.html")) == "two"
    assert File.read!(Path.join(folder, "prototype/lib/same.js")) == "js"
    refute File.exists?(Path.join(folder, "prototype/old.css"))
    assert mode(Path.join(folder, "prototype/lib/same.js")) == 0o444
    two = sha256("two")
    assert_received {:fetched, ^two}
    refute_received {:fetched, _other}

    assert TicketFiles.sync([], folder, download.([])) == :ok
    refute File.exists?(folder)
  end

  test "a file is tried three times; one that never comes whole leaves the last run's files as they were", %{folder: folder, download: download} do
    assert TicketFiles.sync([attachment("a.txt", [{"a.txt", "a"}])], folder, download.(["a"])) == :ok
    test = self()

    broken = fn _sha256, path ->
      send(test, :tried)
      File.write(path, "half")
    end

    assert {:error, "b.txt/b.txt could not be fetched: what arrived is not the file that was attached (its SHA-256 differs)"} =
             TicketFiles.sync([attachment("b.txt", [{"b.txt", "whole"}])], folder, broken, 0)

    for _try <- 1..3, do: assert_received(:tried)
    refute_received :tried
    assert File.read!(Path.join(folder, "a.txt/a.txt")) == "a"
    refute File.exists?(folder <> ".new")

    second_time = fn _sha256, path -> if Process.put(:asked, true), do: File.write(path, "b"), else: {:error, :timeout} end
    assert TicketFiles.sync([attachment("b.txt", [{"b.txt", "b"}])], folder, second_time, 0) == :ok
    assert File.read!(Path.join(folder, "b.txt/b.txt")) == "b"
  end

  test "a folder that cannot be written or replaced is said in words", %{root: root, folder: folder, download: download} do
    File.chmod!(root, 0o500)
    assert {:error, "a.txt/a.txt could not be written: permission denied"} = TicketFiles.sync([attachment("a.txt", [{"a.txt", "a"}])], folder, download.(["a"]))
    File.chmod!(root, 0o700)

    assert TicketFiles.sync([attachment("a.txt", [{"a.txt", "a"}])], folder, download.(["a"])) == :ok
    File.chmod!(root, 0o500)
    assert {:error, why} = TicketFiles.sync([], folder, download.([]))
    assert why =~ "could not be removed: permission denied"
    File.chmod!(root, 0o700)

    # A first folder, whose place can no longer be written once its files are fetched.
    locking_the_place = fn _sha256, path ->
      :ok = File.write(path, "c")
      File.chmod(root, 0o500)
    end

    first = folder <> "-first"
    assert {:error, why} = TicketFiles.sync([attachment("c.txt", [{"c.txt", "c"}])], first, locking_the_place)
    assert why == "#{first} could not be put in place: permission denied"
    File.chmod!(root, 0o700)
  end
end
