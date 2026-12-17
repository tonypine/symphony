defmodule SymphonyElixir.Infrastructure.DatabaseMigrations do
  @moduledoc """
  Which migrations an environment's database has, worked out from its deploys, and how they are undone.

  A deploy whose migration ran leaves every migration file of its commit in the database, whether it went live or failed
  later, and a rollback leaves them there. Only an undo takes some away. So what the database has is not what the live
  version has, and is read from the deploys' own records (`applied/2`).

  A migration can be undone when the version that ran it last names an undo command and has a script for it: a file among
  `migrate.undo.files` named as the migration is, or with `.down` or `.undo` before its ending (`script?/2`).
  """

  alias SymphonyElixir.Infrastructure.RepositoryHistory
  alias SymphonyElixir.RepoManifest

  @typedoc "How migrations would be undone: the command of the `service` whose `image` ran them, or why they can't be."
  @type undo ::
          %{service: RepoManifest.Deploy.Service.t(), image: String.t(), command: [String.t()]}
          | {:impossible, String.t()}

  @doc """
  The file names of the migrations the database of `deploys`, an environment's, oldest first, has: nil when that is not
  known, as of a database a person filled before its first deploy here.
  """
  @spec applied(Path.t(), [map()]) :: MapSet.t(String.t()) | nil
  def applied(clone, deploys) do
    empty = if Enum.any?(deploys, &(&1.kind == "adopted")), do: nil, else: MapSet.new()
    Enum.reduce(deploys, empty, &applied_by(clone, &1, &2))
  end

  defp applied_by(clone, deploy, applied) do
    cond do
      undone = undone(deploy) -> applied && MapSet.difference(applied, MapSet.new(undone))
      migrated?(deploy) -> with(files when is_list(files) <- files(clone, deploy.commit), do: MapSet.union(applied || MapSet.new(), MapSet.new(files)))
      true -> applied
    end
  end

  defp undone(%{plan: %{"undo" => %{"files" => files}}, steps: steps}), do: if(done?(steps, "undo"), do: files)
  defp undone(_deploy), do: nil

  defp migrated?(%{kind: "deploy", plan: %{"migration" => command}, steps: steps}) when is_binary(command), do: done?(steps, "migrate")
  defp migrated?(_deploy), do: false

  defp done?(steps, name), do: Enum.any?(steps || [], &(&1["name"] == name and &1["state"] == "done"))

  @doc "The migration files of the version at `commit`; nil when its manifest does not say where they are."
  @spec files(Path.t(), String.t()) :: [String.t()] | nil
  def files(clone, commit) do
    case migrate(clone, commit) do
      %{files: glob} when is_binary(glob) -> RepositoryHistory.files(clone, commit, glob)
      _not_said -> nil
    end
  end

  defp migrate(clone, commit) do
    case RepoManifest.read(clone, commit) do
      {:ok, %{deploy: %RepoManifest.Deploy{migrate: migrate}}} -> migrate
      _unreadable -> nil
    end
  end

  @doc "How `files`, migrations the database of `deploys` has, are undone: by the version that migrated last, the newest first."
  @spec undo(Path.t(), [map()], [String.t()]) :: undo()
  def undo(clone, deploys, [_one | _more] = files) do
    with %{} = last <- deploys |> Enum.filter(&migrated?/1) |> List.last(),
         {:ok, %{deploy: %{migrate: %{undo: %{} = undo, service: name}, services: services}}} <- RepoManifest.read(clone, last.commit),
         %{"digest" => image} <- Enum.find(last.plan["images"], &(&1["service"] == name)) do
      case without_script(files, RepositoryHistory.files(clone, last.commit, undo.files) || []) do
        [] -> %{service: services[name], image: image, command: undo.command ++ Enum.sort(files, :desc)}
        without -> {:impossible, no_script(without)}
      end
    else
      _no_command -> {:impossible, no_script(files)}
    end
  end

  defp without_script(files, scripts), do: Enum.reject(files, fn file -> Enum.any?(scripts, &script?(&1, file)) end)

  defp no_script([file]), do: "#{file} has no undo script"
  defp no_script(files), do: "#{Enum.join(Enum.drop(files, -1), ", ")} and #{List.last(files)} have no undo script"

  @doc "Whether the file `script` undoes the migration `file`, by their names."
  @spec script?(String.t(), String.t()) :: boolean()
  def script?(script, file) do
    {name, ending} = {Path.rootname(file), Path.extname(file)}
    script in [file, name <> ".down" <> ending, name <> ".undo" <> ending]
  end
end
