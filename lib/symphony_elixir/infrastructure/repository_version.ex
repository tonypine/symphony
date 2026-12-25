defmodule SymphonyElixir.Infrastructure.RepositoryVersion do
  @moduledoc """
  What a version of a repository, a commit of its base branch, says of itself (table `repository_versions`;
  `SymphonyElixir.Infrastructure.RepositoryVersions`): the `services` of its manifest's deploy block, each with its image, nil
  for one without a block, which of them are web apps (`public`), the `workflow` file that builds the images,
  nil when it names none, and the files of the `migrations` it adds. A commit does not
  change, so it is read from the clone once. `runs_read_at` is when GitHub was last asked which workflows ran on it, nil until then.
  """

  @behaviour SymphonyElixir.Infrastructure.Entity

  @impl true
  def table, do: :symphony_infrastructure_repository_versions

  @impl true
  def prefix, do: "rpv"

  @impl true
  def fields, do: ~w(repository_id commit services public workflow migrations runs_read_at)a

  @impl true
  def append_only?, do: false
end
