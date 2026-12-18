defmodule SymphonyElixir.Infrastructure.PublishedImagesTest do
  # The registry is asked once for an image it has, and again only when there may be news.
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.{DeployWorld, Infrastructure}
  alias SymphonyElixir.Infrastructure.{PublishedImage, PublishedImages, Store}

  setup {Req.Test, :set_req_test_to_shared}
  setup {DeployWorld, :start}

  setup do
    name = :"published_images_#{System.unique_integer([:positive])}"
    start_supervised!({PublishedImages, name: name})
    %{server: name}
  end

  @recent %{commit: "aaa1111", images: ["ghcr.io/acme/shop-site", "ghcr.io/acme/shop-api"]}

  defp wanted(changes \\ %{}), do: [Map.merge(Map.put(@recent, :committed_at, DateTime.to_iso8601(DateTime.utc_now())), changes)]
  defp asked(world), do: DeployWorld.outside(world).registry_calls

  # Until all that was asked for is answered.
  defp read(server, wanted, now \\ DateTime.utc_now()) do
    first = PublishedImages.read(wanted, now, server)
    assert settled(server)
    {first, PublishedImages.read(wanted, now, server)}
  end

  defp settled(server), do: Enum.any?(1..200, fn _try -> (:sys.get_state(server).asking == nil and :sys.get_state(server).waiting == []) or Process.sleep(10) == :never end)

  defp told, do: for(%{type: "infrastructure.published_images_read", payload: payload} <- Infrastructure.events(), do: payload)

  test "a look waits for nothing; what is found is never asked for again", %{server: server} = world do
    assert {%{by_commit: %{"aaa1111" => "unknown"}, problem: nil}, %{by_commit: %{"aaa1111" => "published"}, problem: nil}} = read(server, wanted())
    assert asked(world) == [{"shop-site", "aaa1111"}, {"shop-api", "aaa1111"}]
    assert told() == [%{registry: "ghcr.io"}]
    read(server, wanted(), DateTime.add(DateTime.utc_now(), 30, :day))
    assert length(asked(world)) == 2
    assert PublishedImages.ci_finished("aaa1111", server) == :ok
    assert settled(server)
    assert length(asked(world)) == 2
    assert PublishedImages.read([%{commit: "bbb", committed_at: "2026-12-17T10:00:00Z", images: []}], DateTime.utc_now(), server).by_commit == %{"bbb" => "none"}
  end

  test "what is missing is asked for again when its CI ended, after a minute while new, and once a day when old", %{server: server} = world do
    DeployWorld.change(world, &%{&1 | images: %{"shop-api" => 404}})
    assert {_first, %{by_commit: %{"aaa1111" => "none"}}} = read(server, wanted())
    read(server, wanted())
    assert length(asked(world)) == 2
    old = wanted(%{committed_at: "2026-01-01T00:00:00Z"})

    looks = [{wanted(), 61, 3}, {old, 3600, 3}, {old, 90_000, 4}]

    for {wanted, seconds, calls} <- looks do
      PublishedImages.read(wanted, DateTime.add(DateTime.utc_now(), seconds), server)
      assert settled(server)
      assert length(asked(world)) == calls
    end

    assert told() == [%{registry: "ghcr.io"}]

    DeployWorld.change(world, &%{&1 | images: %{}})
    assert PublishedImages.ci_finished("aaa1111", server) == :ok
    assert settled(server)
    assert PublishedImages.read(wanted(), DateTime.utc_now(), server).by_commit == %{"aaa1111" => "published"}
    assert told() == [%{registry: "ghcr.io"}, %{registry: "ghcr.io"}]
    assert [%{published: true}, %{published: true}] = Store.read(fn -> Store.all(PublishedImage) end)
  end

  test "a registry that refuses, errs or can't be reached is said, and never reads as no image", %{server: server} = world do
    for {status, why} <- [{403, "ghcr.io refused the image pull credential (403)."}, {500, "ghcr.io answered with an error (500)."}] do
      DeployWorld.change(world, &%{&1 | images: %{"shop-site" => status}})
      assert {_first, %{by_commit: %{"aaa1111" => "unknown"}, problem: ^why}} = read(server, wanted())
      # It is left alone for a while, and a CI that ended asks all the same.
      asked = length(asked(world))
      read(server, wanted())
      assert length(asked(world)) == asked
      :sys.replace_state(server, &%{&1 | left_until: nil})
    end

    assert [%{problem: "ghcr.io refused" <> _}, %{problem: "ghcr.io answered" <> _}] = told()
    Req.Test.stub(SymphonyElixir.Infrastructure.Drivers.Driver, &Req.Test.transport_error(&1, :econnrefused))
    assert {_first, %{problem: "ghcr.io could not be reached."}} = read(server, wanted())
    :sys.replace_state(server, &%{&1 | left_until: nil})
    Req.Test.stub(SymphonyElixir.Infrastructure.Drivers.Driver, &Plug.Conn.send_resp(&1, 200, "x"))
    assert {_first, %{problem: "ghcr.io's answer could not be read."}} = read(server, wanted())
    :sys.replace_state(server, &%{&1 | left_until: nil})
    SymphonyElixir.TestSupport.unreadable_secrets!()
    assert {_first, %{problem: "Symphony can't read its saved secrets."}} = read(server, wanted())
  end

  test "an image built for other platforms is an image; one at another registry is none here", %{server: server} do
    other = Jason.encode!(%{"manifests" => [%{"digest" => "x", "platform" => %{"os" => "linux", "architecture" => "arm64"}}]})

    Req.Test.stub(SymphonyElixir.Infrastructure.Drivers.Driver, fn conn ->
      if conn.request_path == "/token", do: Req.Test.json(conn, %{"token" => "t"}), else: Plug.Conn.send_resp(conn, 200, other)
    end)

    assert {_first, %{by_commit: %{"aaa1111" => "published"}}} = read(server, wanted())
    assert {_first, %{by_commit: %{"ccc" => "none"}}} = read(server, wanted(%{commit: "ccc", images: ["docker.io/acme/shop"]}))
  end

  test "a question whose defect raises is logged, said and over", %{server: server} do
    Req.Test.stub(SymphonyElixir.Infrastructure.Drivers.Driver, fn _conn -> exit(:boom) end)
    log = capture_log(fn -> assert {_first, %{problem: "ghcr.io could not be asked for the images."}} = read(server, wanted()) end)
    assert log =~ "Published images could not be asked for"
    assert PublishedImage.prefix() == "pim"
  end
end
