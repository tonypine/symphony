defmodule SymphonyElixir.Infrastructure.ProviderAccount do
  @moduledoc """
  Our credentials at one provider (table `provider_accounts`): its `provider_id`, its `name`, its
  `default_region`, the secret that holds the credential (`credential_secret_id`, never the value)
  and the last credential check (`credential_check`, `credential_check_reason`,
  `credential_checked_at`), which the driver ticket fills.
  """

  @behaviour SymphonyElixir.Infrastructure.Entity

  @impl true
  def table, do: :symphony_infrastructure_provider_accounts

  @impl true
  def prefix, do: "pac"

  @impl true
  def fields, do: ~w(provider_id name default_region credential_secret_id credential_check credential_check_reason credential_checked_at)a

  @impl true
  def append_only?, do: false
end
