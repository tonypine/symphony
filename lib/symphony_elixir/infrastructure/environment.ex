defmodule SymphonyElixir.Infrastructure.Environment do
  @moduledoc """
  Where one repository runs (table `environments`): its `repository_id`, its `name` (`production`,
  `staging`), its `host_id`, its current and applied revision and its `status`; while an apply runs,
  its `steps` (each `title`, `state` `done`, `current` or `pending`, and `seconds` once done), and
  once one failed, its `cause`. Nothing writes the last two before the apply ticket: they are read
  as null.
  """

  @behaviour SymphonyElixir.Infrastructure.Entity

  @impl true
  def table, do: :symphony_infrastructure_environments

  @impl true
  def prefix, do: "env"

  @impl true
  def fields, do: ~w(repository_id name host_id current_revision_id applied_revision_id status steps cause)a

  @impl true
  def append_only?, do: false
end
