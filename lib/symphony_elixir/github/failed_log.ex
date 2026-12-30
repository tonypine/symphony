defmodule SymphonyElixir.GitHub.FailedLog do
  @moduledoc """
  The failed log of a red check or run, read from the ids Symphony holds of it: the id of the job a
  check ran as, which is one attempt's, or a run's id with the attempt that was red. It is read through
  `SymphonyElixir.GitHub.CiLog`, as `github_ci_log` reads it, so a rerun that starts in between never
  changes which attempt's log it is.

  `read/3` cuts it down for a CI Fix run's prompt: the last lines of each failed job's failed steps, and
  the first of them that reads like an error alone, which the red backstop's fix ticket quotes as
  evidence and which is the failure signature the same-failure streak compares between runs. The excerpt
  keeps the lines before that one: the line that names the cause need not read like an error. `text/2` is the
  whole of it, for a reader that looks for something in it: the tests it names (`failed_tests/1`), a missing
  secret (`SymphonyElixir.HumanActions.CiSecrets`).
  """

  alias SymphonyElixir.GitHub.{CiLog, FailedTests, StepLog}

  @no_job_id "The failed checks name no GitHub Actions job, so there is no log of theirs to read."
  @error_line ~r/(error|failed|failure|exception|stacktrace|traceback|panic)/i
  # How Vitest, Playwright, Mocha, Node, Jest, Go and TAP start the line of a test that passed.
  @passed_test_starts ["✓", "✔", "√", "--- PASS", "PASS ", "ok "]
  @failed_test [~r/\A\d+\) (test .+ \([\w.]+\))\z/, ~r/\ATest Case '(.+)' failed/, ~r/\AFAILED (\S+)/]

  @typedoc "The excerpt for the prompt and the first error line in it, with the jobs read and the tests each names as failed when asked for."
  @type log :: %{
          required(:excerpt) => String.t(),
          required(:error) => String.t(),
          optional(:jobs) => [%{job_id: String.t(), name: String.t() | nil, failed_tests: [FailedTests.t()]}]
        }

  @doc """
  The ids of the jobs `checks` ran as, once each. A check that is no GitHub Actions job (a status context,
  another app's) has none.
  """
  @spec job_ids([map()]) :: [String.t()]
  def job_ids(checks), do: for(%{job_id: id} when is_integer(id) or (is_binary(id) and id != "") <- checks, uniq: true, do: to_string(id))

  @doc """
  The excerpt of the failed logs of jobs `job_ids`, at most `line_limit` lines each, with the first error
  line found. One job gives its excerpt alone; several are each headed by their name and id. No job id
  gives a line saying so. `opts[:repo]` is the repository (`owner/repo` or `host/owner/repo`),
  `opts[:failed_tests]` asks for the tests each job names as failed (`jobs`),
  `opts[:github]` a module whose `read_ci_log/3` replaces `SymphonyElixir.GitHub.CiLog.read/3`; the other
  `opts` go to `gh`.
  """
  @spec read([String.t()], pos_integer(), keyword()) :: {:ok, log()} | {:error, term()}
  def read([], _line_limit, _opts), do: {:ok, %{excerpt: @no_job_id, error: @no_job_id}}

  def read(job_ids, line_limit, opts) when is_list(job_ids) do
    case read_ci_log({:jobs, job_ids}, [line_limit: line_limit], opts) do
      {:ok, %{jobs: jobs}} -> {:ok, put_jobs(%{excerpt: excerpt(jobs, job_ids), error: first_error(jobs)}, jobs, opts)}
      {:error, reason} -> {:error, {:failed_log_unavailable, Enum.join(job_ids, ", "), reason}}
    end
  end

  defp put_jobs(log, jobs, opts) do
    if Keyword.get(opts, :failed_tests, false),
      do: Map.put(log, :jobs, for(job <- jobs, do: %{job_id: job.job_id, name: job.name, failed_tests: Map.get(job, :failed_tests, [])})),
      else: log
  end

  @doc """
  The names of the tests that failed in the jobs of `target`: those GitHub or a test runner's reader names
  (`SymphonyElixir.GitHub.FailedTests`), else those the log's lines report (`failed_tests/1`). `opts` are `text/2`'s.
  """
  @spec test_names(CiLog.target(), keyword()) :: {:ok, [String.t()]} | {:error, term()}
  def test_names(target, opts) do
    with {:ok, %{jobs: jobs}} <- read_ci_log(target, [whole: true, failed_tests: true], opts),
         do: {:ok, jobs |> Enum.flat_map(&job_test_names/1) |> Enum.uniq()}
  end

  defp job_test_names(job) do
    case Map.get(job, :failed_tests, []) do
      [] -> failed_tests(job.log)
      tests -> Enum.map(tests, & &1.name)
    end
  end

  @doc """
  The whole failed log of `target` (`SymphonyElixir.GitHub.CiLog.target/0`), its jobs' failed steps in
  order. `opts` are `read/3`'s, and `:attempt` names a run's.
  """
  @spec text(CiLog.target(), keyword()) :: {:ok, String.t()} | {:error, term()}
  def text(target, opts) do
    with {:ok, %{jobs: jobs}} <- read_ci_log(target, [whole: true], opts), do: {:ok, Enum.map_join(jobs, "\n", & &1.log)}
  end

  defp read_ci_log(target, read_opts, opts) do
    {repo, opts} = Keyword.pop(opts, :repo)
    {github, opts} = Keyword.pop(opts, :github)
    read = if github, do: &github.read_ci_log/3, else: &CiLog.read/3
    read.(repo || "", target, [failed_only: true, annotations: false] ++ read_opts ++ opts)
  end

  defp excerpt([job], [_job_id]), do: job_excerpt(job)

  defp excerpt(jobs, job_ids) do
    shown = Enum.map(jobs, &"Job #{&1.name} (job_id #{&1.job_id}) failed log:\n#{job_excerpt(&1)}")

    case job_ids -- Enum.map(jobs, & &1.job_id) do
      [] -> shown
      more -> shown ++ ["#{length(more)} more failed jobs are not quoted here: job_id #{Enum.join(more, ", ")}."]
    end
    |> Enum.join("\n\n")
  end

  # What the log is, when it is not the failed steps' own lines, or why there is none, then the log.
  defp job_excerpt(job), do: [job.notice, job.log] |> Enum.reject(&(&1 in [nil, ""])) |> Enum.join("\n\n")

  defp first_error(jobs), do: Enum.find_value(jobs, &error_line(&1.log)) || Enum.find_value(jobs, "", &first_line(&1.log))

  @doc "The tests a job's `log` reports failed, once each in order: ExUnit's `1) test … (Module)` headers, XCTest's failed test cases and pytest's `FAILED` lines."
  @spec failed_tests(String.t()) :: [String.t()]
  def failed_tests(log) when is_binary(log) do
    log
    |> lines()
    |> Enum.flat_map(fn line -> Enum.find_value(@failed_test, [], &Regex.run(&1, line, capture: :all_but_first)) end)
    |> Enum.uniq()
  end

  @doc """
  The first line of `log` that reads like an error, trimmed and without its timestamp; nil when none does. The line of
  a test that passed is none, whatever its name says.
  """
  @spec error_line(String.t()) :: String.t() | nil
  def error_line(log) when is_binary(log), do: log |> lines() |> Enum.find(&(String.match?(&1, @error_line) and not String.starts_with?(&1, @passed_test_starts)))

  defp first_line(log), do: log |> lines() |> List.first()

  defp lines(log), do: log |> StepLog.lines() |> Enum.map(&(&1 |> StepLog.plain() |> String.trim())) |> Enum.reject(&(&1 == ""))
end
