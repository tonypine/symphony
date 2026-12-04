defmodule SymphonyElixir.Infrastructure.Drivers.Cloudflare do
  @moduledoc """
  The driver of Cloudflare, a domain provider. Its check verifies the account's API token
  (`GET <api_url>/user/tokens/verify`, `Authorization: Bearer`): an answer of 200 whose token is
  `active` accepts it, 401 or 403 refuses it, and a token that is not active (expired, disabled)
  is refused with its status. A token that passes then lists the zones it sees (`GET
  <api_url>/zones`, 50 a page, at most 20 pages), and the check answers their names. The API's
  address is the provider row's `api_url`, `https://api.cloudflare.com/client/v4` when the row has
  none.
  """

  @behaviour SymphonyElixir.Infrastructure.Drivers.Driver

  alias SymphonyElixir.Infrastructure.Drivers.Driver

  @api_url "https://api.cloudflare.com/client/v4"
  @per_page 50
  @max_pages 20

  @impl true
  def check(%{credentials: credentials, provider: provider}) do
    api_url = Map.get(provider, :api_url) || @api_url
    headers = [{"authorization", "Bearer " <> Map.get(credentials, "api_token", "")}]

    case Driver.request(method: :get, url: api_url <> "/user/tokens/verify", headers: headers) do
      {:ok, %{status: 200, body: %{"result" => %{"status" => "active"}}}} -> zones(api_url, headers, 1, [])
      {:ok, %{status: 200, body: %{"result" => %{"status" => status}}}} when is_binary(status) -> {:refused, "The API token is not active (#{status})."}
      {:ok, %{status: 200}} -> Driver.unreadable()
      {:ok, %{status: status}} -> Driver.refusal(status, "API token")
      {:error, :unreachable} -> Driver.unreachable()
    end
  end

  defp zones(api_url, headers, page, found) do
    params = [page: page, per_page: @per_page]

    case Driver.request(method: :get, url: api_url <> "/zones", params: params, headers: headers) do
      {:ok, %{status: 200, body: %{"result" => zones} = body}} when is_list(zones) ->
        found = found ++ for(%{"name" => name} <- zones, is_binary(name), do: name)
        if page < min(total_pages(body), @max_pages), do: zones(api_url, headers, page + 1, found), else: {:ok, %{zones: Enum.sort(found)}}

      {:ok, %{status: 200}} ->
        Driver.unreadable()

      {:ok, %{status: status}} ->
        Driver.refusal(status, "API token")

      {:error, :unreachable} ->
        Driver.unreachable()
    end
  end

  defp total_pages(%{"result_info" => %{"total_pages" => total}}) when is_integer(total), do: total
  defp total_pages(_body), do: 1

  @impl true
  def sizes, do: {:error, :not_yet}

  @impl true
  def resources(_domain), do: {:error, :not_yet}

  @impl true
  def user_data(_host), do: {:error, :not_yet}
end
