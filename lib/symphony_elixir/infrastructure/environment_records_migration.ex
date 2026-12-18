defmodule SymphonyElixir.Infrastructure.EnvironmentRecordsMigration do
  @moduledoc """
  Brings the environment revisions a release from before memory limits saved to what they are now
  (`SymphonyElixir.Infrastructure.EnvironmentRevision`), when the store opens.

  Such a row has `domain` and no `addresses`. Each of its services gets the limit it already ran with, the usual one, and
  its domain becomes the address of the web app its last deploy sent it to. What it held is kept under `released_fields`:
  nothing is lost. The deploys are not touched, so what their hosts must run stays what it was.
  """

  alias SymphonyElixir.Infrastructure.{Compose, Deploy, EnvironmentRevision}

  @doc "Brings every revision of the old shape to the new one. Runs inside a transaction; done again it changes nothing."
  @spec run() :: :ok
  def run do
    table = EnvironmentRevision.table()
    rows = :mnesia.foldl(fn {_table, id, revision}, rows -> [{id, revision} | rows] end, [], table)

    for {id, revision} <- rows, not is_map_key(revision, :addresses) do
      :ok = :mnesia.write({table, id, migrate(revision)})
    end

    :ok
  end

  defp migrate(revision) do
    services = Map.new(revision.services || %{}, fn {name, _settings} -> {to_string(name), %{"memory_mb" => Compose.memory_mb(to_string(name))}} end)

    revision
    |> Map.put(:released_fields, %{"services" => revision.services, "domain" => revision[:domain], "rollout" => revision[:rollout]})
    |> Map.delete(:domain)
    |> Map.merge(%{services: services, addresses: addresses(revision, Map.keys(services)), rollout: Map.take(revision[:rollout] || %{}, ["health_path"])})
  end

  defp addresses(%{domain: %{"name" => name} = domain} = revision, services) when is_binary(name) do
    case {String.trim(name), web_app(revision.environment_id, services)} do
      {"", _web_app} -> %{}
      {_name, nil} -> %{}
      {name, web_app} -> %{web_app => %{"name" => String.downcase(name), "domain_provider_account_id" => domain["domain_provider_account_id"]}}
    end
  end

  defp addresses(_no_domain, _services), do: %{}

  # The one the manifest named when it was last deployed. Never deployed, `site` was the usual one.
  defp web_app(environment_id, services) do
    deployed = fn {_table, _id, deploy}, found ->
      if deploy.environment_id == environment_id and get_in(deploy.plan, ["public", "service"]), do: [deploy | found], else: found
    end

    apps = services -- Compose.rendered_services()

    case Enum.max_by(:mnesia.foldl(deployed, [], Deploy.table()), &{&1.created_at, &1.id}, fn -> nil end) do
      %{plan: %{"public" => %{"service" => service}}} -> service
      nil -> if "site" in apps, do: "site", else: List.first(Enum.sort(apps))
    end
  end
end
