defmodule SymphonyElixir.Infrastructure.Seed do
  @moduledoc """
  The rows the infrastructure tables start with, which are data: the host providers (Magalu Cloud,
  Locaweb Cloud, Owned), the domain providers (Cloudflare) and the Owned account a person's own
  machine enrols under. They live in `priv/infrastructure/seed.json`, read when this module is
  compiled so a build without `priv/` still has them; code knows only the schema.

  `write/1` runs inside a transaction (`SymphonyElixir.RunStore` calls it at start and after a
  clear) and writes each row only when its id is absent, so a repeat changes nothing. `write/2` does
  the same with other rows of the same shape: the QA seed's accounts, hosts and environments
  (`SymphonyElixir.QaSeed`, through `SymphonyElixir.Infrastructure.seed/1`), rows a QA server starts
  with and that no provider is called for.
  """

  alias SymphonyElixir.Infrastructure.{
    Deploy,
    DomainProvider,
    DomainProviderAccount,
    Entity,
    Environment,
    EnvironmentRevision,
    Host,
    Provider,
    ProviderAccount,
    ServiceUsage,
    WorkflowRun
  }

  @seed_path Path.join([__DIR__, "..", "..", "..", "priv", "infrastructure", "seed.json"])
  @external_resource @seed_path
  @seed @seed_path |> File.read!() |> Jason.decode!()
  @entities [
    {"providers", Provider},
    {"domain_providers", DomainProvider},
    {"provider_accounts", ProviderAccount},
    {"domain_provider_accounts", DomainProviderAccount},
    {"hosts", Host},
    {"environments", Environment},
    {"environment_revisions", EnvironmentRevision},
    {"deploys", Deploy},
    {"service_usage", ServiceUsage},
    {"workflow_runs", WorkflowRun}
  ]

  @doc "The seed's rows, by the table they go to, as `seed.json` holds them."
  @spec rows() :: %{String.t() => [map()]}
  def rows, do: @seed

  @doc "Writes each seed row whose id its table does not hold, stamped `at`. Runs inside a transaction."
  @spec write(DateTime.t()) :: :ok
  def write(%DateTime{} = at), do: write(@seed, at)

  @doc """
  Writes each row of `rows` (by table, as `seed.json` holds them: `providers`, `domain_providers`,
  `provider_accounts`, `domain_provider_accounts`, `hosts`, `environments`, `environment_revisions`, `deploys`,
  `service_usage`, `workflow_runs`) whose id its table does not hold, stamped
  `at`. A table `rows` lacks is skipped. Runs inside a transaction.
  """
  @spec write(%{String.t() => [map()]}, DateTime.t()) :: :ok
  def write(rows, %DateTime{} = at) when is_map(rows) do
    for {key, entity} <- @entities, attrs <- Map.get(rows, key, []), :mnesia.read(entity.table(), attrs["id"]) == [] do
      record = Entity.new(entity, attrs, at)
      :mnesia.write({entity.table(), record.id, record})
    end

    :ok
  end
end
