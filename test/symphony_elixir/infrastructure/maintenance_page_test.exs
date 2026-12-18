defmodule SymphonyElixir.Infrastructure.MaintenancePageTest do
  # The page is read from a real git repository's tree, as a move reads it from Symphony's clone.
  use ExUnit.Case, async: true

  alias SymphonyElixir.Infrastructure.MaintenancePage

  @manifest """
  version: 7
  status: mapped
  facts_hash: 0123456789abcdef
  parts: []
  toolchain: {lint: [{name: x, check: "true", cost: fast, tool: other, source: a b}]}
  deploy:
    services:
      site: {image: ghcr.io/acme/shop-site, port: 3000}
    public: site
  """

  @page "<!DOCTYPE html><title>Shop is moving</title><link rel=stylesheet href=/style.css><p>Back soon.</p>"

  setup do
    clone = Path.join(System.tmp_dir!(), "maintenance-page-#{System.unique_integer([:positive])}")
    File.mkdir_p!(clone)
    on_exit(fn -> File.rm_rf!(clone) end)
    git!(clone, ["init", "-q", "-b", "main"])
    %{clone: clone}
  end

  defp git!(clone, args) do
    {output, 0} = System.cmd("git", ["-C", clone | args], stderr_to_stdout: true)
    String.trim(output)
  end

  # Commits the manifest with `maintenance` (nil: none) and `files` (path => content, or {:link, target}).
  defp commit!(clone, maintenance, files \\ %{}) do
    declared = if maintenance, do: "  maintenance: #{maintenance}\n", else: ""
    File.mkdir_p!(Path.join(clone, ".symphony"))
    File.write!(Path.join(clone, ".symphony/manifest.yml"), @manifest <> declared)

    for {path, content} <- files do
      full = Path.join(clone, path)
      File.mkdir_p!(Path.dirname(full))

      case content do
        {:link, target} -> File.ln_s!(target, full)
        content -> File.write!(full, content)
      end
    end

    git!(clone, ["add", "-A"])
    git!(clone, ["-c", "user.name=t", "-c", "user.email=t@example.com", "commit", "-q", "--allow-empty", "-m", "version"])
    git!(clone, ["rev-parse", "HEAD"])
  end

  test "the site's own page and its folder are read from the commit's tree, each asset by its path in the folder", %{clone: clone} do
    logo = <<137, 80, 78, 71, 0, 255>>
    files = %{"public/maintenance.html" => @page, "public/maintenance/style.css" => "p{color:red}", "public/maintenance/img/logo.png" => logo}
    commit = commit!(clone, "{page: public/maintenance.html, assets: public/maintenance}", files)

    assert MaintenancePage.read(clone, commit) == %{
             "source" => "repository",
             "page" => "public/maintenance.html",
             "html" => @page,
             "assets" => %{"style.css" => Base.encode64("p{color:red}"), "img/logo.png" => Base.encode64(logo)}
           }

    # What the working tree holds later says nothing: the commit is read.
    File.write!(Path.join(clone, "public/maintenance.html"), "changed")
    assert %{"html" => @page} = MaintenancePage.read(clone, commit)

    only_page = commit!(clone, "{page: public/maintenance.html}")
    assert %{"source" => "repository", "assets" => assets} = MaintenancePage.read(clone, only_page)
    assert assets == %{}
  end

  test "with no page declared, or one that can't be read, the generic page is shown, with why", %{clone: clone} do
    none = commit!(clone, nil)
    assert MaintenancePage.read(clone, none) == %{"source" => "generic", "why" => "the site's manifest declares none at #{String.slice(none, 0, 7)}"}

    gone = commit!(clone, "{page: public/gone.html}")
    assert MaintenancePage.read(clone, gone) == MaintenancePage.generic("public/gone.html is not in #{String.slice(gone, 0, 7)}")

    link = commit!(clone, "{page: public/link.html}", %{"public/link.html" => {:link, "/etc/hosts"}})
    assert MaintenancePage.read(clone, link)["why"] == "public/link.html is a link"

    outside = commit!(clone, "{page: out/maintenance.html}", %{"out" => {:link, "/etc"}})
    assert MaintenancePage.read(clone, outside)["why"] =~ "out/maintenance.html is not in"

    folder = commit!(clone, "{page: box.html}", %{"box.html/a.html" => "a"})
    assert MaintenancePage.read(clone, folder)["why"] == "box.html is not a file"

    large = commit!(clone, "{page: big.html}", %{"big.html" => String.duplicate("a", 64 * 1024 + 1)})
    assert MaintenancePage.read(clone, large)["why"] == "big.html is larger than 64 KiB"

    binary = commit!(clone, "{page: binary.html}", %{"binary.html" => <<255, 254, 0>>})
    assert MaintenancePage.read(clone, binary)["why"] == "binary.html is not UTF-8 text"
  end

  test "a folder of the page that holds a link, too many files or too much is refused whole", %{clone: clone} do
    page = %{"m.html" => @page}

    linked = commit!(clone, "{page: m.html, assets: assets}", Map.merge(page, %{"assets/a.css" => "a", "assets/b.css" => {:link, "/etc/passwd"}}))
    assert MaintenancePage.read(clone, linked) == MaintenancePage.generic("assets/b.css is a link")

    many = Map.merge(page, Map.new(1..101, &{"many/#{&1}.css", "x"}))
    assert MaintenancePage.read(clone, commit!(clone, "{page: m.html, assets: many}", many))["why"] == "many holds more than 100 files"

    heavy = Map.merge(page, %{"heavy/a.bin" => String.duplicate("a", 1024 * 1024), "heavy/b.bin" => "b"})
    assert MaintenancePage.read(clone, commit!(clone, "{page: m.html, assets: heavy/}", heavy))["why"] == "heavy holds more than 1 MiB"

    missing = commit!(clone, "{page: m.html, assets: nowhere}")
    assert MaintenancePage.read(clone, missing)["why"] == "nowhere is not in #{String.slice(missing, 0, 7)}"
  end

  test "objects git can't read give the generic page, with git's words", %{clone: clone} do
    files = %{"m.html" => @page, "assets/a.css" => "a", "assets/deep/b.css" => "b"}
    commit = commit!(clone, "{page: m.html, assets: assets}", files)
    lose = fn object -> File.rm!(Path.join([clone, ".git/objects", String.slice(object, 0, 2), String.slice(object, 2..-1//1)])) end

    # An object whose head reads, and its content does not: its size is known, its bytes are not.
    big = commit!(clone, "{page: m.html, assets: assets}", Map.put(files, "assets/big.css", Base.encode64(:crypto.strong_rand_bytes(100_000))))
    object = git!(clone, ["rev-parse", "#{big}:assets/big.css"])
    path = Path.join([clone, ".git/objects", String.slice(object, 0, 2), String.slice(object, 2..-1//1)])
    whole = path |> File.read!() |> :zlib.uncompress()
    File.rm!(path)
    File.write!(path, binary_part(:zlib.compress(whole), 0, 200))
    assert MaintenancePage.read(clone, big)["why"] =~ "git could not read assets/big.css: "

    lose.(git!(clone, ["rev-parse", "#{commit}:assets/a.css"]))
    assert MaintenancePage.read(clone, commit)["why"] == "git could not read assets/a.css"

    lose.(git!(clone, ["rev-parse", "#{commit}:assets/deep"]))
    assert MaintenancePage.read(clone, commit)["why"] =~ "git could not list assets at #{String.slice(commit, 0, 7)}: "

    lose.(git!(clone, ["rev-parse", "#{commit}:m.html"]))
    assert MaintenancePage.read(clone, commit)["why"] == "git could not read m.html"
  end

  test "a manifest that is not there or is refused gives the generic page, with why", %{clone: clone} do
    commit = commit!(clone, nil)
    git!(clone, ["rm", "-q", ".symphony/manifest.yml"])
    git!(clone, ["-c", "user.name=t", "-c", "user.email=t@example.com", "commit", "-q", "-m", "no manifest"])
    without = git!(clone, ["rev-parse", "HEAD"])
    assert MaintenancePage.read(clone, without)["why"] == "the site has no .symphony/manifest.yml at #{String.slice(without, 0, 7)}"

    refused = commit!(clone, "{page: ../x.html}")
    assert MaintenancePage.read(clone, refused)["why"] =~ "the site's manifest at #{String.slice(refused, 0, 7)} is refused: #/deploy/maintenance/page: ../x.html leaves"
    assert MaintenancePage.read(clone, String.duplicate("0", 40))["why"] =~ "the site's manifest at 0000000 is refused"
    assert is_binary(commit)
  end
end
