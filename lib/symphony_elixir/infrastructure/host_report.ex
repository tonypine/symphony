defmodule SymphonyElixir.Infrastructure.HostReport do
  @moduledoc """
  What the agent said on one loop (table `host_reports`), append-only: the `host_id`, the manifest it
  applied, its `status` and each service's health. The host agent writes them in a later ticket.
  """

  @behaviour SymphonyElixir.Infrastructure.Entity

  @impl true
  def table, do: :symphony_infrastructure_host_reports

  @impl true
  def prefix, do: "hrp"

  @impl true
  def fields, do: ~w(host_id host_manifest_id status services)a

  @impl true
  def append_only?, do: true
end
