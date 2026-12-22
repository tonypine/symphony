defmodule SymphonyElixir.GitHubRunners.Registration do
  @moduledoc """
  A runner's registration with GitHub: made for one job, with a configuration that works once.

  The configuration is a secret. It is made when the VM's agent asks for it, answered, and neither kept nor logged: whoever holds it can
  take a job of the repository.
  """

  alias SymphonyElixir.GitHubRunners.{Api, Jobs}
  alias SymphonyElixir.Infrastructure.Runner

  # A runner's name at GitHub is its row's id.
  @runner_prefix Runner.prefix() <> "_"

  # The group every repository of a person's account has, and the only one.
  @default_group 1

  @doc "Registers `runner` (its row) under its id: GitHub's id of it and the configuration its program starts with."
  @spec create(map(), keyword()) :: {:ok, %{github_runner_id: pos_integer(), config: String.t()}} | {:error, term()}
  def create(%{id: name, github: github, labels: labels} = runner, opts) do
    args =
      ["--method", "POST", "-f", "name=#{name}", "-F", "runner_group_id=#{@default_group}", "-f", "work_folder=_work"] ++
        Enum.flat_map(labels, &["-f", "labels[]=#{&1}"])

    case Api.call(github, "actions/runners/generate-jitconfig", args, opts) do
      {:ok, %{"runner" => %{"id" => id}, "encoded_jit_config" => config}} when is_integer(id) and is_binary(config) ->
        {:ok, %{github_runner_id: id, config: config}}

      # Nothing of the answer goes on: it may hold the configuration.
      {:ok, _unread} ->
        {:error, :no_configuration}

      {:error, reason} = error ->
        if Api.status(reason) == 409, do: create_again(runner, opts), else: error
    end
  end

  # The name is taken: by the registration of an earlier fetch that Symphony ended before it kept its id.
  defp create_again(%{id: name, github: github} = runner, opts) do
    with false <- Keyword.get(opts, :again, false),
         {:ok, %{"runners" => listed}} <- Api.call(github, "actions/runners?name=#{name}", [], opts),
         %{"id" => id} <- Enum.find(listed, &(&1["name"] == name)),
         :ok <- delete(%{runner | github_runner_id: id}, opts) do
      create(runner, Keyword.put(opts, :again, true))
    else
      {:error, _reason} = error -> error
      _not_removed -> {:error, :name_taken}
    end
  end

  @doc "Why a runner could not be registered, in a sentence."
  @spec sentence(term()) :: String.t()
  def sentence(:no_configuration), do: "GitHub answered no configuration for the runner."
  def sentence(:name_taken), do: "GitHub still has an earlier registration of the runner."
  def sentence(reason), do: Api.sentence(reason)

  @doc """
  Removes `runner`'s registration, so that GitHub gives it no job: `:ok` too for one that is gone already, as one whose job ended is.
  `:busy` when GitHub has given it a job.
  """
  @spec delete(map(), keyword()) :: :ok | :busy | {:error, term()}
  def delete(%{github_runner_id: nil}, _opts), do: :ok

  def delete(%{github: github, github_runner_id: id}, opts) do
    case Api.call(github, "actions/runners/#{id}", ["--method", "DELETE"], opts) do
      {:ok, _empty} -> :ok
      {:error, reason} -> refused(Api.status(reason), reason)
    end
  end

  @doc """
  Removes each registration of Symphony's runners of `github` that GitHub lists with no job and with all of `labels`, as GitHub would
  give a job of `labels` to any of them: what stands in for the rows while they can't be read. Answers GitHub's ids of those removed,
  or why GitHub could not be asked or refused one, after the others were tried.
  """
  @spec delete_free(String.t(), [String.t()], keyword()) :: {:ok, [pos_integer()]} | {:error, term()}
  def delete_free(github, labels, opts) do
    with {:ok, listed} <- list_runners(github, opts) do
      free = for %{"id" => id, "name" => @runner_prefix <> _, "busy" => false, "labels" => said} <- listed, Jobs.fits?(labels, label_names(said)), do: id
      deleted = Map.new(free, &{&1, delete(%{github: github, github_runner_id: &1}, opts)})
      error = Enum.find_value(deleted, fn {_id, done} -> match?({:error, _reason}, done) && done end)
      error || {:ok, for({id, :ok} <- deleted, do: id)}
    end
  end

  # Every page of GitHub's list, as `gh api --paginate --slurp` gives them: a list of pages.
  defp list_runners(github, opts) do
    with {:ok, pages} when is_list(pages) <- Api.call(github, "actions/runners?per_page=100", ["--paginate", "--slurp"], opts),
         true <- Enum.all?(pages, &match?(%{"runners" => listed} when is_list(listed), &1)) do
      {:ok, Enum.flat_map(pages, & &1["runners"])}
    else
      {:error, _reason} = error -> error
      _unread -> {:error, :unreadable_answer}
    end
  end

  defp label_names(said), do: for(%{"name" => name} when is_binary(name) <- said, do: name)

  defp refused(404, _reason), do: :ok
  defp refused(422, _reason), do: :busy
  defp refused(_status, reason), do: {:error, reason}
end
