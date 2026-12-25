defmodule SymphonyElixir.Infrastructure.Registry do
  @moduledoc """
  What the image registry (ghcr.io) holds: the digest of an image's tag and the platforms it was
  built for, asked over the registry's own HTTP API (`GET /v2/<name>/manifests/<tag>`) with the
  image pull credential. A deploy names images by digest only, so what Symphony resolved is what
  the host pulls, whatever the tag names later.

  The digest is the SHA-256 of the manifest as it came, never the header's word. The credential
  goes to the registry's own host only: an image elsewhere is refused before any request, and so
  is a token address the registry names on another host.

  The registry is the app's configuration at start (`config :symphony_elixir, :image_registry,
  host: "ghcr.io", url: "https://ghcr.io"`), never set through the API or the app: the end-to-end
  test points it at a stand-in. With `published: [{image, tag}]` those are the images there are, whatever the host, and nobody is
  asked nor given a credential: a QA server's seed states them (`SymphonyElixir.QaSeed`).
  """

  alias SymphonyElixir.Infrastructure.Drivers.Driver

  @host "ghcr.io"
  @accept Enum.join(
            ~w(application/vnd.oci.image.index.v1+json application/vnd.docker.distribution.manifest.list.v2+json
               application/vnd.oci.image.manifest.v1+json application/vnd.docker.distribution.manifest.v2+json),
            ", "
          )

  @typedoc "The image pull credential, as `SymphonyElixir.Infrastructure` keeps it."
  @type credential :: %{required(String.t()) => String.t()}

  @typedoc "Why an image can't be deployed, worded by `reason_message/2`."
  @type reason ::
          :other_registry
          | :not_published
          | {:other_platforms, [String.t()]}
          | {:refused, pos_integer()}
          | {:answered, pos_integer()}
          | :unreachable
          | :unreadable

  @doc "The registry's host, as image names start with it."
  @spec host() :: String.t()
  def host, do: config()[:host] || @host

  @doc "Whether the images there are were stated (`published`), so that no registry is asked for them."
  @spec stated?() :: boolean()
  def stated?, do: config()[:published] != nil

  @doc """
  The digest (`sha256:…`) of `image` (a name without a tag) at `tag`, a tag or a digest, when it was built for
  `platform` (`linux-amd64`), asked with `credential`.
  """
  @spec digest(String.t(), String.t(), String.t(), credential()) :: {:ok, String.t()} | {:error, reason()}
  def digest(image, tag, platform, credential) when is_binary(image) and is_binary(tag) and is_binary(platform) and is_map(credential) do
    case config()[:published] do
      nil -> asked_digest(image, tag, platform, credential)
      published -> if {image, tag} in published, do: {:ok, sha256(image <> ":" <> tag)}, else: {:error, :not_published}
    end
  end

  defp sha256(content), do: "sha256:" <> Base.encode16(:crypto.hash(:sha256, content), case: :lower)

  defp asked_digest(image, tag, platform, credential) do
    with {:ok, name} <- name(image),
         {:ok, headers, body} <- manifest(name, tag, credential),
         {:ok, document} <- decode(body),
         {:ok, platforms} <- platforms(name, document, headers) do
      cond do
        platform in platforms -> {:ok, sha256(body)}
        platforms == [] -> {:error, :unreadable}
        true -> {:error, {:other_platforms, platforms}}
      end
    end
  end

  @doc "The sentence of a `reason` for `image` at `commit` on a host that runs `platform`."
  @spec reason_message(reason(), %{
          required(:services) => [String.t()],
          required(:commit) => String.t(),
          required(:platform) => String.t(),
          optional(:ran?) => boolean()
        }) :: String.t()
  def reason_message(:other_registry, asked), do: "The image of #{names(asked)} is not on #{host()}, the registry Symphony pulls from: change it in the manifest."

  def reason_message(:not_published, %{commit: commit, ran?: true} = asked),
    do: "The image of #{names(asked)} that #{String.slice(commit, 0, 7)} ran with is no longer on #{host()}."

  def reason_message(:not_published, %{commit: commit} = asked),
    do: "The image of #{names(asked)} for #{String.slice(commit, 0, 7)} is not published."

  def reason_message({:other_platforms, platforms}, %{platform: platform} = asked),
    do: "The image of #{names(asked)} is built for #{Enum.join(platforms, " and ")}, not for #{platform}, which the host runs: have the repository's CI build it."

  def reason_message({:refused, status}, asked),
    do: "#{host()} refused Symphony's image pull credential for the image of #{names(asked)} (#{status}): put one that may read it in Settings."

  def reason_message({:answered, status}, asked), do: "#{host()} answered with an error (#{status}) for the image of #{names(asked)}: check again in a minute."
  def reason_message(:unreachable, _asked), do: "#{host()} could not be reached: check again in a minute."
  def reason_message(:unreadable, asked), do: "#{host()}'s answer for the image of #{names(asked)} could not be read: check again in a minute."

  defp names(%{services: services}), do: Enum.join(services, " and ")

  defp name(image) do
    case String.split(image, "/", parts: 2) do
      [host, name] when name != "" -> if host == host(), do: {:ok, name}, else: {:error, :other_registry}
      _other -> {:error, :other_registry}
    end
  end

  # Asked with no token first: the registry answers where to get one and for what.
  defp manifest(name, tag, credential) do
    path = "/v2/#{name}/manifests/#{tag}"

    case get(url() <> path, [{"accept", @accept}]) do
      {:ok, %{status: 200, body: body}} -> {:ok, [], body}
      {:ok, %{status: 401} = response} -> with_token(response, path, credential)
      answer -> refused(answer)
    end
  end

  defp with_token(response, path, credential) do
    with {:ok, token} <- token(response, credential),
         headers = [{"authorization", "Bearer " <> token}],
         {:ok, %{status: 200, body: body}} <- get(url() <> path, [{"accept", @accept} | headers]) do
      {:ok, headers, body}
    else
      {:error, reason} when reason != :unreachable -> {:error, reason}
      answer -> refused(answer)
    end
  end

  defp token(response, %{"username" => username, "token" => password}) do
    basic = "Basic " <> Base.encode64(username <> ":" <> password)

    with {:ok, realm, params} <- challenge(response),
         {:ok, %{status: 200, body: body}} <- get(realm, [{"authorization", basic}], params),
         {:ok, answer} <- decode(body),
         token when is_binary(token) <- answer["token"] || answer["access_token"] || {:error, :unreadable} do
      {:ok, token}
    else
      {:error, reason} -> {:error, reason}
      answer -> refused(answer)
    end
  end

  # `Bearer realm="https://ghcr.io/token",service="ghcr.io",scope="repository:acme/app:pull"`.
  defp challenge(response) do
    header = response |> Req.Response.get_header("www-authenticate") |> List.first("")
    fields = ~r/(\w+)="([^"]*)"/ |> Regex.scan(header) |> Map.new(fn [_all, key, value] -> {key, value} end)

    with "Bearer " <> _fields <- header,
         realm when is_binary(realm) <- fields["realm"],
         true <- authority(realm) == authority(url()) do
      {:ok, realm, Map.to_list(Map.take(fields, ["service", "scope"]))}
    else
      _other -> {:error, :unreadable}
    end
  end

  defp authority(address), do: address |> URI.parse() |> Map.take([:scheme, :host, :port])

  # An index names each image's platform (an attestation's is unknown/unknown); a single image's is
  # in its config.
  defp platforms(_name, %{"manifests" => manifests}, _headers) when is_list(manifests) do
    {:ok, for(%{"platform" => %{"os" => os, "architecture" => arch}} <- manifests, os != "unknown", uniq: true, do: "#{os}-#{arch}")}
  end

  defp platforms(name, %{"config" => %{"digest" => digest}}, headers) do
    with {:ok, %{status: 200, body: body}} <- get(url() <> "/v2/#{name}/blobs/#{digest}", headers),
         {:ok, %{"os" => os, "architecture" => arch}} <- decode(body) do
      {:ok, ["#{os}-#{arch}"]}
    else
      {:ok, %{status: _status}} = answer -> refused(answer)
      {:error, :unreachable} -> {:error, :unreachable}
      _other -> {:error, :unreadable}
    end
  end

  defp platforms(_name, _document, _headers), do: {:error, :unreadable}

  defp refused({:ok, %{status: 404}}), do: {:error, :not_published}
  defp refused({:ok, %{status: status}}) when status in [401, 403], do: {:error, {:refused, status}}
  defp refused({:ok, %{status: status}}), do: {:error, {:answered, status}}
  defp refused({:error, :unreachable}), do: {:error, :unreachable}

  # The body as it came: the digest is its SHA-256.
  defp get(address, headers, params \\ []) do
    options = [method: :get, url: address, headers: headers, params: params, decode_body: false, compressed: false]

    case Driver.request(options) do
      {:error, {:unreachable, _how}} -> {:error, :unreachable}
      answer -> answer
    end
  end

  defp decode(body) do
    case Jason.decode(body) do
      {:ok, %{} = document} -> {:ok, document}
      _other -> {:error, :unreadable}
    end
  end

  defp url, do: config()[:url] || "https://" <> @host
  defp config, do: Application.get_env(:symphony_elixir, :image_registry, [])
end
