defmodule SymphonyElixir.SavedEnvironments do
  @moduledoc """
  Environments as rows, for the tests of what reads them: saved without the checks a person's draft goes through
  (`SymphonyElixir.Infrastructure.EnvironmentDraft`), so that no repository, manifest or Cloudflare is needed.
  """

  alias SymphonyElixir.Infrastructure.{Compose, Entity, Environment, EnvironmentRevision, Store}

  @doc """
  Saves the environment `name` of `repository_id` on `host_id` as a new revision, and answers the revision. `attrs` may hold
  its `services` (names, each given its usual limit, or the map a revision has), its `addresses` and its `status`.
  """
  def save!(repository_id, name, %{host_id: host_id} = attrs) do
    now = DateTime.utc_now()

    {:ok, revision, []} =
      Store.write(fn ->
        environment = Environment |> Store.where(:repository_id, repository_id) |> Enum.find(&(&1.name == name))
        environment_id = if environment, do: environment.id, else: Entity.new_id(Environment.prefix(), now)
        number = length(Store.where(EnvironmentRevision, :environment_id, environment_id)) + 1

        fields = %{
          environment_id: environment_id,
          number: number,
          saved_by: "person",
          services: services(attrs[:services] || []),
          addresses: attrs[:addresses] || %{},
          rollout: %{}
        }

        revision = Entity.new(EnvironmentRevision, fields, now)
        :ok = Store.insert(EnvironmentRevision, revision)
        changes = %{host_id: host_id, current_revision_id: revision.id, status: attrs[:status] || (environment && environment.status) || "draft"}

        if environment,
          do: {:ok, _environment} = Store.update(Environment, environment_id, changes, now),
          else: :ok = Store.insert(Environment, Entity.new(Environment, Map.merge(changes, %{id: environment_id, repository_id: repository_id, name: name}), now))

        {:ok, revision, []}
      end)

    revision
  end

  defp services(names) when is_list(names), do: Map.new(names, &{&1, %{"memory_mb" => Compose.memory_mb(&1)}})
  defp services(services), do: services
end
