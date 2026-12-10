defmodule SymphonyElixir.Infrastructure.Drivers.Cloudflare do
  @moduledoc """
  The driver of Cloudflare, a domain provider. Its check verifies the account's API token
  (`GET <api_url>/user/tokens/verify`, `Authorization: Bearer`): an answer of 200 whose token is
  `active` accepts it, 401 or 403 refuses it, and a token that is not active (expired, disabled)
  is refused with its status. A token that passes then lists the zones it sees (`GET
  <api_url>/zones`, 50 a page, at most 20 pages), and the check answers their names. The API's
  address is the provider row's `api_url`, `https://api.cloudflare.com/client/v4` when the row has
  none.

  Symphony's public address through Cloudflare (`SymphonyElixir.Infrastructure.Address`) is a named
  tunnel whose configuration Cloudflare keeps, and a proxied CNAME to it. Each call below is one step
  of it, taking the same `credentials` and `provider` as the check, and answers what it found or
  `{:refused, reason}`, a sentence that names the step and the answer's status, never the token:

  - `zone/2` finds a zone by name and the account that holds it (`GET /zones?name=`).
  - `ensure_tunnel/3` finds the account's tunnel by name, or creates it with its configuration kept
    by Cloudflare (`config_src: cloudflare`); `tunnel_token/3` reads the token `cloudflared` runs it
    with; `put_ingress/4` replaces its ingress rules; `tunnel_status/3` reads whether a connector is
    connected (`healthy`); `delete_tunnel/3` deletes it, a tunnel already gone included.
  - `ensure_cname/4` points a name at a target with one proxied CNAME: the record the name has is
    updated, never a second one made, and a name that holds another type of record is refused;
    `delete_cname/4` deletes the record only while it still points at the target.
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

  # Symphony's public address: the tunnel and its DNS record.

  @typedoc "What every call is given: the account's credentials and its provider's row, as `check/1`."
  @type input :: %{credentials: %{optional(String.t()) => String.t()}, provider: map()}

  @typedoc "One ingress rule of a tunnel, as Cloudflare's API takes it."
  @type ingress_rule :: %{required(String.t()) => String.t()}

  @doc "The zone named `name` that the token sees, with the id of the account that holds it."
  @spec zone(input(), String.t()) :: {:ok, %{zone_id: String.t(), account_id: String.t()}} | {:refused, String.t()}
  def zone(input, name) when is_binary(name) do
    case call(input, :get, "/zones", params: [name: name]) do
      {:ok, [%{"id" => zone_id, "account" => %{"id" => account_id}} | _rest]} -> {:ok, %{zone_id: zone_id, account_id: account_id}}
      {:ok, list} when is_list(list) -> {:refused, "The API token sees no zone named #{name}."}
      {:ok, _other} -> Driver.unreadable()
      {:error, status} -> refused(status, "read the zone #{name}")
    end
  end

  @doc "The id of the account's tunnel named `name`, created (its configuration kept by Cloudflare) when it has none."
  @spec ensure_tunnel(input(), String.t(), String.t()) :: {:ok, String.t()} | {:refused, String.t()}
  def ensure_tunnel(input, account_id, name) do
    case call(input, :get, "/accounts/#{account_id}/cfd_tunnel", params: [name: name, is_deleted: false]) do
      {:ok, [%{"id" => id} | _rest]} -> {:ok, id}
      {:ok, list} when is_list(list) -> create_tunnel(input, account_id, name)
      {:ok, _other} -> Driver.unreadable()
      {:error, status} -> refused(status, "read the account's tunnels")
    end
  end

  defp create_tunnel(input, account_id, name) do
    case call(input, :post, "/accounts/#{account_id}/cfd_tunnel", json: %{name: name, config_src: "cloudflare"}) do
      {:ok, %{"id" => id}} when is_binary(id) -> {:ok, id}
      {:ok, _other} -> Driver.unreadable()
      {:error, status} -> refused(status, "create a tunnel")
    end
  end

  @doc "The token `cloudflared tunnel run` runs the tunnel with."
  @spec tunnel_token(input(), String.t(), String.t()) :: {:ok, String.t()} | {:refused, String.t()}
  def tunnel_token(input, account_id, tunnel_id) do
    case call(input, :get, "/accounts/#{account_id}/cfd_tunnel/#{tunnel_id}/token") do
      {:ok, token} when is_binary(token) and token != "" -> {:ok, token}
      {:ok, _other} -> Driver.unreadable()
      {:error, status} -> refused(status, "read the tunnel's token")
    end
  end

  @doc "Replaces the tunnel's ingress rules with `rules`."
  @spec put_ingress(input(), String.t(), String.t(), [ingress_rule()]) :: :ok | {:refused, String.t()}
  def put_ingress(input, account_id, tunnel_id, rules) when is_list(rules) do
    case call(input, :put, "/accounts/#{account_id}/cfd_tunnel/#{tunnel_id}/configurations", json: %{config: %{ingress: rules}}) do
      {:ok, _result} -> :ok
      {:error, status} -> refused(status, "configure the tunnel")
    end
  end

  @doc "The tunnel's status as Cloudflare sees it: `healthy` once a connector is connected."
  @spec tunnel_status(input(), String.t(), String.t()) :: {:ok, String.t()} | {:refused, String.t()}
  def tunnel_status(input, account_id, tunnel_id) do
    case call(input, :get, "/accounts/#{account_id}/cfd_tunnel/#{tunnel_id}") do
      {:ok, %{"status" => status}} when is_binary(status) -> {:ok, status}
      {:ok, _other} -> Driver.unreadable()
      {:error, status} -> refused(status, "read the tunnel")
    end
  end

  @doc "Deletes the tunnel; one already gone is deleted."
  @spec delete_tunnel(input(), String.t(), String.t()) :: :ok | {:refused, String.t()}
  def delete_tunnel(input, account_id, tunnel_id) do
    case call(input, :delete, "/accounts/#{account_id}/cfd_tunnel/#{tunnel_id}") do
      {:ok, _result} -> :ok
      {:error, 404} -> :ok
      {:error, status} -> refused(status, "delete the tunnel")
    end
  end

  @doc """
  Points `name` at `target` with one proxied CNAME in the zone, and answers the record's id: the
  name's CNAME is updated, a new one is made only when the name has none, and a name holding
  another type of record is refused, since that record is a person's.
  """
  @spec ensure_cname(input(), String.t(), String.t(), String.t()) :: {:ok, String.t()} | {:refused, String.t()}
  def ensure_cname(input, zone_id, name, target) do
    record = %{type: "CNAME", name: name, content: target, proxied: true, comment: "Symphony's public address"}

    case call(input, :get, "/zones/#{zone_id}/dns_records", params: [name: name]) do
      {:ok, []} -> write_cname(input, :post, "/zones/#{zone_id}/dns_records", record)
      {:ok, [%{"type" => "CNAME", "id" => id} | _rest]} -> write_cname(input, :patch, "/zones/#{zone_id}/dns_records/#{id}", record)
      {:ok, [%{"type" => type} | _rest]} -> {:refused, "#{name} already has a#{article(type)} #{type} record: remove it in Cloudflare, or choose another name."}
      {:ok, _other} -> Driver.unreadable()
      {:error, status} -> refused(status, "read the DNS records of #{name}")
    end
  end

  defp write_cname(input, method, path, record) do
    case call(input, method, path, json: record) do
      {:ok, %{"id" => id}} when is_binary(id) -> {:ok, id}
      {:ok, _other} -> Driver.unreadable()
      {:error, status} -> refused(status, "set the DNS record of #{record.name}")
    end
  end

  @doc "Deletes the DNS record `record_id` while it still points at `target`; one gone or pointing elsewhere is left."
  @spec delete_cname(input(), String.t(), String.t(), String.t()) :: :ok | {:refused, String.t()}
  def delete_cname(input, zone_id, record_id, target) do
    case call(input, :get, "/zones/#{zone_id}/dns_records/#{record_id}") do
      {:ok, %{"content" => ^target}} -> delete_record(input, zone_id, record_id)
      {:ok, _elsewhere} -> :ok
      {:error, 404} -> :ok
      {:error, status} -> refused(status, "read the DNS record")
    end
  end

  defp delete_record(input, zone_id, record_id) do
    case call(input, :delete, "/zones/#{zone_id}/dns_records/#{record_id}") do
      {:ok, _result} -> :ok
      {:error, 404} -> :ok
      {:error, status} -> refused(status, "delete the DNS record")
    end
  end

  # One request: `{:ok, result}` for a 2xx answer that carries `result`, `{:error, status}` for any
  # other status, `{:error, :unreachable}` when none came back, `{:error, :unreadable}` for a 2xx
  # answer without its `result`.
  defp call(%{credentials: credentials, provider: provider}, method, path, options \\ []) do
    api_url = Map.get(provider, :api_url) || @api_url
    headers = [{"authorization", "Bearer " <> Map.get(credentials, "api_token", "")}]

    case Driver.request([method: method, url: api_url <> path, headers: headers] ++ options) do
      {:ok, %{status: status, body: %{"result" => result}}} when status in 200..299 -> {:ok, result}
      {:ok, %{status: status}} when status in 200..299 -> {:error, :unreadable}
      {:ok, %{status: status}} -> {:error, status}
      {:error, :unreachable} -> {:error, :unreachable}
    end
  end

  defp refused(:unreachable, _doing), do: Driver.unreachable()
  defp refused(:unreadable, _doing), do: Driver.unreadable()
  defp refused(status, doing) when status in [401, 403], do: {:refused, "The API token may not #{doing} (#{status})."}
  defp refused(status, doing), do: {:refused, "Cloudflare answered with an error (#{status}) when asked to #{doing}."}

  defp article(type), do: if(String.starts_with?(type, ["A", "AAAA", "M", "N", "S"]), do: "n", else: "")

  @impl true
  def sizes, do: {:error, :not_yet}

  @impl true
  def resources(_domain), do: {:error, :not_yet}

  @impl true
  def user_data(_host), do: {:error, :not_yet}
end
