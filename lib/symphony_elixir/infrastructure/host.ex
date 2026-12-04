defmodule SymphonyElixir.Infrastructure.Host do
  @moduledoc """
  A machine the agent runs on (table `hosts`): its `name`, the `provider_account_id` it lives under,
  who created it (`created_by`: `symphony` or `person`), its `region`, `size_id`, `ingress_mode` and
  `public_ip`, the provider's resource ids, the secret of its OpenTofu state, when it enrolled, the
  agent's credential (`agent_credential_id`, and its SHA-256 as `agent_credential_hash`: never the
  credential) and version, and its last report. A host knows no repository: the repositories on a
  host are a query over environments (`SymphonyElixir.Infrastructure.repositories_on_host/1`).
  """

  @behaviour SymphonyElixir.Infrastructure.Entity

  @impl true
  def table, do: :symphony_infrastructure_hosts

  @impl true
  def prefix, do: "hst"

  @impl true
  def fields,
    do:
      ~w(name provider_account_id created_by region size_id ingress_mode public_ip provider_resource_ids opentofu_state_secret_id enrolled_at agent_credential_id agent_credential_hash agent_version last_reported_at last_report)a

  @impl true
  def append_only?, do: false
end
