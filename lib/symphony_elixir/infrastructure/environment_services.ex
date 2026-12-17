defmodule SymphonyElixir.Infrastructure.EnvironmentServices do
  @moduledoc """
  The services an environment of a repository can have, read from the repository's manifest: its app services, and the data
  services any of them needs. Each has what a page shows of it: its `kind`, which picks its picture, and its `stack`, names
  only, from the deploy block or, without one, the framework of the part of the same id.
  """

  alias SymphonyElixir.Infrastructure.DeployPlan
  alias SymphonyElixir.{Config, RepoManifest}
  alias SymphonyElixir.RemoteRuns.RepoClone

  @data_kinds %{"postgres" => "database", "redis" => "cache"}
  @data_stacks %{"postgres" => ["PostgreSQL"], "redis" => ["Redis"]}

  @typedoc "A service as a page shows it."
  @type service :: %{name: String.t(), kind: String.t(), stack: [String.t()], needs: [String.t()]}

  @doc "The manifest on the repository's base branch as Symphony's clone has it, read without fetching; nil for none, or one without a deploy block."
  @spec manifest(String.t()) :: RepoManifest.t() | nil
  def manifest(repository_id) do
    with {:ok, clone} <- RepoClone.path(repository_id),
         {:ok, %{deploy: %RepoManifest.Deploy{}} = manifest} <- RepoManifest.read(clone, "origin/" <> Config.base_branch(repository_id)) do
      manifest
    else
      _none -> nil
    end
  end

  @doc "The services of `manifest`: its web apps in its own order, the other app services by name, then the data services."
  @spec list(RepoManifest.t()) :: [service()]
  def list(%{deploy: deploy} = manifest) do
    names = deploy.public ++ Enum.sort(Map.keys(deploy.services) -- deploy.public) ++ DeployPlan.data_services(deploy, Map.keys(deploy.services))

    for name <- names do
      service = deploy.services[name]
      %{name: name, kind: kind(name, manifest), stack: if(service, do: stack(service, manifest), else: @data_stacks[name]), needs: if(service, do: service.needs, else: [])}
    end
  end

  @doc "What `name` is: `web`, `worker`, `service`, `database` or `cache`. With no manifest to read, an app service is a `service`."
  @spec kind(String.t(), RepoManifest.t() | nil) :: String.t()
  def kind(name, _manifest) when is_map_key(@data_kinds, name), do: @data_kinds[name]
  def kind(_name, nil), do: "service"

  def kind(name, %{deploy: deploy} = manifest) do
    cond do
      name in deploy.public -> "web"
      match?(%{kind: :worker}, part(name, manifest)) -> "worker"
      true -> "service"
    end
  end

  defp stack(%{stack: [_one | _more] = stack}, _manifest), do: stack

  defp stack(%{name: name}, manifest) do
    case part(name, manifest) do
      %{framework: framework} when is_binary(framework) -> [framework]
      _none -> []
    end
  end

  defp part(name, manifest), do: Enum.find(manifest.parts, &(&1.id == name))
end
