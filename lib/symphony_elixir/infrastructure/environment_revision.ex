defmodule SymphonyElixir.Infrastructure.EnvironmentRevision do
  @moduledoc """
  One saved state of an environment (table `environment_revisions`), immutable: its
  `environment_id`, its `number`, who saved it (`saved_by`), the `services` with their sizes (a
  service that is absent is off), the `domain` with its domain account and the `rollout` rule.
  """

  @behaviour SymphonyElixir.Infrastructure.Entity

  @impl true
  def table, do: :symphony_infrastructure_environment_revisions

  @impl true
  def prefix, do: "enr"

  @impl true
  def fields, do: ~w(environment_id number saved_by services domain rollout)a

  @impl true
  def append_only?, do: true
end
