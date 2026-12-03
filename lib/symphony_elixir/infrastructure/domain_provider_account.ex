defmodule SymphonyElixir.Infrastructure.DomainProviderAccount do
  @moduledoc """
  Our credentials at a domain provider (table `domain_provider_accounts`): its
  `domain_provider_id`, its `name`, the secret that holds the credential (`credential_secret_id`),
  the last credential check and the `zones` it sees.
  """

  @behaviour SymphonyElixir.Infrastructure.Entity

  @impl true
  def table, do: :symphony_infrastructure_domain_provider_accounts

  @impl true
  def prefix, do: "dpa"

  @impl true
  def fields, do: ~w(domain_provider_id name credential_secret_id credential_check credential_check_reason credential_checked_at zones)a

  @impl true
  def append_only?, do: false
end
