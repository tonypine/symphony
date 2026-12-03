defmodule SymphonyElixir.Infrastructure.HostManifest do
  @moduledoc """
  What one host must run (table `host_manifests`), rendered from the revisions on it: the compose
  file and the Caddyfile (`files`), the image digests, the secret names and the health URLs.
  Rendering comes with a later ticket; this one gives it its table.
  """

  @behaviour SymphonyElixir.Infrastructure.Entity

  @impl true
  def table, do: :symphony_infrastructure_host_manifests

  @impl true
  def prefix, do: "hmf"

  @impl true
  def fields, do: ~w(host_id environment_revision_ids deploy_tree_id files images secret_names health_urls)a

  @impl true
  def append_only?, do: false
end
