defmodule SymphonyElixir.Infrastructure.HostReport do
  @moduledoc """
  What the agent said on a loop that changed something (table `host_reports`), append-only: the
  `host_id`, the manifest it applied, its `status` (`live`, `applying`, `failed`), each service's
  health, the machine and, when it failed, the `error`. A report that changes nothing is a heartbeat:
  it updates the host's `last_reported_at` and `last_report` and writes no row
  (`SymphonyElixir.Infrastructure.report_host/2`).
  """

  @behaviour SymphonyElixir.Infrastructure.Entity

  @impl true
  def table, do: :symphony_infrastructure_host_reports

  @impl true
  def prefix, do: "hrp"

  @impl true
  def fields, do: ~w(host_id host_manifest_id status services machine error)a

  @impl true
  def append_only?, do: true
end
