defmodule SymphonyElixir.Infrastructure.Drivers.Cloudflare do
  @moduledoc """
  The driver of Cloudflare, a domain provider. Its check verifies the account's API token
  (`GET <api_url>/user/tokens/verify`, `Authorization: Bearer`): an answer of 200 whose token is
  `active` accepts it, 401 or 403 refuses it, and a token that is not active (expired, disabled)
  is refused with its status. A token that passes then lists the zones it sees (`GET
  <api_url>/zones`, 50 a page, at most 20 pages), and the check answers their names.

  It then checks the permissions a switch of Symphony's address needs, without changing anything: a
  write with an empty body, which Cloudflare refuses as invalid (400) when the token may write there
  and with 401 or 403 when it may not. `Cloudflare Tunnel Edit` on each zone's account (`POST
  /accounts/<id>/cfd_tunnel`): an account the token may not is refused, naming it. `DNS Edit` on each
  zone (`POST /zones/<id>/dns_records`): a zone the token may not write is left out of the zones, and
  a token that may write none is refused, naming them. The API's
  address is the provider row's `api_url`, else the app configuration's (`:cloudflare` `api_url`, set
  at start only, never through the API or the app: the end-to-end test points it at a stand-in), else
  `https://api.cloudflare.com/client/v4`.

  Symphony's public address through Cloudflare (`SymphonyElixir.Infrastructure.Address`) is a named
  tunnel whose configuration Cloudflare keeps, and a proxied CNAME to it. Each call below is one step
  of it, taking the same `credentials` and `provider` as the check, and answers what it found,
  `{:refused, reason}`, a sentence that names the step and the answer's status, never the token, or
  `{:unanswered, reason}` when Cloudflare gave no answer of its own (a timeout, a closed connection, a
  gateway's 502, 504 or 52x): a write that ends so is neither done nor refused, and may still be done
  after later ones (`SymphonyElixir.Infrastructure.HostTunnel`):

  - `zone/2` finds a zone by name and the account that holds it (`GET /zones?name=`).
  - `ensure_tunnel/3` finds the account's tunnel by name, or creates it with its configuration kept
    by Cloudflare (`config_src: cloudflare`), and says which (`created`); `tunnel_token/3` reads the
    token `cloudflared` runs it with; `put_ingress/4` replaces its ingress rules; `tunnel_status/3`
    reads whether a connector is connected (`healthy`, or `degraded` with some connections down);
    `delete_tunnel/3` clears its connections first (Cloudflare refuses to delete a tunnel that has
    some), then deletes it, a tunnel already gone included.
  - `ensure_cname/4` points a name at a target with one proxied CNAME: the record the name has is
    updated, never a second one made, and a name that holds another type of record is refused; it
    says whether it made the record (`created`) and what an updated one pointed at (`previous`), so
    a failed switch puts it back (`restore_cname/5`). `delete_cname/4` deletes the record only while
    it still points at the target. `symphony_cname/3` finds the CNAME Symphony set on a name (by its
    comment) and the tunnel it points at, for leftovers whose ids were never kept.
  """

  @behaviour SymphonyElixir.Infrastructure.Drivers.Driver

  alias SymphonyElixir.Infrastructure.Drivers.Driver

  @api_url "https://api.cloudflare.com/client/v4"
  @per_page 50
  @comment "Symphony's public address"
  @max_pages 20

  # A provider row's own, else the one this build was started with (`config :symphony_elixir,
  # :cloudflare, api_url: ...`, read from the app's configuration only: the end-to-end test's
  # stand-in), else Cloudflare's.
  defp api_url(provider), do: Map.get(provider, :api_url) || Application.get_env(:symphony_elixir, :cloudflare, [])[:api_url] || @api_url

  @impl true
  def check(%{credentials: credentials, provider: provider}) do
    api_url = api_url(provider)
    headers = [{"authorization", "Bearer " <> Map.get(credentials, "api_token", "")}]

    case Driver.request(method: :get, url: api_url <> "/user/tokens/verify", headers: headers) do
      {:ok, %{status: 200, body: %{"result" => %{"status" => "active"}}}} ->
        with {:ok, zones} <- zones(api_url, headers, 1, []), do: permitted(api_url, headers, zones)

      {:ok, %{status: 200, body: %{"result" => %{"status" => status}}}} when is_binary(status) ->
        {:refused, "The API token is not active (#{status})."}

      {:ok, %{status: 200}} ->
        Driver.unreadable()

      {:ok, %{status: status}} ->
        Driver.refusal(status, "API token")

      {:error, {:unreachable, how}} ->
        Driver.unreachable("Cloudflare", how, "check the API token")
    end
  end

  defp zones(api_url, headers, page, found) do
    params = [page: page, per_page: @per_page]

    case Driver.request(method: :get, url: api_url <> "/zones", params: params, headers: headers) do
      {:ok, %{status: 200, body: %{"result" => zones} = body}} when is_list(zones) ->
        named = for %{"name" => name} = zone <- zones, is_binary(name), do: %{name: name, id: zone["id"], account: zone["account"]}
        found = found ++ named
        if page < min(total_pages(body), @max_pages), do: zones(api_url, headers, page + 1, found), else: {:ok, found}

      {:ok, %{status: 200}} ->
        Driver.unreadable()

      {:ok, %{status: status}} ->
        Driver.refusal(status, "API token")

      {:error, {:unreachable, how}} ->
        Driver.unreachable("Cloudflare", how, "list the API token's zones")
    end
  end

  # The permissions a switch needs, each probed with a write Cloudflare refuses as invalid. A token
  # can't read its own permissions (that takes API Tokens Read, one more to grant), and a read
  # proves only Read: an empty write is the one way to ask that changes nothing. Cloudflare checks
  # the token before the body, so a refusal is its authentication error (code 10000 or 9109,
  # status 401 or 403), and anything else (the invalid body's 400) means it would write.
  defp permitted(api_url, headers, zones) do
    accounts = zones |> Enum.map(& &1.account) |> Enum.filter(&match?(%{"id" => id} when is_binary(id), &1)) |> Enum.uniq_by(& &1["id"])

    with :ok <- Enum.reduce_while(accounts, :ok, fn account, :ok -> tunnels_permitted(api_url, headers, account) end) do
      {writable, read_only} = Enum.split_with(zones, &dns_permitted?(api_url, headers, &1))

      case {writable, read_only} do
        {[], [_ | _]} -> {:refused, "The API token lacks DNS Edit on #{Enum.map_join(read_only, ", ", & &1.name)}."}
        _some -> {:ok, %{zones: writable |> Enum.map(& &1.name) |> Enum.sort()}}
      end
    end
  end

  defp tunnels_permitted(api_url, headers, %{"id" => id} = account) do
    case probe(api_url <> "/accounts/#{id}/cfd_tunnel", headers) do
      :permitted -> {:cont, :ok}
      :refused -> {:halt, {:refused, "The API token lacks Cloudflare Tunnel Edit on the account #{account["name"] || id}."}}
      {:refused, _sentence} = refused -> {:halt, refused}
    end
  end

  defp dns_permitted?(_api_url, _headers, %{id: nil}), do: true
  defp dns_permitted?(api_url, headers, zone), do: probe(api_url <> "/zones/#{zone.id}/dns_records", headers) == :permitted

  defp probe(url, headers) do
    case Driver.request(method: :post, url: url, headers: headers, json: %{}) do
      {:ok, %{status: status}} when status in [401, 403] -> :refused
      {:ok, %{status: status, body: body}} when status in 400..499 or status in 200..299 -> refused_or_permitted(body)
      {:ok, %{status: status}} -> Driver.refusal(status, "API token")
      {:error, {:unreachable, how}} -> Driver.unreachable("Cloudflare", how, "check the API token's permissions")
    end
  end

  defp refused_or_permitted(%{"errors" => errors}) when is_list(errors) do
    if Enum.any?(errors, &(is_map(&1) and &1["code"] in [10_000, 9_109])), do: :refused, else: :permitted
  end

  defp refused_or_permitted(_body), do: :permitted

  defp total_pages(%{"result_info" => %{"total_pages" => total}}) when is_integer(total), do: total
  defp total_pages(_body), do: 1

  # Symphony's public address: the tunnel and its DNS record.

  @typedoc "What every call is given: the account's credentials and its provider's row, as `check/1`."
  @type input :: %{credentials: %{optional(String.t()) => String.t()}, provider: map()}

  @typedoc "Why a call was not done: `refused` by an answer, or `unanswered`, where a write may be done all the same."
  @type failure :: {:refused, String.t()} | {:unanswered, String.t()}

  @typedoc "One ingress rule of a tunnel, as Cloudflare's API takes it."
  @type ingress_rule :: %{required(String.t()) => String.t()}

  @doc "The zone named `name` that the token sees, with the id of the account that holds it."
  @spec zone(input(), String.t()) :: {:ok, %{zone_id: String.t(), account_id: String.t()}} | failure()
  def zone(input, name) when is_binary(name) do
    case find_zone(input, name) do
      {:ok, nil} -> {:refused, "The API token sees no zone named #{name}."}
      found -> found
    end
  end

  @doc "`zone/2`, with nil when the token sees no zone of that name (deleted, or never there)."
  @spec find_zone(input(), String.t()) ::
          {:ok, %{zone_id: String.t(), account_id: String.t()} | nil} | failure()
  def find_zone(input, name) when is_binary(name) do
    case call(input, :get, "/zones", params: [name: name]) do
      {:ok, [%{"id" => zone_id, "account" => %{"id" => account_id}} | _rest]} -> {:ok, %{zone_id: zone_id, account_id: account_id}}
      {:ok, list} when is_list(list) -> {:ok, nil}
      {:ok, _other} -> Driver.unreadable()
      {:error, status} -> refused(status, "read the zone #{name}")
    end
  end

  @doc "The id of the account's tunnel named `name`, created (its configuration kept by Cloudflare) when it has none; `created` says which."
  @spec ensure_tunnel(input(), String.t(), String.t()) ::
          {:ok, %{id: String.t(), created: boolean()}} | failure()
  def ensure_tunnel(input, account_id, name) do
    case find_tunnel(input, account_id, name) do
      {:ok, nil} -> create_tunnel(input, account_id, name)
      {:ok, id} -> {:ok, %{id: id, created: false}}
      refused -> refused
    end
  end

  @doc "The id of the account's tunnel `name`, nil when it has none."
  @spec find_tunnel(input(), String.t(), String.t()) :: {:ok, String.t() | nil} | failure()
  def find_tunnel(input, account_id, name) do
    case call(input, :get, "/accounts/#{account_id}/cfd_tunnel", params: [name: name, is_deleted: false]) do
      {:ok, [%{"id" => id} | _rest]} -> {:ok, id}
      {:ok, []} -> {:ok, nil}
      {:ok, _other} -> Driver.unreadable()
      {:error, status} -> refused(status, "read the account's tunnels")
    end
  end

  defp create_tunnel(input, account_id, name) do
    case call(input, :post, "/accounts/#{account_id}/cfd_tunnel", json: %{name: name, config_src: "cloudflare"}) do
      {:ok, %{"id" => id}} when is_binary(id) -> {:ok, %{id: id, created: true}}
      {:ok, _other} -> refused(unread(:post), "create a tunnel")
      {:error, status} -> refused(status, "create a tunnel")
    end
  end

  @doc "The token `cloudflared tunnel run` runs the tunnel with."
  @spec tunnel_token(input(), String.t(), String.t()) :: {:ok, String.t()} | failure()
  def tunnel_token(input, account_id, tunnel_id) do
    case call(input, :get, "/accounts/#{account_id}/cfd_tunnel/#{tunnel_id}/token") do
      {:ok, token} when is_binary(token) and token != "" -> {:ok, token}
      {:ok, _other} -> Driver.unreadable()
      {:error, status} -> refused(status, "read the tunnel's token")
    end
  end

  @doc "Replaces the tunnel's ingress rules with `rules`, and what else is set of it with nothing."
  @spec put_ingress(input(), String.t(), String.t(), [ingress_rule()]) :: :ok | failure()
  def put_ingress(input, account_id, tunnel_id, rules) when is_list(rules),
    do: put_configuration(input, account_id, tunnel_id, %{"ingress" => rules})

  @doc "Replaces the tunnel's whole configuration, as `configuration/3` gives it."
  @spec put_configuration(input(), String.t(), String.t(), map()) :: :ok | failure()
  def put_configuration(input, account_id, tunnel_id, %{"ingress" => _rules} = configuration) do
    case call(input, :put, "/accounts/#{account_id}/cfd_tunnel/#{tunnel_id}/configurations", json: %{config: configuration}) do
      {:ok, _result} -> :ok
      {:error, status} -> refused(status, "configure the tunnel")
    end
  end

  @doc "The tunnel's status as Cloudflare sees it: `healthy` once a connector is connected, `degraded` with some of its connections down."
  @spec tunnel_status(input(), String.t(), String.t()) :: {:ok, String.t()} | failure()
  def tunnel_status(input, account_id, tunnel_id) do
    case call(input, :get, "/accounts/#{account_id}/cfd_tunnel/#{tunnel_id}") do
      {:ok, %{"status" => status}} when is_binary(status) -> {:ok, status}
      {:ok, _other} -> Driver.unreadable()
      {:error, status} -> refused(status, "read the tunnel")
    end
  end

  @doc "Clears the tunnel's connections, then deletes it; one already gone is deleted."
  @spec delete_tunnel(input(), String.t(), String.t()) :: :ok | failure()
  def delete_tunnel(input, account_id, tunnel_id) do
    with :ok <- clear_connections(input, account_id, tunnel_id), do: delete_cleared(input, account_id, tunnel_id)
  end

  defp clear_connections(input, account_id, tunnel_id) do
    case call(input, :delete, "/accounts/#{account_id}/cfd_tunnel/#{tunnel_id}/connections") do
      {:ok, _result} -> :ok
      {:error, 404} -> :ok
      {:error, status} -> refused(status, "clear the tunnel's connections")
    end
  end

  defp delete_cleared(input, account_id, tunnel_id) do
    case call(input, :delete, "/accounts/#{account_id}/cfd_tunnel/#{tunnel_id}") do
      {:ok, _result} -> :ok
      {:error, 404} -> :ok
      {:error, status} -> refused(status, "delete the tunnel")
    end
  end

  @doc """
  Points `name` at `target` with one proxied CNAME in the zone, and answers the record's id, whether
  it made it (`created`) and what an updated one was before (`previous`, nil for one made: its
  `content`, `proxied`, `comment` and `ttl` as found):
  the name's CNAME is updated, a new one is made only when the name has none, and a name holding
  another type of record is refused, since that record is a person's.
  """
  @spec ensure_cname(input(), String.t(), String.t(), String.t()) ::
          {:ok, %{id: String.t(), created: boolean(), previous: map() | nil}} | failure()
  def ensure_cname(input, zone_id, name, target) do
    record = %{type: "CNAME", name: name, content: target, proxied: true, comment: @comment}

    case call(input, :get, "/zones/#{zone_id}/dns_records", params: [name: name]) do
      {:ok, []} ->
        with {:ok, id} <- write_cname(input, :post, "/zones/#{zone_id}/dns_records", record), do: {:ok, %{id: id, created: true, previous: nil}}

      {:ok, [%{"type" => "CNAME", "id" => id} = found | _rest]} ->
        with {:ok, id} <- write_cname(input, :patch, "/zones/#{zone_id}/dns_records/#{id}", record),
             do: {:ok, %{id: id, created: false, previous: Map.take(found, ["content", "proxied", "comment", "ttl"])}}

      {:ok, [%{"type" => type} | _rest]} ->
        {:refused, "#{name} already has a#{article(type)} #{type} record: remove it in Cloudflare, or choose another name."}

      {:ok, _other} ->
        Driver.unreadable()

      {:error, status} ->
        refused(status, "read the DNS records of #{name}")
    end
  end

  @doc """
  Puts the CNAME `record_id` back as it was before a switch changed it: `previous` is what
  `ensure_cname/4` found (`content`, `proxied`, `comment`, `ttl`; a record kept before those were
  is its content alone). A comment it didn't have is cleared.
  """
  @spec restore_cname(input(), String.t(), String.t(), String.t(), map() | String.t()) :: :ok | failure()
  def restore_cname(input, zone_id, record_id, name, content) when is_binary(content),
    do: restore_cname(input, zone_id, record_id, name, %{"content" => content})

  def restore_cname(input, zone_id, record_id, name, previous) do
    as_found = %{"comment" => previous["comment"] || ""} |> Map.merge(Map.take(previous, ["content", "proxied", "ttl"]))
    body = Map.merge(%{"type" => "CNAME", "name" => name}, as_found)

    case call(input, :patch, "/zones/#{zone_id}/dns_records/#{record_id}", json: body) do
      {:ok, _result} -> :ok
      {:error, 404} -> :ok
      {:error, status} -> refused(status, "put the DNS record of #{name} back")
    end
  end

  @doc """
  The CNAME Symphony set on `name` (its comment is Symphony's) and the id of the tunnel it points at;
  nil when the name has none.
  """
  @spec symphony_cname(input(), String.t(), String.t()) ::
          {:ok, %{id: String.t(), tunnel_id: String.t()} | nil} | failure()
  def symphony_cname(input, zone_id, name) do
    case call(input, :get, "/zones/#{zone_id}/dns_records", params: [name: name]) do
      {:ok, records} when is_list(records) -> {:ok, Enum.find_value(records, &ours/1)}
      {:ok, _other} -> Driver.unreadable()
      {:error, status} -> refused(status, "read the DNS records of #{name}")
    end
  end

  defp ours(%{"type" => "CNAME", "comment" => @comment, "id" => id, "content" => content}) when is_binary(content) do
    case String.split(content, ".cfargotunnel.com") do
      [tunnel_id, ""] -> %{id: id, tunnel_id: tunnel_id}
      _other -> nil
    end
  end

  defp ours(_record), do: nil

  # An environment's address (`SymphonyElixir.Infrastructure.Deploys`): a record is Symphony's to
  # change only when its comment says it made it for that environment.

  @doc "The zone `hostname` is in (the longest the token sees) and the account that holds it."
  @spec zone_of(input(), String.t()) ::
          {:ok, %{zone: String.t(), zone_id: String.t(), account_id: String.t()}} | failure()
  def zone_of(input, hostname) when is_binary(hostname) do
    labels = String.split(hostname, ".")
    names = for count <- length(labels)..2//-1, do: labels |> Enum.take(-count) |> Enum.join(".")

    Enum.reduce_while(names, {:refused, "The API token sees no zone #{hostname} is in."}, fn name, none ->
      case find_zone(input, name) do
        {:ok, nil} -> {:cont, none}
        {:ok, found} -> {:halt, {:ok, Map.put(found, :zone, name)}}
        refused -> {:halt, refused}
      end
    end)
  end

  @doc """
  What `name` holds in the zone: `:none`, the CNAME Symphony made with `comment` (`{:own, id}`), or a
  refusal naming the record someone else made.
  """
  @spec own_record(input(), String.t(), String.t(), String.t()) ::
          {:ok, :none | {:own, String.t()}} | failure()
  def own_record(input, zone_id, name, comment) do
    case call(input, :get, "/zones/#{zone_id}/dns_records", params: [name: name]) do
      {:ok, []} ->
        {:ok, :none}

      {:ok, [_ | _] = records} ->
        case Enum.find(records, &(not match?(%{"type" => "CNAME", "comment" => ^comment}, &1))) do
          nil -> {:ok, {:own, hd(records)["id"]}}
          %{"type" => type} -> {:refused, "#{name} already has a#{article(type)} #{type} record Symphony didn't make: remove it in Cloudflare, or choose another name."}
        end

      {:ok, _other} ->
        Driver.unreadable()

      {:error, status} ->
        refused(status, "read the DNS records of #{name}")
    end
  end

  @doc """
  Points `name` at `target` with a proxied CNAME that carries `comment`: made when the name has no
  record, changed when it is the one `comment` marks, refused for any other (`own_record/4`).
  `created` says whether this call made it.
  """
  @spec claim_cname(input(), String.t(), String.t(), String.t(), String.t()) ::
          {:ok, %{id: String.t(), created: boolean()}} | failure()
  def claim_cname(input, zone_id, name, target, comment) do
    record = %{type: "CNAME", name: name, content: target, proxied: true, comment: comment}

    with {:ok, found} <- own_record(input, zone_id, name, comment),
         {method, path} = claim_request(found),
         {:ok, id} <- write_cname(input, method, "/zones/#{zone_id}/dns_records" <> path, record) do
      {:ok, %{id: id, created: found == :none}}
    end
  end

  # What a site a person put up by hand is reached by, for its adoption (`SymphonyElixir.Infrastructure.Adoption`).

  @doc "The records `name` holds in the zone, as Cloudflare gives them."
  @spec records(input(), String.t(), String.t()) :: {:ok, [map()]} | failure()
  def records(input, zone_id, name) do
    case call(input, :get, "/zones/#{zone_id}/dns_records", params: [name: name]) do
      {:ok, records} when is_list(records) -> {:ok, records}
      {:ok, _other} -> Driver.unreadable()
      {:error, status} -> refused(status, "read the DNS records of #{name}")
    end
  end

  @doc "The whole configuration of the tunnel: its `ingress` rules in their order, and what else is set of it."
  @spec configuration(input(), String.t(), String.t()) :: {:ok, map()} | failure()
  def configuration(input, account_id, tunnel_id) do
    case call(input, :get, "/accounts/#{account_id}/cfd_tunnel/#{tunnel_id}/configurations") do
      {:ok, %{"config" => %{} = config}} -> {:ok, config}
      {:ok, _none} -> {:ok, %{}}
      {:error, status} -> refused(status, "read the tunnel's configuration")
    end
  end

  @doc "Marks the CNAME `record`, one of `records/3`, with `comment` and changes nothing else of it."
  @spec mark_cname(input(), String.t(), map(), String.t()) :: :ok | failure()
  def mark_cname(input, zone_id, %{"id" => id, "name" => name} = record, comment),
    do: restore_cname(input, zone_id, id, name, Map.put(record, "comment", comment))

  defp claim_request(:none), do: {:post, ""}
  defp claim_request({:own, id}), do: {:patch, "/" <> id}

  defp write_cname(input, method, path, record) do
    case call(input, method, path, json: record) do
      {:ok, %{"id" => id}} when is_binary(id) -> {:ok, id}
      {:ok, _other} -> refused(unread(method), "set the DNS record of #{record.name}")
      {:error, status} -> refused(status, "set the DNS record of #{record.name}")
    end
  end

  @doc "Deletes the DNS record `record_id` while it still points at `target`; one gone or pointing elsewhere is left."
  @spec delete_cname(input(), String.t(), String.t(), String.t()) :: :ok | failure()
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
  # other status, `{:error, {:unreachable, how}}` when none came back, `{:error, :unreadable}` for a 2xx
  # answer without its `result`. An answer that says nothing of whether a write was done, an error of
  # Cloudflare's own or one that can't be read, is as none: it may be done yet.
  defp call(%{credentials: credentials, provider: provider}, method, path, options \\ []) do
    api_url = api_url(provider)
    headers = [{"authorization", "Bearer " <> Map.get(credentials, "api_token", "")}]

    case Driver.request([method: method, url: api_url <> path, headers: headers] ++ options) do
      {:ok, %{status: status, body: %{"result" => result}}} when status in 200..299 -> {:ok, result}
      {:ok, %{status: status}} when status in 200..299 -> {:error, unread(method)}
      {:ok, %{status: status}} when status >= 500 and method != :get -> {:error, {:unreachable, "answered with an error (#{status})"}}
      {:ok, %{status: status}} -> {:error, status}
      {:error, {:unreachable, _how}} = unreachable -> unreachable
    end
  end

  defp unread(:get), do: :unreadable
  defp unread(_write), do: {:unreachable, "gave an answer that could not be read"}

  # What Cloudflare's edge answers when it heard nothing from its API.
  @gateway_statuses [502, 504, 520, 521, 522, 523, 524]

  defp refused({:unreachable, how}, doing), do: {:unanswered, "Cloudflare #{how} when asked to #{doing}."}
  defp refused(status, doing) when status in @gateway_statuses, do: {:unanswered, "Cloudflare answered with an error (#{status}) when asked to #{doing}."}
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
