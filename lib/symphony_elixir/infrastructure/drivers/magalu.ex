defmodule SymphonyElixir.Infrastructure.Drivers.Magalu do
  @moduledoc """
  The driver of Magalu Cloud. Its check lists the availability zones of the provider's first
  region with the account's API key (`GET <api_url>/<region>/compute/v1/availability-zones`,
  header `x-api-key`): an answer of 200 with a list accepts the key, 401 or 403 refuses it. The
  API's address is the provider row's `api_url`, `https://api.magalu.cloud` when the row has none.
  """

  @behaviour SymphonyElixir.Infrastructure.Drivers.Driver

  alias SymphonyElixir.Infrastructure.Drivers.Driver

  @api_url "https://api.magalu.cloud"
  @region "br-se1"

  @impl true
  def check(%{credentials: credentials, provider: provider}) do
    region = List.first(Map.get(provider, :regions) || []) || @region
    url = (Map.get(provider, :api_url) || @api_url) <> "/" <> region <> "/compute/v1/availability-zones"

    case Driver.request(method: :get, url: url, headers: [{"x-api-key", Map.get(credentials, "api_key", "")}]) do
      {:ok, %{status: 200, body: %{"results" => zones}}} when is_list(zones) -> {:ok, %{}}
      {:ok, %{status: 200}} -> Driver.unreadable()
      {:ok, %{status: status}} -> Driver.refusal(status, "API key")
      {:error, {:unreachable, how}} -> Driver.unreachable("Magalu Cloud", how, "list its availability zones")
    end
  end

  @impl true
  def sizes, do: {:error, :not_yet}

  @impl true
  def resources(_host), do: {:error, :not_yet}

  @impl true
  def user_data(_host), do: {:error, :not_yet}
end
