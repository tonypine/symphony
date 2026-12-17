defmodule SymphonyElixir.Infrastructure.Drivers.Cloudstack do
  @moduledoc """
  The driver of every CloudStack cloud (Locaweb Cloud among them). Its check lists the zones the
  account sees (`command=listZones`) at the API address of the provider row (`api_url`, the cloud's
  `/client/api`), signed as CloudStack requires: the parameters sorted by name, each value
  URL-encoded, the whole query lowercased and signed with HMAC-SHA1 under the account's
  `secret_key`, the signature in Base64. An answer of 200 with a `listzonesresponse` accepts the
  keys, 401 or 403 refuses them. A provider row with no `api_url` is refused before any request:
  the address is data on the row, never a constant here.
  """

  @behaviour SymphonyElixir.Infrastructure.Drivers.Driver

  alias SymphonyElixir.Infrastructure.Drivers.Driver

  @impl true
  def check(%{credentials: credentials, provider: provider}) do
    case Map.get(provider, :api_url) do
      api_url when is_binary(api_url) and api_url != "" -> list_zones(api_url, credentials, Map.get(provider, :name) || "The provider")
      _none -> {:refused, "The provider has no API address."}
    end
  end

  defp list_zones(api_url, credentials, name) do
    params = [{"apikey", Map.get(credentials, "api_key", "")}, {"command", "listZones"}, {"response", "json"}]
    url = api_url <> "?" <> signed_query(params, Map.get(credentials, "secret_key", ""))

    case Driver.request(method: :get, url: url) do
      {:ok, %{status: 200, body: %{"listzonesresponse" => %{}}}} -> {:ok, %{}}
      {:ok, %{status: 200}} -> Driver.unreadable()
      {:ok, %{status: status}} -> Driver.refusal(status, "API key")
      {:error, {:unreachable, how}} -> Driver.unreachable(name, how, "list its zones")
    end
  end

  @doc """
  The query string of a CloudStack call with `params`, signed with `secret_key`: the parameters
  sorted by name, each value URL-encoded (a space as `%20`), and `signature` the Base64 HMAC-SHA1
  of the lowercased query.
  """
  @spec signed_query([{String.t(), String.t()}], String.t()) :: String.t()
  def signed_query(params, secret_key) do
    query =
      params
      |> Enum.sort_by(fn {name, _value} -> String.downcase(name) end)
      |> Enum.map_join("&", fn {name, value} -> name <> "=" <> encode(value) end)

    signature = :hmac |> :crypto.mac(:sha, secret_key, String.downcase(query)) |> Base.encode64()
    query <> "&signature=" <> encode(signature)
  end

  defp encode(value), do: value |> URI.encode_www_form() |> String.replace("+", "%20")

  @impl true
  def sizes, do: {:error, :not_yet}

  @impl true
  def resources(_host), do: {:error, :not_yet}

  @impl true
  def user_data(_host), do: {:error, :not_yet}
end
