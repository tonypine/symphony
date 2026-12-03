defmodule SymphonyElixir.Infrastructure.DomainProvider do
  @moduledoc """
  One company that owns DNS, tunnels and cache purges (table `domain_providers`): its `name`, its
  `driver` and the `credential_fields` an account fills. Seeded with Cloudflare.
  """

  @behaviour SymphonyElixir.Infrastructure.Entity

  @impl true
  def table, do: :symphony_infrastructure_domain_providers

  @impl true
  def prefix, do: "dpv"

  @impl true
  def fields, do: ~w(name driver credential_fields)a

  @impl true
  def append_only?, do: false
end
