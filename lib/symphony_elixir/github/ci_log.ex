defmodule SymphonyElixir.GitHub.CiLog do
  @moduledoc """
  The failed jobs of a GitHub Actions run, a single job or a pull request's checks, read with `gh`
  and bounded for an agent's context or a ticket.

  A job id belongs to one attempt of its run, and its log is read by that id from the jobs API
  (`SymphonyElixir.GitHub.PullRequest.job_log/3`). `gh run view --job <id>` is never used for it:
  without `--attempt` it downloads the logs of the run's latest attempt and finds the job in them by
  its name, so the log of a failure that was run again came back as the rerun's.

  A run is read at one attempt. Asked for none, with `failed_only`, it is the newest that failed, so a
  failure is not replaced by the rerun that passed; else the latest. The read names the attempt, lists
  the others with their conclusions (`attempts`), and `attempt_notice` says so when there are several.

  Each job comes with its failed steps, its check annotations (`Process completed with exit code
  1`, a test's `file:line`) and its log, without timestamps and colours. With `failed_only`, the log is
  the failed steps' own lines, cut out by `SymphonyElixir.GitHub.StepLog` (`log_of: "failed_steps"`).
  When they cannot be told apart, the log is the whole job's (`log_of: "job"`) and `notice` says so,
  naming the steps.

  A log comes back whole when it fits: at most 400 lines a job and 40,000 characters an answer,
  shared between its jobs. That is some 13,000 tokens, which leaves room in an agent's context, and more
  than nearly every failed step prints. A longer one comes back as its end, where a step's failure is,
  with `first_line`, `last_line` and `total_lines`, and `rest` names the call that reads the other
  lines: the job's id with `:from_line`.

  The read is held to one repository: a run or job whose URL is not that repository's is refused, and
  so, when `failed_only` is set, is a job that did not fail.

  It is the one read of a failed log: the scoped tool `github_ci_log` gives it to any agent run
  (`SymphonyElixir.AgentTools.GitHub`), the epic review quotes it in the follow-up it files for a red CI
  (`SymphonyElixir.EpicReview`), and what Symphony reads of a red check or of a red run on its own, it reads
  through `SymphonyElixir.GitHub.FailedLog`, from the ids it already holds. The fix tickets of `main`'s
  workflows cut the same jobs' logs with the same `SymphonyElixir.GitHub.StepLog` (`SymphonyElixir.GitHub.FailedJobs`).
  """

  alias SymphonyElixir.GitHub.{CiRefusal, FailedTests, PullRequest, RunAttempts, StepLog}

  @default_line_limit 400
  @answer_chars 40_000
  @job_limit 10
  @annotation_limit 50

  @typedoc "What to read: a workflow run, one job, several jobs, or the checks of a pull request, by number."
  @type target :: {:run, String.t()} | {:job, String.t()} | {:jobs, [String.t(), ...]} | {:pr, String.t()}

  @typedoc """
  One job's read: the attempt it ran in, its failed steps, annotations and lines `first_line` to
  `last_line` of its log, and what that log is of: `"failed_steps"` (the failed steps' own lines) or
  `"job"` (every step's), with a `notice` when the failed steps' lines could not be told apart from the
  job's or its log could not be read, and how to read the `rest` when lines were left out.
  """
  @type job :: %{
          optional(:failed_tests) => [FailedTests.t()],
          required(:job_id) => String.t(),
          required(:run_id) => String.t() | nil,
          required(:attempt) => pos_integer() | nil,
          required(:name) => String.t() | nil,
          required(:conclusion) => String.t() | nil,
          required(:url) => String.t() | nil,
          required(:runner_name) => String.t() | nil,
          required(:failed_steps) => [String.t()],
          required(:annotations) => [String.t()],
          required(:log) => String.t(),
          required(:log_of) => String.t(),
          required(:notice) => String.t() | nil,
          required(:first_line) => non_neg_integer(),
          required(:last_line) => non_neg_integer(),
          required(:total_lines) => non_neg_integer(),
          required(:truncated) => boolean(),
          required(:rest) => String.t() | nil
        }

  @typedoc """
  The read: the repository, the target, the jobs read and how many more were left out; for a run, the
  `attempt` read, how many it has and what each came to.
  """
  @type read :: %{
          optional(:attempt) => pos_integer(),
          optional(:attempt_count) => pos_integer(),
          optional(:attempts) => [RunAttempts.attempt()],
          optional(:attempt_notice) => String.t() | nil,
          required(:repo) => String.t(),
          required(:target) => String.t(),
          required(:workflow) => String.t() | nil,
          required(:url) => String.t() | nil,
          required(:failed_only) => boolean(),
          required(:line_limit) => pos_integer(),
          required(:jobs) => [job()],
          required(:omitted_jobs) => non_neg_integer()
        }

  @doc "How many log lines a job comes with at most, by default."
  @spec default_line_limit() :: pos_integer()
  def default_line_limit, do: @default_line_limit

  @doc "How many jobs one read returns at most; the rest are counted in `omitted_jobs`."
  @spec job_limit() :: pos_integer()
  def job_limit, do: @job_limit

  @doc "How many characters of logs one read holds at most, shared between its jobs."
  @spec answer_chars() :: pos_integer()
  def answer_chars, do: @answer_chars

  @doc """
  The target of a tool call's arguments: exactly one of `run_id`, `job_id` and `pr_number`, each a
  positive integer or a string of digits.
  """
  @spec target(map()) :: {:ok, target()} | {:error, term()}
  def target(args) when is_map(args) do
    case Enum.reject([run: args["run_id"], job: args["job_id"], pr: args["pr_number"]], &is_nil(elem(&1, 1))) do
      [{kind, id}] -> with {:ok, id} <- numeric_id(id), do: {:ok, {kind, id}}
      [] -> {:error, :missing_ci_log_target}
      _several -> {:error, :ambiguous_ci_log_target}
    end
  end

  defp numeric_id(id) when is_integer(id) and id > 0, do: {:ok, Integer.to_string(id)}

  defp numeric_id(id) when is_binary(id) do
    if String.match?(id, ~r/\A[1-9]\d*\z/), do: {:ok, id}, else: {:error, :invalid_ci_log_target}
  end

  defp numeric_id(_id), do: {:error, :invalid_ci_log_target}

  @doc """
  The options of `read/3` in a tool call's arguments: `attempt`, one of a `run_id`'s, and `from_line`,
  a line of a `job_id`'s log. A job id is already one attempt's.
  """
  @spec options(map()) :: {:ok, keyword()} | {:error, term()}
  def options(args) when is_map(args) do
    cond do
      args["attempt"] != nil and args["run_id"] == nil ->
        refuse("attempt_without_run", "`attempt` is one of a run's: pass it with run_id. A job_id is one attempt's job already, so pass that alone.")

      args["from_line"] != nil and args["job_id"] == nil ->
        refuse("from_line_without_job", "`from_line` is a line of one job's log: pass it with that job's job_id.")

      true ->
        with {:ok, attempt} <- positive(args, "attempt"),
             {:ok, from_line} <- positive(args, "from_line"),
             do: {:ok, [attempt: attempt, from_line: from_line]}
    end
  end

  defp positive(args, name) do
    case args[name] && numeric_id(args[name]) do
      nil -> {:ok, nil}
      {:ok, number} -> {:ok, String.to_integer(number)}
      {:error, _reason} -> refuse("invalid_#{name}", "`#{name}` must be a positive number.")
    end
  end

  @doc """
  The `owner/repo` (or `host/owner/repo` on GitHub Enterprise) of a GitHub run, job or pull request
  URL, or nil for any other URL.
  """
  @spec repo_from_url(term()) :: String.t() | nil
  def repo_from_url(url) when is_binary(url) do
    case Regex.run(~r{\Ahttps?://([^/\s]+)/([^/\s]+)/([^/\s]+)/(?:actions|pull)/}, url) do
      [_full, "github.com", owner, name] -> "#{owner}/#{name}"
      [_full, host, owner, name] -> "#{host}/#{owner}/#{name}"
      nil -> nil
    end
  end

  def repo_from_url(_url), do: nil

  @doc """
  Reads `target` in `repo` (`owner/repo` or `host/owner/repo`).

  Options: `:failed_only` (default true: only failed jobs, and only their failed steps' log),
  `:attempt` (the attempt of a run to read, else as the moduledoc says), `:from_line` (the log's lines
  from that one on, for a job, in place of its end), `:line_limit` (the most lines per job, default
  #{@default_line_limit}), `:max_chars` (fewer characters of logs than the #{@answer_chars} an answer
  holds), `:whole` (every line of every job, for a reader that looks for something in them rather than an agent),
  `:annotations` (default true: read each job's), `:failed_tests` (default false: each job comes with the
  tests it names as failed, `SymphonyElixir.GitHub.FailedTests.list/2`), and `:gh_runner` and `:cwd` for `gh`.
  """
  @spec read(String.t(), target(), keyword()) :: {:ok, read()} | {:error, term()}
  def read(repo, target, opts \\ []) when is_binary(repo) and is_list(opts) do
    failed_only = Keyword.get(opts, :failed_only, true)
    line_limit = Keyword.get(opts, :line_limit, @default_line_limit)

    with {:ok, repo_parts} <- parse_repo(repo),
         {:ok, source, jobs, omitted} <- jobs(repo_parts, target, failed_only, opts),
         limits = limits(line_limit, length(jobs), opts),
         {:ok, jobs} <- read_jobs(jobs, repo_parts, failed_only, limits, opts),
         :ok <- line_in_log(jobs, Keyword.get(opts, :from_line)) do
      {:ok,
       Map.merge(source, %{
         repo: repo,
         target: target_label(target),
         failed_only: failed_only,
         line_limit: line_limit,
         jobs: jobs,
         omitted_jobs: omitted
       })}
    end
  end

  defp limits(line_limit, job_count, opts) do
    if whole?(opts),
      do: [max_lines: :infinity, max_chars: :infinity],
      else: [max_lines: line_limit, max_chars: opts |> Keyword.get(:max_chars, @answer_chars) |> min(@answer_chars) |> div(job_count)]
  end

  defp whole?(opts), do: Keyword.get(opts, :whole, false)

  @typedoc "A repository's host, owner and name, and the text they were read from."
  @type repo_parts :: %{host: String.t(), owner: String.t(), name: String.t(), repo: String.t()}

  @doc "The host, owner and name of `repo` (`owner/repo` or `host/owner/repo`)."
  @spec parse_repo(String.t()) :: {:ok, repo_parts()} | {:error, term()}
  def parse_repo(repo) do
    parts = String.split(repo, "/")

    case if("" in parts, do: [], else: parts) do
      [owner, name] -> {:ok, %{host: "github.com", owner: owner, name: name, repo: repo}}
      [host, owner, name] -> {:ok, %{host: host, owner: owner, name: name, repo: repo}}
      _other -> {:error, {:invalid_ci_log_repo, repo}}
    end
  end

  defp target_label({:jobs, ids}), do: "jobs #{Enum.join(ids, ", ")}"
  defp target_label({kind, id}), do: "#{kind} #{id}"

  # What the target is, the jobs to read for it in the order GitHub lists them (at most
  # `@job_limit`), and how many more were left out.
  defp jobs(repo, {:run, run_id}, failed_only, opts) do
    with {:ok, run} <- get(repo, "actions/runs/#{run_id}", :invalid_ci_run_payload, opts),
         :ok <- in_repo(run["html_url"], repo, {:run_not_in_repo, run_id, repo.repo}),
         attempts = RunAttempts.read(run, &get(repo, &1, :invalid_ci_run_payload, opts)),
         {:ok, attempt} <- attempt_to_read(attempts, Keyword.get(opts, :attempt), failed_only, run_id),
         {:ok, jobs} <- PullRequest.attempt_jobs(repo.repo, run_id, attempt, opts) do
      jobs = for job <- jobs, do: job |> Map.put(:job_id, job.id) |> with_failed_steps(run_id, attempt)

      case select(jobs, failed_only) do
        [] ->
          {:error, {:no_failed_jobs, "attempt #{attempt} of run #{run_id} (its attempts: #{conclusions(attempts)})"}}

        selected ->
          read = %{workflow: run["name"], url: run["html_url"], attempt: attempt, attempt_count: RunAttempts.count(run), attempts: attempts}
          {:ok, Map.put(read, :attempt_notice, attempt_notice(read)), within_limit(selected, opts), omitted(selected, opts)}
      end
    end
  end

  defp jobs(repo, {:job, job_id}, failed_only, opts) do
    with {:ok, job} <- api_job(repo, job_id, opts),
         :ok <- failed_if_required(job, failed_only) do
      {:ok, %{workflow: nil, url: job.url}, [job], 0}
    end
  end

  defp jobs(repo, {:jobs, ids}, failed_only, opts) do
    with {:ok, source, jobs, omitted} <- api_jobs(repo, ids, nil, opts),
         :ok <- all_failed_if_required(jobs, failed_only) do
      {:ok, source, jobs, omitted}
    end
  end

  defp jobs(repo, {:pr, number}, failed_only, opts) do
    pr_url = "https://#{repo.host}/#{repo.owner}/#{repo.name}/pull/#{number}"

    with {:ok, status} <- PullRequest.fetch_ci_status(pr_url, opts) do
      job_ids =
        status
        |> Map.get(:checks, [])
        |> Enum.filter(&(not failed_only or failed?(Map.get(&1, :conclusion))))
        |> Enum.flat_map(&check_job_id(&1, repo))
        |> Enum.uniq()

      case job_ids do
        [] -> {:error, {:no_failed_jobs, "the checks of pull request #{number}, each as its latest attempt ended"}}
        ids -> api_jobs(repo, ids, pr_url, opts)
      end
    end
  end

  # The attempt a run is read at. `attempts` holds the newest ones, the latest first.
  defp attempt_to_read([latest | _earlier] = attempts, nil, failed_only, _run_id) do
    failed = if failed_only, do: Enum.find(attempts, &failed?(Map.get(&1, :conclusion)))
    {:ok, (failed || latest).attempt}
  end

  defp attempt_to_read([%{attempt: count} | _earlier], asked, _failed_only, _run_id) when is_integer(asked) and asked <= count, do: {:ok, asked}

  defp attempt_to_read([%{attempt: count} | _earlier], asked, _failed_only, run_id),
    do: refuse("attempt_not_found", "Run #{run_id} has no attempt #{asked}: it has #{count}.")

  defp attempt_notice(%{attempt_count: 1}), do: nil

  defp attempt_notice(%{attempt: attempt, attempt_count: count, attempts: attempts}) do
    "This is attempt #{attempt} of #{count}. The run's attempts, the latest first: #{conclusions(attempts)}. Pass `attempt` with the run_id to read another."
  end

  defp conclusions(attempts), do: Enum.map_join(attempts, ", ", &"#{&1.attempt} #{conclusion(&1)}")

  defp conclusion(%{unread: why}), do: "could not be read (#{String.trim_trailing(why, ".")})"
  defp conclusion(%{conclusion: conclusion, status: status}), do: conclusion || status || "has no conclusion"

  # A pull request's check is read when it is a GitHub Actions job of this repository; a status
  # context or another app's check has no log to read.
  defp check_job_id(%{details_url: url}, repo) when is_binary(url) do
    with :ok <- in_repo(url, repo, :other_repo),
         [_full, job_id] <- Regex.run(~r{/actions/runs/\d+/job/(\d+)}, url) do
      [job_id]
    else
      _other -> []
    end
  end

  defp check_job_id(_check, _repo), do: []

  defp api_jobs(repo, ids, url, opts) do
    ids
    |> within_limit(opts)
    |> Enum.reduce_while({:ok, []}, fn id, {:ok, jobs} ->
      case api_job(repo, id, opts) do
        {:ok, job} -> {:cont, {:ok, [job | jobs]}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, jobs} -> {:ok, %{workflow: nil, url: url}, Enum.reverse(jobs), omitted(ids, opts)}
      {:error, reason} -> {:error, reason}
    end
  end

  defp within_limit(jobs, opts), do: if(whole?(opts), do: jobs, else: Enum.take(jobs, @job_limit))
  defp omitted(jobs, opts), do: length(jobs) - length(within_limit(jobs, opts))

  defp api_job(repo, job_id, opts) do
    with {:ok, job} <- get(repo, "actions/jobs/#{job_id}", :invalid_ci_job_payload, opts),
         :ok <- in_repo(job["html_url"], repo, {:job_not_in_repo, job_id, repo.repo}) do
      {:ok,
       with_failed_steps(
         %{job_id: job_id, name: job["name"], conclusion: upcase(job["conclusion"]), url: job["html_url"], runner_name: job["runner_name"], steps: StepLog.steps(job["steps"])},
         id(job["run_id"]),
         job["run_attempt"]
       )}
    end
  end

  defp with_failed_steps(job, run_id, attempt) do
    job
    |> Map.take([:job_id, :name, :conclusion, :url, :runner_name, :steps])
    |> Map.merge(%{run_id: run_id, attempt: attempt, failed_steps: for(%{name: name} <- StepLog.failed(job.steps), is_binary(name), do: name)})
  end

  defp get(repo, path, error, opts) do
    with {:ok, output} <- PullRequest.run_gh(api_args(repo, "repos/#{repo.owner}/#{repo.name}/#{path}"), opts), do: decode(output, error)
  end

  defp select(jobs, true), do: Enum.filter(jobs, &failed?(&1.conclusion))
  defp select(jobs, false), do: jobs

  defp failed_if_required(_job, false), do: :ok

  defp failed_if_required(job, true) do
    if failed?(job.conclusion), do: :ok, else: {:error, {:job_not_failed, job.job_id, job.conclusion}}
  end

  defp all_failed_if_required(jobs, failed_only),
    do: jobs |> Enum.map(&failed_if_required(&1, failed_only)) |> Enum.find(:ok, &(&1 != :ok))

  @doc "Whether a run's, job's or step's conclusion is a failure (`failure`, `timed_out`, `cancelled`, …)."
  @spec failed?(term()) :: boolean()
  def failed?(conclusion), do: StepLog.failed?(conclusion)

  # A run or job is this repository's when its URL is under the repository's URL, compared without
  # case as GitHub compares owners and names.
  defp in_repo(url, repo, error) when is_binary(url) do
    prefix = String.downcase("https://#{repo.host}/#{repo.owner}/#{repo.name}/")
    if String.starts_with?(String.downcase(url), prefix), do: :ok, else: {:error, error}
  end

  defp in_repo(_url, _repo, error), do: {:error, error}

  # Each job with its log. One whose log cannot be read (it was cancelled before it ran, say) says why
  # and leaves the others' readable; the read fails when no log can be.
  defp read_jobs(jobs, repo, failed_only, limits, opts) do
    logs = for job <- jobs, do: {job, job_log(job, repo, opts)}

    case Enum.all?(logs, &match?({_job, {:error, _reason}}, &1)) and hd(logs) do
      {job, {:error, reason}} -> {:error, {:ci_log_unavailable, job.job_id, reason}}
      false -> {:ok, for({job, log} <- logs, do: read_job(job, log, repo, failed_only, limits, opts))}
    end
  end

  # GitHub has no log of a job that has not ended, and answers a storage error for it.
  defp job_log(job, repo, opts) do
    with {:error, _reason} = refused <- PullRequest.job_log(repo.repo, job.job_id, opts),
         do: if(job.conclusion, do: refused, else: {:error, :job_not_ended})
  end

  defp read_job(job, {:ok, log}, repo, failed_only, limits, opts) do
    {lines, scope} = scope(job, log, failed_only)
    page = StepLog.page(lines, limits ++ Keyword.take(opts, [:from_line]))

    job
    |> Map.delete(:steps)
    |> Map.merge(page)
    |> Map.merge(scope)
    |> Map.merge(%{rest: rest(page, job, failed_only), annotations: annotations(job, repo, opts)})
    |> put_failed_tests(lines, repo, opts)
  end

  defp read_job(job, {:error, reason}, repo, _failed_only, limits, opts) do
    job
    |> Map.delete(:steps)
    |> Map.merge(StepLog.page([], limits))
    |> Map.merge(%{log_of: "job", notice: "This job's log could not be read. #{CiRefusal.sentence(reason)}", rest: nil, annotations: annotations(job, repo, opts)})
    |> put_failed_tests([], repo, opts)
  end

  # Read from every line of the scope, not the ones the answer keeps.
  defp put_failed_tests(job, lines, repo, opts) do
    if Keyword.get(opts, :failed_tests, false),
      do: Map.put(job, :failed_tests, FailedTests.list(read_annotations(job, repo, opts), Enum.map_join(lines, "\n", &StepLog.plain/1))),
      else: job
  end

  # How to read the lines a page left out: the ones before it, a page back, and the ones after it.
  defp rest(%{truncated: false}, _job, _failed_only), do: nil

  defp rest(%{first_line: first, last_line: last, total_lines: total}, job, failed_only) do
    before = if first > 1, do: "from_line #{max(first - (last - first + 1), 1)} for the ones just before them"
    later = if last < total, do: "from_line #{last + 1} for the ones after them"
    whole_job = if failed_only, do: "", else: ", failed_only false"
    from_line = [before, later] |> Enum.reject(&is_nil/1) |> Enum.join(", or ")

    "These are lines #{first} to #{last} of #{total}. Call {{tool:github_ci_log}} with job_id #{job.job_id}#{whole_job} and #{from_line}."
  end

  # Past the last line there is nothing to show, which would read as an empty log.
  defp line_in_log([%{first_line: 0, total_lines: total, job_id: job_id}], from_line) when is_integer(from_line) and from_line > 1,
    do: refuse("from_line_past_end", "The log of job #{job_id} has #{total} lines, so none from line #{from_line} on.")

  defp line_in_log(_jobs, _from_line), do: :ok

  # The failed steps' own lines, in order, when each can be told apart from the job's log; else the
  # job's log, said to be the whole job's and not those steps'.
  defp scope(job, log, true) do
    case StepLog.failed(job.steps) do
      [] -> {StepLog.lines(log), %{log_of: "job", notice: nil}}
      steps -> isolated(log, Enum.map(steps, &{&1, StepLog.isolate(log, &1)}))
    end
  end

  defp scope(_job, log, false), do: {StepLog.lines(log), %{log_of: "job", notice: nil}}

  defp isolated(log, isolated) do
    case for({step, :error} <- isolated, do: step_label(step)) do
      [] -> {Enum.flat_map(isolated, fn {_step, {:ok, lines}} -> lines end), %{log_of: "failed_steps", notice: nil}}
      unseparated -> {StepLog.lines(log), %{log_of: "job", notice: unseparated_notice(unseparated)}}
    end
  end

  defp step_label(%{name: name, number: number}) when is_integer(number), do: "#{number} “#{name}”"
  defp step_label(%{name: name}), do: "“#{name}”"

  defp unseparated_notice([step]),
    do:
      "The lines of the failed step #{step} could not be separated from the job's log: GitHub's log names no step for them and " <>
        "the step's times do not place them. The log below is the whole job's, every step's, not that step's own output."

  defp unseparated_notice(steps),
    do:
      "The lines of the failed steps #{Enum.join(steps, ", ")} could not be separated from the job's log: GitHub's log names no step " <>
        "for them and the steps' times do not place them. The log below is the whole job's, every step's, not those steps' own output."

  # The job's check annotations, the lines GitHub shows on the run's summary. An unreadable list
  # leaves them out: the log is what the read is for.
  defp annotations(job, repo, opts) do
    if Keyword.get(opts, :annotations, true),
      do: job |> read_annotations(repo, opts) |> Enum.map(&annotation_line/1) |> Enum.take(@annotation_limit),
      else: []
  end

  @doc """
  The check annotations of a job (its `job_id`) of the repository `repo`, as GitHub's API lists them;
  `[]` when they can't be read. `opts` go to `gh`.
  """
  @spec read_annotations(map(), repo_parts(), keyword()) :: [map()]
  def read_annotations(%{job_id: job_id}, repo, opts) do
    with {:ok, output} <- PullRequest.run_gh(api_args(repo, "repos/#{repo.owner}/#{repo.name}/check-runs/#{job_id}/annotations"), opts),
         {:ok, list} when is_list(list) <- Jason.decode(output) do
      Enum.filter(list, &is_map/1)
    else
      _unreadable -> []
    end
  end

  defp annotation_line(annotation) do
    place = Enum.reject([annotation["path"], annotation["start_line"]], &(&1 in [nil, ""])) |> Enum.join(":")
    text = Enum.reject([annotation["title"], annotation["message"]], &(&1 in [nil, ""])) |> Enum.join(": ")

    [annotation["annotation_level"], place, text]
    |> Enum.reject(&(&1 in [nil, ""]))
    |> Enum.join(" ")
    |> String.replace(~r/\s*\n\s*/, " ")
    |> StepLog.clip()
  end

  @doc "The `gh` arguments that read `endpoint` on the host of `parse_repo/1`'s answer."
  @spec api_args(repo_parts(), String.t()) :: [String.t()]
  def api_args(%{host: "github.com"}, endpoint), do: ["api", endpoint]
  def api_args(%{host: host}, endpoint), do: ["api", "--hostname", host, endpoint]

  defp decode(output, error) do
    case Jason.decode(output) do
      {:ok, %{} = decoded} -> {:ok, decoded}
      _other -> {:error, error}
    end
  end

  defp refuse(code, message), do: {:error, {:ci_log, %{"code" => code, "message" => message}}}

  defp id(value) when is_integer(value), do: Integer.to_string(value)
  defp id(value) when is_binary(value), do: value
  defp id(_value), do: nil

  defp upcase(value) when is_binary(value), do: value |> String.trim() |> String.upcase()
  defp upcase(_value), do: nil
end
