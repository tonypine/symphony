defmodule SymphonyElixir.Infrastructure.HostManifest do
  @moduledoc """
  What one host must run (table `host_manifests`), rendered from the current revisions of the
  environments on it (`SymphonyElixir.Infrastructure.manifest_for_host/1`): one Compose project per
  environment (`projects`: its name, its files and the secrets it reads,
  `SymphonyElixir.Infrastructure.Compose`), the images, the secret names and the revisions it carries.
  `deploys` are the deploys it carries out or keeps up, `adopted` the projects a person started that it keeps or
  removes, `networks` the ones they share, `removals` the projects of environments being removed, which it takes away with
  their data, and `reserved_memory_mb` what they may use of its memory
  (`SymphonyElixir.Infrastructure.HostProjects`). `site_data` is how the data of the sites that move is to be there.
  A new row is written only when what the host must run changes; the agent reports the id it applied.
  """

  @behaviour SymphonyElixir.Infrastructure.Entity

  @impl true
  def table, do: :symphony_infrastructure_host_manifests

  @impl true
  def prefix, do: "hmf"

  @impl true
  def fields, do: ~w(host_id environment_revision_ids deploy_tree_id projects files images secret_names health_urls digest deploys adopted networks removals reserved_memory_mb site_data pull_ahead)a

  @impl true
  def append_only?, do: false
end
