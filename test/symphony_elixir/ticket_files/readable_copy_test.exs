defmodule SymphonyElixir.TicketFiles.ReadableCopyTest do
  # The copy of an attached page that a run can read as text (SymphonyElixir.TicketFiles.ReadableCopy).
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias SymphonyElixir.TicketFiles.ReadableCopy

  @picture "data:image/svg+xml;charset=utf-8;base64," <> String.duplicate("AB+/", 1_000)

  setup do
    folder = Path.join(System.tmp_dir!(), "readable-copy-#{System.unique_integer([:positive])}")
    File.mkdir_p!(folder)
    on_exit(fn -> File.rm_rf!(folder) end)
    %{folder: folder}
  end

  defp copied(folder, name, text) do
    path = Path.join(folder, name)
    File.write!(path, text)
    assert ReadableCopy.write_beside(path) == :ok
    path |> ReadableCopy.path() |> File.read()
  end

  test "a page's styles and tags have lines of their own, its embedded files are named, its scripts are left alone", %{folder: folder} do
    page = "<style>a{b:c}@media x{d{e:f} g{h:i}}</style><body><i>one</i><b>two</b><img src='#{@picture}'><script>if(a){b}c('<i><b>')</script></body>"

    assert copied(folder, "Page.HTML", page) ==
             {:ok,
              """
              <style>
              a{b:c}
              @media x{d{e:f}
              g{h:i}
              }
              </style><body>
              <i>one</i>
              <b>two</b>
              <img src='data:image/svg+xml (3 KB left out)'><script>if(a){b}c('<i><b>')</script></body>\
              """}
  end

  test "a style sheet's rules have lines of their own; a page with nothing embedded, another kind of file and one that is no text get no copy", %{folder: folder} do
    assert copied(folder, "a.css", "a{b:url(#{@picture})} c{d:e}\n") == {:ok, "a{b:url(data:image/svg+xml (3 KB left out))}\nc{d:e}\n"}
    assert copied(folder, "script.html", "<script>page(atob('#{String.duplicate("AB+/", 1_000)}=='))</script>") == {:ok, "<script>page(atob('(3 KB of base64 left out)'))</script>"}
    assert copied(folder, "short.html", "<img src='data:image/gif;base64,R0lGOD'>") == {:error, :enoent}
    assert copied(folder, "a.js", @picture) == {:error, :enoent}
    assert copied(folder, "latin1.html", @picture <> <<0xE9>>) == {:error, :enoent}
  end

  test "a copy that can't be written is logged, and the page stays as it was", %{folder: folder} do
    path = Path.join(folder, String.duplicate("a", 250) <> ".html")
    File.write!(path, @picture)
    assert capture_log(fn -> assert ReadableCopy.write_beside(path) == :ok end) =~ "file name too long"
    assert File.read!(path) == @picture
  end
end
