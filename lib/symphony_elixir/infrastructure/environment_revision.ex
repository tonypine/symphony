defmodule SymphonyElixir.Infrastructure.EnvironmentRevision do
  @moduledoc """
  One saved state of an environment (table `environment_revisions`), immutable: its `environment_id`, its `number`, who
  saved it (`saved_by`), the `services` that run, each with the most memory it may use (`memory_mb`), and the `addresses`,
  one for each web app that is on: its `name` and the account that holds the domain (`domain_provider_account_id`).
  `rollout` has the path a web app says it is well at (`health_path`), when it is not the usual one.

  `released_fields` is what a row from before services had limits held (`services`, `domain`, `rollout`), kept as it was
  (`SymphonyElixir.Infrastructure.EnvironmentRecordsMigration`).
  """

  @behaviour SymphonyElixir.Infrastructure.Entity

  @impl true
  def table, do: :symphony_infrastructure_environment_revisions

  @impl true
  def prefix, do: "enr"

  @impl true
  def fields, do: ~w(environment_id number saved_by services addresses rollout released_fields)a

  @impl true
  def append_only?, do: true
end
