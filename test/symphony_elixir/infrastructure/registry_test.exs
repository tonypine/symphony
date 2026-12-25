defmodule SymphonyElixir.Infrastructure.RegistryTest do
  use ExUnit.Case, async: false

  alias SymphonyElixir.Infrastructure.Drivers.Driver
  alias SymphonyElixir.Infrastructure.Registry

  @image "ghcr.io/acme/shop-api"
  @commit String.duplicate("a", 40)
  @credential %{"username" => "puller", "token" => "registry-marker-token"}
  @challenge ~s(Bearer realm="https://ghcr.io/token",service="ghcr.io",scope="repository:acme/shop-api:pull")

  defp index(platforms) do
    Jason.encode!(%{"manifests" => for({os, arch} <- platforms, do: %{"digest" => "sha256:x", "platform" => %{"os" => os, "architecture" => arch}})})
  end

  # ghcr as the module asks it: a 401 naming the token address, the token, then each path's answer.
  defp ghcr(answers, opts \\ []) do
    test = self()
    challenge = Keyword.get(opts, :challenge, @challenge)

    Req.Test.stub(Driver, fn conn ->
      authorization = conn |> Plug.Conn.get_req_header("authorization") |> List.first()
      send(test, {:asked, conn.host, conn.request_path, conn.query_string, authorization})

      case {conn.request_path, authorization} do
        {"/token", _basic} -> answer(conn, Keyword.get(opts, :token, {200, ~s({"token":"bearer-1"})}))
        {path, "Bearer bearer-1"} -> answer(conn, Map.fetch!(answers, path))
        {_path, nil} -> conn |> Plug.Conn.put_resp_header("www-authenticate", challenge) |> Plug.Conn.send_resp(401, "{}")
      end
    end)
  end

  defp answer(conn, :down), do: Req.Test.transport_error(conn, :econnrefused)
  defp answer(conn, {status, body}), do: Plug.Conn.send_resp(conn, status, body)

  defp manifest_path, do: "/v2/acme/shop-api/manifests/#{@commit}"
  defp digest(platform \\ "linux-amd64"), do: Registry.digest(@image, @commit, platform, @credential)

  test "a tag's digest is the SHA-256 of its manifest, asked with a token the credential bought" do
    body = index([{"linux", "amd64"}, {"linux", "arm64"}, {"unknown", "unknown"}])
    ghcr(%{manifest_path() => {200, body}})

    assert digest() == {:ok, "sha256:" <> Base.encode16(:crypto.hash(:sha256, body), case: :lower)}
    basic = "Basic " <> Base.encode64("puller:registry-marker-token")
    assert_received {:asked, "ghcr.io", "/token", query, ^basic}
    assert URI.decode_query(query) == %{"service" => "ghcr.io", "scope" => "repository:acme/shop-api:pull"}
  end

  test "an image not built for the host's platform is refused, naming the ones it has" do
    ghcr(%{manifest_path() => {200, index([{"linux", "arm64"}, {"unknown", "unknown"}])}})
    assert {:error, {:other_platforms, ["linux-arm64"]} = reason} = digest()
    assert message(reason) == "The image of api is built for linux-arm64, not for linux-amd64, which the host runs: have the repository's CI build it."
  end

  test "a single image says its platform in its config" do
    manifest = Jason.encode!(%{"config" => %{"digest" => "sha256:cfg"}})
    config = Jason.encode!(%{"os" => "linux", "architecture" => "amd64"})
    ghcr(%{manifest_path() => {200, manifest}, "/v2/acme/shop-api/blobs/sha256:cfg" => {200, config}})
    assert {:ok, "sha256:" <> _hex} = digest()

    for {blob, reason} <- [{{403, ""}, {:refused, 403}}, {:down, :unreachable}, {{200, "[]"}, :unreadable}] do
      ghcr(%{manifest_path() => {200, manifest}, "/v2/acme/shop-api/blobs/sha256:cfg" => blob})
      assert digest() == {:error, reason}
    end
  end

  test "a public image needs no token" do
    body = index([{"linux", "amd64"}])
    Req.Test.stub(Driver, &Plug.Conn.send_resp(&1, 200, body))
    assert {:ok, "sha256:" <> _hex} = digest()
  end

  test "a registry that answers the first question with an error is said, and given no credential" do
    Req.Test.stub(Driver, fn conn ->
      assert Plug.Conn.get_req_header(conn, "authorization") == []
      Plug.Conn.send_resp(conn, 500, "")
    end)

    assert digest() == {:error, {:answered, 500}}
  end

  test "each refusal of the registry is its own sentence" do
    for {answer, reason, sentence} <- [
          {{404, "{}"}, :not_published, "The image of api for aaaaaaa is not published."},
          {{403, "{}"}, {:refused, 403}, "ghcr.io refused Symphony's image pull credential for the image of api (403): put one that may read it in Settings."},
          {{500, "{}"}, {:answered, 500}, "ghcr.io answered with an error (500) for the image of api: check again in a minute."},
          {:down, :unreachable, "ghcr.io could not be reached: check again in a minute."},
          {{200, "not json"}, :unreadable, "ghcr.io's answer for the image of api could not be read: check again in a minute."},
          {{200, "{}"}, :unreadable, "ghcr.io's answer for the image of api could not be read: check again in a minute."},
          {{200, ~s({"manifests":[]})}, :unreadable, "ghcr.io's answer for the image of api could not be read: check again in a minute."}
        ] do
      ghcr(%{manifest_path() => answer})
      assert digest() == {:error, reason}
      assert message(reason) == sentence
    end

    for {token, reason} <- [{{403, "{}"}, {:refused, 403}}, {{200, "{}"}, :unreadable}, {:down, :unreachable}] do
      ghcr(%{}, token: token)
      assert digest() == {:error, reason}
    end
  end

  test "the credential goes to the registry only: never to another host, whoever names it" do
    assert Registry.digest("docker.io/acme/shop-api", @commit, "linux-amd64", @credential) == {:error, :other_registry}
    assert Registry.digest("shop-api", @commit, "linux-amd64", @credential) == {:error, :other_registry}
    assert message(:other_registry) == "The image of api is not on ghcr.io, the registry Symphony pulls from: change it in the manifest."
    refute_received {:asked, _host, _path, _query, _authorization}

    for challenge <- [~s(Bearer realm="https://evil.test/token"), "Basic", "Bearer x"] do
      ghcr(%{}, challenge: challenge)
      assert digest() == {:error, :unreadable}
      refute_received {:asked, "evil.test", _path, _query, _authorization}
    end
  end

  test "images that were stated are the only ones there are, and nobody is asked for them" do
    refute Registry.stated?()
    ghcr(%{})
    Application.put_env(:symphony_elixir, :image_registry, published: [{@image, @commit}])
    on_exit(fn -> Application.delete_env(:symphony_elixir, :image_registry) end)
    assert Registry.stated?()
    assert {:ok, "sha256:" <> _digest} = digest()
    assert Registry.digest(@image, "other", "linux-amd64", @credential) == {:error, :not_published}
    refute_received {:asked, _host, _path, _query, _authorization}
  end

  defp message(reason), do: Registry.reason_message(reason, %{services: ["api"], commit: @commit, platform: "linux-amd64"})
end
