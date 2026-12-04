defmodule SymphonyElixir.Infrastructure.Provider do
  @moduledoc """
  One company's offering of hosts (table `providers`): its `name`, the `driver` that talks to its
  API, its `role` (`host`), its `api_url` (the address of its API, which a driver that serves several
  companies reads: `cloudstack`), the `credential_fields` an account fills (each a `name` and whether it is
  `secret`), its `regions` and its `sizes` with their prices as of `prices_as_of`. Owned is a row
  with driver `none`. Providers are data, seeded from `priv/infrastructure/seed.json`
  (`SymphonyElixir.Infrastructure.Seed`).
  """

  @behaviour SymphonyElixir.Infrastructure.Entity

  @impl true
  def table, do: :symphony_infrastructure_providers

  @impl true
  def prefix, do: "prv"

  @impl true
  def fields, do: ~w(name driver role api_url credential_fields regions sizes prices_as_of)a

  @impl true
  def append_only?, do: false
end
