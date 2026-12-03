defmodule SymphonyElixir.Infrastructure.Environment do
  @moduledoc """
  Where one repository runs (table `environments`): its `repository_id`, its `name` (`production`,
  `staging`), its `host_id`, its current and applied revision and its `status`.
  """

  @behaviour SymphonyElixir.Infrastructure.Entity

  @impl true
  def table, do: :symphony_infrastructure_environments

  @impl true
  def prefix, do: "env"

  @impl true
  def fields, do: ~w(repository_id name host_id current_revision_id applied_revision_id status)a

  @impl true
  def append_only?, do: false
end
