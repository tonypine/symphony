defmodule SymphonyElixirWeb.InfrastructureController do
  @moduledoc """
  The infrastructure module's read and control API (`SymphonyElixir.Infrastructure`). Each action calls
  one function of the context and answers its records as `SymphonyElixir.Infrastructure.Payload` shows
  them: a record shows a secret's id (`*_secret_id`), never its value.

      GET  /api/v1/infrastructure/providers     -> {"providers": [provider + accounts], "domain_providers": [domain provider + accounts]}
      GET  /api/v1/infrastructure/hosts         -> {"hosts": [host + repositories + status]}
      GET  /api/v1/infrastructure/environments  -> {"environments": [environment + current_revision]}

      POST /api/v1/control/infrastructure/provider_accounts            {kind, provider_id, name, default_region?, credentials, zones?, require_accepted_check?} -> {"account": account}
      POST /api/v1/control/infrastructure/provider_accounts/:id/check  {kind} -> {"account": account}
      POST /api/v1/control/infrastructure/provider_accounts/:id/remove {kind} -> {"account": account}
      POST /api/v1/control/infrastructure/hosts/enrolment_tokens       {owner_id, agent_url?} -> {"token", "secret_id", "expires_at", "user_data", "windows_command"}
      POST /api/v1/control/infrastructure/hosts/enrol                  {token, name?, ingress_mode?, agent_version?, kind?} -> {"host": host, "agent_credential"}
      POST /api/v1/control/infrastructure/hosts/:id/restart            {} -> {"host": host}: the Director restarts a host VM through its machine
      POST /api/v1/control/infrastructure/hosts/:id/recreate           {} -> {"host": host}: the Director recreates it
      POST /api/v1/control/infrastructure/environments                 {repository_id, name, host_id, services, domain?, rollout?, saved_by?, status?} -> {"revision": revision}

  `kind` is `host` (an account at a host provider: Magalu, Locaweb, Owned) or `domain` (an account at a
  domain provider: Cloudflare). The reads need no token; the writes need the control token, as every
  control call. The router keeps Phoenix from logging the writes' parameters (`log: false`): an account's
  `credentials` go to the secret store through the context and are in no log line, event or answer. A
  refusal is `404` for an id nothing has, `409` for an account a host or an environment still uses, and
  `422` for the rest, as `{"error": {"code", "message"}}`; the message names ids and fields, never a value.
  An add with `require_accepted_check: true` whose credential the driver refuses is `422`
  `credential_refused`, and nothing is kept. A refusal the module words for a person
  (`Infrastructure.refusal_message/1`: the driver's reason, what still uses an account) is the message.
  """

  use Phoenix.Controller, formats: [:json]

  alias Plug.Conn
  alias SymphonyElixir.{DirectorMoves, Infrastructure}
  alias SymphonyElixir.Infrastructure.Payload

  @kinds %{
    "host" => %{
      add: &Infrastructure.add_provider_account/2,
      check: &Infrastructure.check_provider_account/1,
      remove: &Infrastructure.remove_provider_account/1,
      json: &Payload.provider_account/1,
      fields: ~w(name default_region credentials require_accepted_check)
    },
    "domain" => %{
      add: &Infrastructure.add_domain_provider_account/2,
      check: &Infrastructure.check_domain_provider_account/1,
      remove: &Infrastructure.remove_domain_provider_account/1,
      json: &Payload.domain_provider_account/1,
      fields: ~w(name credentials zones require_accepted_check)
    }
  }
  @not_found ~w(unknown_provider not_found unknown_owner)a

  # Reads. A store error raises, as the other reads' do.

  @spec providers(Conn.t(), map()) :: Conn.t()
  def providers(conn, _params) do
    json(
      conn,
      Payload.providers(
        Infrastructure.list_providers(),
        Infrastructure.list_provider_accounts(),
        Infrastructure.list_domain_providers(),
        Infrastructure.list_domain_provider_accounts()
      )
    )
  end

  @spec hosts(Conn.t(), map()) :: Conn.t()
  def hosts(conn, _params) do
    hosts = for host <- Infrastructure.list_hosts(), do: Payload.host(host, Infrastructure.repositories_on_host(host.id), Infrastructure.host_status(host))
    json(conn, %{hosts: hosts})
  end

  @spec environments(Conn.t(), map()) :: Conn.t()
  def environments(conn, _params), do: json(conn, %{environments: Enum.map(Infrastructure.environments(:all), &Payload.environment/1)})

  # Control

  @spec add_account(Conn.t(), map()) :: Conn.t()
  def add_account(conn, params) do
    with {:ok, kind} <- kind(params),
         {:ok, provider_id} <- field(params, "provider_id"),
         :ok <- credentials(params),
         {:ok, account} <- kind.add.(provider_id, Map.take(params, kind.fields)) do
      {:ok, %{account: kind.json.(account)}}
    end
    |> answer(conn)
  end

  @spec check_account(Conn.t(), map()) :: Conn.t()
  def check_account(conn, %{"id" => id} = params) do
    with {:ok, kind} <- kind(params),
         {:ok, account} <- kind.check.(id) do
      {:ok, %{account: kind.json.(account)}}
    end
    |> answer(conn)
  end

  @spec remove_account(Conn.t(), map()) :: Conn.t()
  def remove_account(conn, %{"id" => id} = params) do
    with {:ok, kind} <- kind(params),
         {:ok, account} <- kind.remove.(id) do
      {:ok, %{account: kind.json.(account)}}
    end
    |> answer(conn)
  end

  @spec mint_enrolment_token(Conn.t(), map()) :: Conn.t()
  def mint_enrolment_token(conn, params) do
    with {:ok, owner_id} <- field(params, "owner_id") do
      Infrastructure.mint_enrolment_token(owner_id, Enum.reject([agent_url: params["agent_url"]], &is_nil(elem(&1, 1))))
    end
    |> answer(conn)
  end

  @spec enrol_host(Conn.t(), map()) :: Conn.t()
  def enrol_host(conn, params) do
    with {:ok, token} <- field(params, "token"),
         {:ok, %{host: host, agent_credential: credential}} <- Infrastructure.enrol_host(token, Map.take(params, ~w(name ingress_mode agent_version kind))) do
      {:ok, %{host: Payload.host(host), agent_credential: credential}}
    end
    |> answer(conn)
  end

  # The Director's Restart and Recreate of a host VM, a Director move
  # (`SymphonyElixir.DirectorMoves.recover_host/3`): the same step Symphony takes for a silent one,
  # carried out by its machine's agent.
  @spec restart_host(Conn.t(), map()) :: Conn.t()
  def restart_host(conn, %{"id" => id}), do: recover_host(conn, id, :restart)

  @spec recreate_host(Conn.t(), map()) :: Conn.t()
  def recreate_host(conn, %{"id" => id}), do: recover_host(conn, id, :recreate)

  defp recover_host(conn, id, step) do
    with {:ok, host} <- DirectorMoves.recover_host(id, step) do
      {:ok, %{host: Payload.host(host)}}
    end
    |> answer(conn)
  end

  @spec save_environment(Conn.t(), map()) :: Conn.t()
  def save_environment(conn, params) do
    with {:ok, repository_id} <- field(params, "repository_id"),
         {:ok, name} <- field(params, "name"),
         attrs = Map.take(params, ~w(host_id services domain rollout saved_by status)),
         {:ok, revision} <- Infrastructure.save_environment(repository_id, name, attrs) do
      {:ok, %{revision: Payload.revision(revision)}}
    end
    |> answer(conn)
  end

  defp kind(params) do
    case Map.fetch(@kinds, params["kind"]) do
      {:ok, kind} -> {:ok, kind}
      :error -> {:error, {:invalid_kind, params["kind"]}}
    end
  end

  defp field(params, key) do
    case params[key] do
      value when is_binary(value) and value != "" -> {:ok, value}
      _missing -> {:error, {:missing_field, key}}
    end
  end

  # The credentials are a map of field names to values, or absent (Owned has none); anything else is
  # refused here, before it reaches the context.
  defp credentials(params), do: if(is_map(Map.get(params, "credentials", %{})), do: :ok, else: {:error, :invalid_credentials})

  defp answer({:ok, body}, conn), do: json(conn, body)

  defp answer({:error, reason}, conn) do
    code = reason |> tag() |> code()

    conn
    |> put_status(status(reason))
    |> json(%{error: %{code: code, message: Infrastructure.refusal_message(reason) || "The infrastructure module refused the request (#{code}): #{inspect(reason)}."}})
  end

  defp tag(reason), do: if(is_tuple(reason), do: elem(reason, 0), else: reason)
  defp code(tag), do: if(is_atom(tag), do: Atom.to_string(tag), else: "refused")

  defp status({tag, _detail}) when tag in @not_found, do: 404
  defp status({:account_in_use, _users}), do: 409
  defp status(_reason), do: 422
end
