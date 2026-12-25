defmodule SymphonyElixir.GitHub.CiRuns do
  @moduledoc """
  The GitHub Actions runs of one repository, read with `gh` and never changed: what a workflow did on
  any branch, `main` included, each run's attempts, and the text files of its artifacts. The log of a
  failed job is `SymphonyElixir.GitHub.CiLog`'s.

  `read/3` answers one of three questions, by its arguments:

    * a list of runs, newest first, filtered by `workflow`, `on_branch`, `commit` and `result`. Each
      says how many attempts it has (`attempt_count`), and one that was run again carries its
      `earlier_attempts`, so one that failed and then passed with no change reads as that;
    * one run (`run_id`): its attempts with the jobs of each, whose ids `CiLog` takes, and its
      artifacts; with `attempt`, that attempt alone;
    * one artifact (`artifact_id`): its files, with the last lines of each text one, or of `file` alone.

  Every endpoint is under the repository's own path, so an id of another repository is not found.
  Every read is `GET`, and bounded: at most #{20} runs, the #{5} newest attempts of a run, and
  artifacts whose zip and unpacked files fit their limits, of which one answer holds #{60_000}
  characters and names the files it left out.

  The scoped tool `github_ci_runs` reads it (`SymphonyElixir.AgentTools.GitHub`).
  """

  alias SymphonyElixir.GitHub.{CiLog, CiRefusal, PullRequest, RunAttempts, StepLog}

  @default_runs 10
  @max_runs 20
  @max_zip_bytes 20_000_000
  @max_unpacked_bytes 50_000_000
  @max_files 20
  @lines_per_file 200
  @lines_of_one_file 1_000
  # What one answer holds of an artifact, so it fits an agent's context.
  @max_text_chars 60_000
  @results ~w(success failure cancelled timed_out in_progress queued)
  @list_arguments ~w(workflow on_branch commit result limit)

  @type refusal :: {:ci_runs, %{String.t() => String.t()}}

  @doc "The arguments `read/3` takes."
  @spec arguments() :: [String.t()]
  def arguments, do: @list_arguments ++ ~w(run_id attempt artifact_id file)

  @doc "The results a list of runs may be filtered by."
  @spec results() :: [String.t()]
  def results, do: @results

  @doc "The most runs one list holds."
  @spec max_runs() :: pos_integer()
  def max_runs, do: @max_runs

  @doc """
  Reads what `args` ask of `repo` (`owner/repo` or `host/owner/repo`), as the moduledoc says. `opts`:
  `:gh_runner` and `:cwd` for `gh`.
  """
  @spec read(String.t(), map(), keyword()) :: {:ok, map()} | {:error, refusal() | term()}
  def read(repo, args, opts \\ []) when is_binary(repo) and is_map(args) do
    args = args |> Enum.reject(fn {_name, value} -> value in [nil, ""] end) |> Map.new()

    with {:ok, repo_parts} <- CiLog.parse_repo(repo),
         :ok <- one_question(args),
         {:ok, answer} <- answer(args, repo_parts, opts),
         do: {:ok, Map.put(answer, :repo, repo)}
  end

  defp one_question(args) do
    asked = Enum.filter([Map.has_key?(args, "run_id"), Map.has_key?(args, "artifact_id"), Enum.any?(@list_arguments, &Map.has_key?(args, &1))], & &1)

    cond do
      length(asked) > 1 -> refuse("ambiguous_ci_runs_target", "{{tool:github_ci_runs}} takes run_id, artifact_id or the filters of a list, one of the three at a time.")
      Map.has_key?(args, "file") and not Map.has_key?(args, "artifact_id") -> refuse("file_without_artifact", "`file` names a file of an artifact: pass its artifact_id too.")
      Map.has_key?(args, "attempt") and not Map.has_key?(args, "run_id") -> refuse("attempt_without_run", "`attempt` is one of a run's: pass its run_id too.")
      true -> :ok
    end
  end

  defp answer(%{"run_id" => id} = args, repo, opts) do
    with {:ok, id} <- id(id, "run_id"),
         {:ok, attempt} <- attempt(Map.get(args, "attempt")),
         do: one_run(repo, id, attempt, opts)
  end

  defp answer(%{"artifact_id" => id} = args, repo, opts), do: with({:ok, id} <- id(id, "artifact_id"), do: artifact(repo, id, Map.get(args, "file"), opts))

  defp answer(args, repo, opts) do
    with {:ok, limit} <- limit(Map.get(args, "limit", @default_runs)),
         {:ok, result} <- result(Map.get(args, "result")),
         {:ok, path} <- runs_path(repo, Map.get(args, "workflow"), opts),
         {:ok, commit} <- commit(repo, Map.get(args, "commit"), opts),
         query = for({name, value} when is_binary(value) <- [branch: Map.get(args, "on_branch"), head_sha: commit, status: result], do: {name, value}),
         {:ok, %{"workflow_runs" => runs} = page} when is_list(runs) <- get(repo, "#{path}?#{URI.encode_query(query ++ [per_page: limit])}", opts) do
      {:ok, %{total: page["total_count"], runs: runs |> Enum.take(limit) |> Enum.map(&listed(&1, repo, opts))}}
    else
      {:ok, _unexpected} -> {:error, :invalid_ci_runs_payload}
      {:error, _reason} = error -> error
    end
  end

  # -- A list --------------------------------------------------------------------------------------

  defp listed(run, repo, opts) do
    [_latest | earlier] = RunAttempts.read(run, &get(repo, &1, opts))
    run |> run_fields() |> Map.put(:earlier_attempts, earlier)
  end

  defp run_fields(run) do
    %{
      run_id: run["id"],
      workflow: run["name"],
      workflow_file: run["path"],
      started_by: run["event"],
      branch: run["head_branch"],
      commit: run["head_sha"],
      title: run["display_title"],
      url: run["html_url"],
      attempt_count: RunAttempts.count(run)
    }
    |> Map.merge(RunAttempts.latest(run))
  end

  # The path of the runs to list: the repository's, or one workflow's, by its id, its file or its name.
  defp runs_path(_repo, nil, _opts), do: {:ok, "actions/runs"}

  defp runs_path(repo, workflow, opts) do
    workflow = workflow |> to_string() |> String.replace_prefix(".github/workflows/", "")

    if workflow =~ ~r/\A(\d+|[\w-][\w.-]*\.ya?ml)\z/,
      do: {:ok, "actions/workflows/#{workflow}/runs"},
      else: named_workflow_path(repo, workflow, opts)
  end

  defp named_workflow_path(repo, name, opts) do
    case get(repo, "actions/workflows?per_page=100", opts) do
      {:ok, %{"workflows" => workflows}} when is_list(workflows) -> named_path(workflows, name)
      {:ok, _unexpected} -> {:error, :invalid_ci_runs_payload}
      {:error, _reason} = error -> error
    end
  end

  defp named_path(workflows, name) do
    case Enum.find(workflows, &(&1["name"] == name or Path.rootname(Path.basename(&1["path"] || "")) == name)) do
      %{"id" => id} -> {:ok, "actions/workflows/#{id}/runs"}
      nil -> refuse("workflow_not_found", "The repository has no workflow named #{inspect(name)}. It has: #{Enum.map_join(workflows, ", ", & &1["name"])}.")
    end
  end

  # GitHub filters runs by a whole commit id, so a short one is looked up.
  defp commit(_repo, nil, _opts), do: {:ok, nil}

  defp commit(repo, commit, opts) do
    cond do
      not (is_binary(commit) and commit =~ ~r/\A[0-9a-fA-F]{7,40}\z/) -> refuse("invalid_commit", "`commit` must be a commit id, 7 to 40 hexadecimal digits.")
      String.length(commit) == 40 -> {:ok, commit}
      true -> with {:ok, found} <- get(repo, "commits/#{commit}", opts), do: {:ok, found["sha"]}
    end
  end

  defp result(nil), do: {:ok, nil}
  defp result(result) when result in @results, do: {:ok, result}
  defp result(_other), do: refuse("invalid_result", "`result` must be one of #{Enum.join(@results, ", ")}.")

  defp limit(limit) when is_integer(limit) and limit in 1..@max_runs, do: {:ok, limit}
  defp limit(_other), do: refuse("invalid_limit", "`limit` must be a number from 1 to #{@max_runs}.")

  # -- One run -------------------------------------------------------------------------------------

  defp one_run(repo, id, attempt, opts) do
    with {:ok, run} <- get(repo, "actions/runs/#{id}", opts),
         :ok <- has_attempt(run, attempt),
         {:ok, artifacts} <- get(repo, "actions/runs/#{id}/artifacts?per_page=100", opts) do
      get = &get(repo, &1, opts)
      attempts = if attempt, do: [RunAttempts.read_one(run, attempt, get)], else: RunAttempts.read(run, get)
      attempts = for attempt <- attempts, do: Map.put(attempt, :jobs, jobs(repo, id, attempt.attempt, opts))

      {:ok, %{run: run |> run_fields() |> Map.put(:attempts, attempts), artifacts: for(artifact <- List.wrap(artifacts["artifacts"]), do: artifact_fields(artifact))}}
    end
  end

  defp has_attempt(run, attempt) do
    count = RunAttempts.count(run)
    if attempt == nil or attempt <= count, do: :ok, else: refuse("attempt_not_found", "Run #{run["id"]} has no attempt #{attempt}: it has #{count}.")
  end

  # The attempt's jobs, or why they could not be read: the run itself still reads.
  defp jobs(repo, id, attempt, opts) do
    case get(repo, "actions/runs/#{id}/attempts/#{attempt}/jobs?per_page=100", opts) do
      {:ok, %{"jobs" => jobs}} when is_list(jobs) ->
        for job <- jobs do
          %{
            job_id: job["id"],
            name: job["name"],
            conclusion: job["conclusion"],
            failed_steps: for(step <- List.wrap(job["steps"]), CiLog.failed?(step["conclusion"]), do: step["name"])
          }
        end

      {:error, reason} ->
        %{unread: "The jobs of attempt #{attempt} could not be read. #{CiRefusal.sentence(reason)}"}

      {:ok, _no_jobs} ->
        %{unread: "The jobs of attempt #{attempt} could not be read. #{CiRefusal.sentence(:invalid_run_jobs_payload)}"}
    end
  end

  defp artifact_fields(artifact), do: %{artifact_id: artifact["id"], name: artifact["name"], bytes: artifact["size_in_bytes"], expired: artifact["expired"]}

  # -- One artifact --------------------------------------------------------------------------------

  defp artifact(repo, id, file, opts) do
    with {:ok, artifact} <- get(repo, "actions/artifacts/#{id}", opts),
         :ok <- readable(artifact),
         {:ok, zip} <- PullRequest.run_gh(CiLog.api_args(repo, "#{repo_path(repo)}/actions/artifacts/#{id}/zip"), opts),
         {:ok, files} <- unpack(zip),
         {:ok, files} <- chosen(files, file) do
      lines = if file, do: @lines_of_one_file, else: @lines_per_file
      {shown, omitted} = files |> Enum.map(&file_read(&1, lines)) |> fitting()
      {:ok, %{artifact: artifact_fields(artifact), files: shown, omitted_files: for(file <- omitted, do: Map.take(file, [:name, :bytes]))}}
    end
  end

  defp readable(%{"expired" => true, "name" => name}), do: refuse("artifact_expired", "GitHub no longer keeps the artifact #{name}.")

  defp readable(%{"size_in_bytes" => bytes}) when is_integer(bytes) and bytes > @max_zip_bytes,
    do: refuse("artifact_too_large", "The artifact is #{bytes} bytes; {{tool:github_ci_runs}} reads at most #{@max_zip_bytes}.")

  defp readable(_artifact), do: :ok

  # The sizes are read before anything is unpacked, and it is unpacked in memory: no file is written.
  defp unpack(zip) do
    with {:ok, entries} <- :zip.table(zip),
         bytes = Enum.sum(for {:zip_file, _name, info, _comment, _offset, _size} <- entries, do: elem(info, 1)),
         {:fits, true} <- {:fits, bytes <= @max_unpacked_bytes},
         {:ok, files} <- :zip.unzip(zip, [:memory]) do
      {:ok, files |> Enum.map(fn {name, contents} -> {to_string(name), contents} end) |> Enum.reject(&String.ends_with?(elem(&1, 0), "/")) |> Enum.sort()}
    else
      {:fits, false} -> refuse("artifact_too_large", "The artifact unpacks to more than #{@max_unpacked_bytes} bytes, which {{tool:github_ci_runs}} does not read.")
      {:error, _reason} -> refuse("artifact_unreadable", "GitHub's answer for the artifact is not a zip file that can be read.")
    end
  end

  defp chosen(files, nil), do: {:ok, files}

  defp chosen(files, file) do
    case List.keyfind(files, file, 0) do
      nil -> refuse("file_not_found", "The artifact has no file #{inspect(file)}. It has: #{files |> Enum.take(50) |> Enum.map_join(", ", &elem(&1, 0))}.")
      found -> {:ok, [found]}
    end
  end

  # The files an answer has room for, in order, and the ones it leaves out.
  defp fitting(files) do
    totals = Enum.scan(files, 0, &(String.length(&1.text || "") + &2))
    {shown, omitted} = files |> Enum.zip(totals) |> Enum.with_index() |> Enum.split_while(fn {{_file, total}, at} -> at == 0 or (at < @max_files and total <= @max_text_chars) end)
    {for({{file, _total}, _at} <- shown, do: file), for({{file, _total}, _at} <- omitted, do: file)}
  end

  defp file_read({name, contents}, most) do
    if String.valid?(contents) and not String.contains?(contents, <<0>>) do
      lines = contents |> String.trim_trailing() |> String.split("\n")
      kept = Enum.take(lines, -most)
      text = Enum.map_join(kept, "\n", &StepLog.clip/1)
      truncated? = length(lines) > most or String.length(text) > @max_text_chars
      %{name: name, bytes: byte_size(contents), text: String.slice(text, max(String.length(text) - @max_text_chars, 0), @max_text_chars), total_lines: length(lines), truncated: truncated?}
    else
      %{name: name, bytes: byte_size(contents), text: nil, binary: true}
    end
  end

  # -- GitHub --------------------------------------------------------------------------------------

  defp id(id, _name) when is_integer(id) and id > 0, do: {:ok, id}

  defp id(id, name) do
    if is_binary(id) and id =~ ~r/\A[1-9]\d*\z/, do: {:ok, id}, else: refuse("invalid_id", "`#{name}` must be a positive number.")
  end

  defp attempt(nil), do: {:ok, nil}

  defp attempt(number) do
    with {:ok, number} <- id(number, "attempt"), do: {:ok, number |> to_string() |> String.to_integer()}
  end

  defp get(repo, path, opts) do
    with {:ok, output} <- PullRequest.run_gh(CiLog.api_args(repo, "#{repo_path(repo)}/#{path}"), opts) do
      case Jason.decode(output) do
        {:ok, %{} = answer} -> {:ok, answer}
        _other -> {:error, :invalid_ci_runs_payload}
      end
    end
  end

  defp repo_path(repo), do: "repos/#{repo.owner}/#{repo.name}"

  defp refuse(code, message), do: {:error, {:ci_runs, %{"code" => code, "message" => message}}}
end
