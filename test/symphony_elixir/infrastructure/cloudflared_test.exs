defmodule SymphonyElixir.Infrastructure.CloudflaredTest do
  # The download is a `Req.Test` stand-in for GitHub's releases; the binaries are a few bytes whose
  # digests the test pins in place of the real ones.
  use ExUnit.Case, async: true

  alias SymphonyElixir.Infrastructure.Cloudflared

  @binary "#!/bin/sh\necho cloudflared\n"

  setup do
    root = Path.join(System.tmp_dir!(), "cloudflared-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf(root) end)
    stub = {:cloudflared, System.unique_integer([:positive])}
    %{root: root, stub: stub, digest: sha256(@binary)}
  end

  defp tgz(files) do
    path = Path.join(System.tmp_dir!(), "cloudflared-#{System.unique_integer([:positive])}.tgz")
    :ok = :erl_tar.create(String.to_charlist(path), Enum.map(files, fn {name, data} -> {String.to_charlist(name), data} end), [:compressed])
    body = File.read!(path)
    File.rm!(path)
    body
  end

  # GitHub's releases as a stand-in: each asked path is told to the test, answered with `answer`.
  defp serve(stub, answer) do
    test = self()

    Req.Test.stub(stub, fn conn ->
      send(test, {:downloaded, conn.request_path})

      case answer do
        {:status, status} -> Plug.Conn.send_resp(conn, status, "")
        :unreachable -> Req.Test.transport_error(conn, :econnrefused)
        body -> Plug.Conn.send_resp(conn, 200, body)
      end
    end)

    [plug: {Req.Test, stub}]
  end

  defp install(ctx, platform, asset, answer, digest \\ nil) do
    getting = fn -> send(self(), :getting) end
    opts = [root: ctx.root, platform: platform, req_options: serve(ctx.stub, answer), assets: %{platform => {asset, digest || ctx.digest}}]
    Cloudflared.install(getting, opts)
  end

  test "macOS's binary comes out of its .tgz, checked, kept in Symphony's state folder and runnable", ctx do
    assert install(ctx, "darwin-arm64", "cloudflared-darwin-arm64.tgz", tgz([{"cloudflared", @binary}])) == {:ok, Cloudflared.path(ctx.root)}
    assert_received :getting
    assert_received {:downloaded, path}
    assert path == "/cloudflare/cloudflared/releases/download/#{Cloudflared.version()}/cloudflared-darwin-arm64.tgz"
    assert Cloudflared.path(ctx.root) == Path.join([ctx.root, "tools", "cloudflared-#{Cloudflared.version()}", "cloudflared"])
    assert File.read!(Cloudflared.path(ctx.root)) == @binary
    assert {"cloudflared\n", 0} = System.cmd(Cloudflared.path(ctx.root), [])
    assert File.regular?(Cloudflared.path(ctx.root))

    # In place: nothing is downloaded again.
    assert install(ctx, "darwin-arm64", "cloudflared-darwin-arm64.tgz", {:status, 500}) == {:ok, Cloudflared.path(ctx.root)}
    refute_received :getting
    refute_received {:downloaded, _path}
  end

  test "Linux's binary comes bare; a file that isn't the pinned one is replaced, and other versions go", ctx do
    old = Path.join([ctx.root, "tools", "cloudflared-2025.1.0"])
    File.mkdir_p!(old)
    File.mkdir_p!(Path.dirname(Cloudflared.path(ctx.root)))
    File.write!(Cloudflared.path(ctx.root), "tampered")

    assert install(ctx, "linux-amd64", "cloudflared-linux-amd64", @binary) == {:ok, Cloudflared.path(ctx.root)}
    assert_received :getting
    assert File.read!(Cloudflared.path(ctx.root)) == @binary
    refute File.exists?(old)
  end

  test "each failure is one line, and nothing is kept", ctx do
    assert install(ctx, "linux-arm64", "a", "other bytes") == {:error, "The cloudflared download didn't match its checksum."}
    assert install(ctx, "linux-arm64", "a", {:status, 404}) == {:error, "Couldn't download cloudflared: GitHub answered 404."}
    assert install(ctx, "linux-arm64", "a", :unreachable) == {:error, "Couldn't download cloudflared: GitHub couldn't be reached."}
    assert install(ctx, "darwin-arm64", "a.tgz", "not a tar") == {:error, "The cloudflared download couldn't be unpacked."}
    assert install(ctx, "darwin-arm64", "a.tgz", tgz([{"README", "x"}])) == {:error, "The cloudflared download holds no cloudflared."}
    refute File.exists?(Cloudflared.path(ctx.root))

    assert Cloudflared.install(fn -> :ok end, root: ctx.root, platform: "windows-amd64") == {:error, "Symphony has no cloudflared for this machine (windows-amd64)."}
  end

  test "a state folder it can't write is said", ctx do
    File.mkdir_p!(ctx.root)
    File.write!(Path.join(ctx.root, "tools"), "a file where the folder goes")
    assert {:error, "Couldn't save cloudflared: " <> _reason} = install(ctx, "linux-amd64", "a", @binary)
  end

  test "a binary is pinned for each platform, from Cloudflare's release" do
    assets = Cloudflared.assets()
    assert assets |> Map.keys() |> Enum.sort() == ~w(darwin-amd64 darwin-arm64 linux-amd64 linux-arm64)

    for {platform, {asset, digest}} <- assets do
      assert asset in ["cloudflared-#{platform}", "cloudflared-#{platform}.tgz"]
      assert digest =~ ~r/^[0-9a-f]{64}$/
    end

    assert Cloudflared.version() =~ ~r/^\d{4}\.\d+\.\d+$/
  end

  test "the platform comes from the system's architecture" do
    assert Cloudflared.platform("aarch64-apple-darwin24.1.0") == "darwin-arm64"
    assert Cloudflared.platform("x86_64-apple-darwin23.0.0") == "darwin-amd64"
    assert Cloudflared.platform("x86_64-pc-linux-gnu") == "linux-amd64"
    assert Cloudflared.platform("aarch64-unknown-linux-gnu") == "linux-arm64"
    assert Cloudflared.platform("x86_64-pc-windows") == "x86_64-pc-windows"
    assert Cloudflared.platform() in Map.keys(Cloudflared.assets())
  end

  defp sha256(binary), do: :sha256 |> :crypto.hash(binary) |> Base.encode16(case: :lower)
end
