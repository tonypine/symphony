defmodule SymphonyElixir.Infrastructure.Environment do
  @moduledoc """
  Where one repository runs (table `environments`): its `repository_id`, its `name` (`production`,
  `staging`), its `host_id`, its current and applied revision and its `status`; while an apply runs,
  its `steps` (each `title`, `state` `done`, `current` or `pending`, and `seconds` once done), and
  once one failed, its `cause`. `adopted_data` is the Compose project a person started that holds its
  data, once Symphony took it over (`project`, `folder`, `services`;
  `SymphonyElixir.Infrastructure.Adoption`): its containers are kept as they are. `removal` is how far its removal is, once a person asked for it
  (`SymphonyElixir.Infrastructure.EnvironmentRemoval`).
  """

  @behaviour SymphonyElixir.Infrastructure.Entity

  @impl true
  def table, do: :symphony_infrastructure_environments

  @impl true
  def prefix, do: "env"

  @impl true
  def fields, do: ~w(repository_id name host_id current_revision_id applied_revision_id status steps cause adopted_data removal)a

  @impl true
  def append_only?, do: false
end
