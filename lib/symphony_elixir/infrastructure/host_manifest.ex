defmodule SymphonyElixir.Infrastructure.HostManifest do
  @moduledoc """
  What one host must run (table `host_manifests`), rendered from the current revisions of the
  environments on it (`SymphonyElixir.Infrastructure.manifest_for_host/1`): one Compose project per
  environment (`projects`: its name, its files and the secrets it reads,
  `SymphonyElixir.Infrastructure.Compose`), the images, the secret names and the revisions it carries.
  A new row is written only when what the host must run changes; the agent reports the id it applied.
  """

  @behaviour SymphonyElixir.Infrastructure.Entity

  @impl true
  def table, do: :symphony_infrastructure_host_manifests

  @impl true
  def prefix, do: "hmf"

  @impl true
  def fields, do: ~w(host_id environment_revision_ids deploy_tree_id projects files images secret_names health_urls digest)a

  @impl true
  def append_only?, do: false
end
