defmodule SymphonyElixir.PrWatch.Fetch do
  @moduledoc """
  The PR and CI watcher's GitHub read, and the facts it builds from it.

  `read/2` reads one pull request in one GraphQL query: its state, draft flag, base and the
  repository's default branch, head and whether its branch still exists, mergeability, merge state,
  auto-merge request, size, review decision and the head's check rollup. An open PR whose branch was deleted reads as
  closed. Its base is compared with the repo's `base_branch` when the caller names one, else with
  the repository's default branch. Run through `gh api --include`, so the response's
  `X-RateLimit-Remaining` and `X-RateLimit-Reset` headers come back with it. Four more reads happen
  only when needed: the head's workflow runs, for a head waiting on GitHub Actions checks with none
  failed or with a failed check in a run that reads as still going, since a check GitHub left
  unfinished in a run that ended counts as finished (`PullRequest.close_stale_checks/2`); the checks the base branch requires, for a head with no
  failed check or whose only failures are cancellations, beside a failed check only a person clears
  or not (unless the caller already knows them;
  `SymphonyElixir.PrWatch.Repo` keeps them 10 minutes per base); for a head with no check at all,
  whether the base branch has workflow files (kept the same way): without them the head has no CI
  (`ci: :none`, D2), with them it waits for its first check (`awaiting_checks`); and, for a red
  head that is neither cancelled nor only a person's to clear, the base branch's latest workflow
  runs, to tell a check that is also red on the base: the job of the same name failed in its
  workflow's latest finished run there and, when the head's failed log names failing tests, every one
  of them failed in the base's job too (`base_red` names the base run, its commit and whether the
  tests or only the names were compared). A failed check whose workflow run is still going reads
  `red_kind: :run_in_progress`, with its `base_red` too: a job that ended has its log while the rest of its run goes on. A read GitHub's rate limit refused is
  `{:error, {:rate_limited, reset_at}}`.

  A check that failed for Symphony's own runner is not a failed check of the PR
  (`SymphonyElixir.PrWatch.RunnerFailures`): one that is run again reads as still to report, and a
  head whose only failures are ones that are not reads `red_kind: :runner_failure`. `runner_failure`
  names the checks and says why.

  `failure/3` reads the red head's failure the same-failure streak compares: its failed check and the
  first line of its failed log, once per head and set of failed jobs.

  `facts/2` turns a read and what Symphony knows of the ticket into
  `SymphonyElixir.PrDecision.Facts`. It is pure. The counts of fix runs, the rerun flag and the
  merge wait come from the ticket, as `SymphonyElixir.PrWatch.Attempts` keeps them, and so do the
  review comments still to address, which the PR review poller reads
  (`SymphonyElixir.PrReviewPoller`). The read also carries what acting on the PR needs (its node
  id, title and body, the failed checks' runs), for `SymphonyElixir.PrDecision.Apply`. Nothing here
  writes to GitHub.
  """

  require Logger

  alias SymphonyElixir.{CiPoller, PrDecision.Facts, PrWatch}
  alias SymphonyElixir.GitHub.{FailedJobs, FailedLog, PullRequest}
  alias SymphonyElixir.PrWatch.{RunnerFailures, Snapshot}

  @base_runs_limit 30
  @log_lines 20

  @query """
  query($owner: String!, $name: String!, $number: Int!) {
    repository(owner: $owner, name: $name) {
      defaultBranchRef { name }
      pullRequest(number: $number) {
        id number url title body state isDraft merged baseRefName baseRefOid headRefName headRefOid mergeable mergeStateStatus
        changedFiles additions deletions reviewDecision
        headRef { name }
        autoMergeRequest { enabledAt }
        commits(last: 1) {
          nodes {
            commit {
              statusCheckRollup {
                contexts(first: 100) {
                  nodes {
                    __typename
                    ... on CheckRun {
                      name status conclusion detailsUrl startedAt completedAt
                      checkSuite { workflowRun { workflow { name } } }
                    }
                    ... on StatusContext { context state targetUrl createdAt }
                  }
                }
              }
            }
          }
        }
      }
    }
  }
  """

  @typedoc "What GitHub said of its rate limit on the read: requests left of the window's limit, and when it resets."
  @type rate_limit :: %{
          remaining: non_neg_integer() | nil,
          limit: non_neg_integer() | nil,
          reset_at: DateTime.t() | nil
        }

  @typedoc """
  One pull request as the watcher reads it, normalised. `failure/3` adds the red head's failure, and
  the failed log when it read it. `pull_request` is what the ticket read serves of it
  (`SymphonyElixir.PrWatch.Snapshot`), nil for a PR GitHub no longer has.
  """
  @type read :: %{
          optional(:failure) => Facts.failure() | nil,
          optional(:protected_paths) => [String.t()],
          optional(:failed_log) => FailedLog.log(),
          optional(:flake) => :known,
          optional(:known_flake) => SymphonyElixir.FailingTests.known_flake(),
          optional(:flake_among_tests) => boolean(),
          pr_url: String.t(),
          pr_number: pos_integer() | nil,
          pr: :open | :draft | :closed | :merged | :missing,
          base: :ok | :changed,
          base_ref: String.t() | nil,
          base_branch: String.t() | nil,
          head_sha: String.t() | nil,
          auto_merge: :off | :armed,
          mergeable: :clean | :behind | :dirty | :unstable | :blocked | :unknown,
          ci: :pending | :green | :none | :red | :required_missing,
          no_ci: :not_configured | :not_reported,
          awaiting_checks: boolean(),
          missing_checks: [String.t()],
          running_checks: [String.t()],
          stale_checks: [stale_check()],
          red_kind: :failure | :cancelled | :human_only | :also_red_on_base | :run_in_progress | :runner_failure,
          runner_failure: Facts.runner_failure() | nil,
          not_rerun_jobs: [RunnerFailures.failed_job()],
          past_human_only: :green | :pending | nil,
          past_cancelled: :green | :pending | :required_missing | nil,
          base_red: Facts.base_red() | nil,
          failing_check: String.t() | nil,
          failed_checks: [check()],
          failure_causes: [String.t() | nil],
          passed_checks: [String.t()],
          check_names: [String.t()],
          run_ids: [String.t()],
          pr_node_id: String.t() | nil,
          pr_title: String.t() | nil,
          pr_description: String.t() | nil,
          head_ref: String.t() | nil,
          base_sha: String.t() | nil,
          rate_limit: rate_limit(),
          required: {String.t(), [String.t()]} | nil,
          workflows: {String.t(), boolean()} | nil,
          comparisons: %{comparison_key() => Facts.base_basis() | :different},
          pull_request: Snapshot.t() | nil
        }

  @typedoc "A check GitHub still reads as running though it finished, and since when it finished, when GitHub says."
  @type stale_check :: %{name: String.t() | nil, since: DateTime.t() | nil}

  @typedoc "A comparison of failed logs: the head check's job (its details URL) and the base job's id."
  @type comparison_key :: {String.t() | nil, String.t() | nil}

  @typedoc """
  A failed check of the head: its name, the workflow run and job it belongs to (a rerun's attempt
  gives its jobs new ids) and how it ended.
  """
  @type check :: %{
          name: String.t() | nil,
          run_id: String.t() | nil,
          job_id: pos_integer() | nil,
          workflow_name: String.t() | nil,
          conclusion: String.t() | nil
        }

  @typedoc """
  What Symphony knows of the ticket, beside its PR: its phase, holds and run, the landing order's
  `ahead` and the open PRs `competing` with it (`SymphonyElixir.PrWatch.Competitors`, `[]` when
  absent), whether review comments wait to be addressed (`review_comments`, `:none` when absent),
  whether Code Review approved the head (`review`, `:pending` when absent),
  and the counts `SymphonyElixir.PrWatch.Attempts` keeps (`red_attempts`,
  `conflict_attempts`, `rerun_done`, `fix_failures`, `landing_timed_out`), which keep their
  defaults when absent.
  """
  @type ticket :: %{
          required(:phase) => Facts.phase(),
          required(:origin) => Facts.phase() | nil,
          required(:hold) => :none | :question | :blocked,
          required(:run) => :none | :active,
          required(:max_red_attempts) => pos_integer(),
          required(:ahead) => [Facts.competitor()],
          optional(atom()) => term()
        }

  @doc """
  Reads the pull request at `pr_url` (see the moduledoc). `opts`: `:required_checks`, the checks
  already known per base branch (`%{base => names}`): a base not in it is read, and the read carries
  them as `required: {base, names}` for the caller to keep; `:base_workflows`, whether each base
  branch has workflow files (`%{base => boolean}`), read and carried as `workflows: {base, boolean}`
  the same way; `:base_comparisons`, the comparisons of a red head's failed logs with the base's
  already made (`%{comparison_key => basis}`), not read again, while the ones made now are carried as
  `comparisons`; `:now`, when the read is made; `:base_branch`, the branch the repo's PRs merge into (else the repository's default
  branch); `:gh_runner` and `:cwd`, passed to `gh`.
  """
  @spec read(String.t(), keyword()) :: {:ok, read()} | {:error, term()}
  def read(pr_url, opts) when is_binary(pr_url) and is_list(opts) do
    with {:ok, %{host: host, owner: owner, repo: repo, number: number}} <- parse(pr_url, opts),
         {:ok, rate_limit, body} <- query(host, owner, repo, number, opts),
         {:ok, repository} <- repository(body, rate_limit) do
      case repository["pullRequest"] do
        %{} = pull -> {:ok, normalize(pr_url, pull, repository, rate_limit, {host, owner, repo}, opts)}
        _missing -> {:ok, missing(pr_url, number, rate_limit)}
      end
    end
  end

  @doc """
  The facts `SymphonyElixir.PrDecision.decide/1` reads, from what Symphony knows of the ticket and
  the read of its PR (nil when the ticket has none).
  """
  @spec facts(ticket(), read() | nil) :: Facts.t()
  def facts(ticket, read) do
    pr_facts =
      case read do
        nil ->
          %{pr: :missing}

        read ->
          Map.take(read, [
            :pr,
            :pr_number,
            :base,
            :base_ref,
            :auto_merge,
            :ci,
            :no_ci,
            :missing_checks,
            :running_checks,
            :red_kind,
            :runner_failure,
            :base_red,
            :failing_check,
            :set_aside,
            :mergeable,
            :flake,
            :known_flake
          ])
      end

    ticket
    |> Map.take([:phase, :hold, :run, :max_red_attempts, :ahead, :competing, :review_comments, :review, :merge_guard, :conductor_turn | PrWatch.Attempts.fact_keys()])
    |> Map.put(:origin, if(ticket.phase == :ci_fix, do: ticket.origin))
    |> Map.merge(pr_facts)
    |> Facts.new()
  end

  @doc """
  Whether `reason` (a failed `gh` read) is GitHub's rate limit: `{:rate_limited, reset_at}` with the
  reset time its headers gave, else nil.
  """
  @spec rate_limited(term()) :: {:rate_limited, DateTime.t() | nil} | nil
  def rate_limited({:rate_limited, _reset_at} = limited), do: limited

  def rate_limited({:gh_failed, _args, _status, output}) when is_binary(output) do
    {headers, _body} = split_response(output)

    if output =~ ~r/API rate limit exceeded|secondary rate limit/i or Map.get(headers, "x-ratelimit-remaining") == "0",
      do: {:rate_limited, rate_limit(headers).reset_at}
  end

  def rate_limited(_reason), do: nil

  defp parse(pr_url, opts) do
    case PullRequest.parse_url(pr_url, opts) do
      {:ok, parts} -> {:ok, parts}
      :error -> {:error, :invalid_pr_url}
    end
  end

  defp query(host, owner, repo, number, opts) do
    args = api_args(host) ++ ["-f", "query=#{@query}", "-f", "owner=#{owner}", "-f", "name=#{repo}", "-F", "number=#{number}"]

    case PullRequest.run_gh(args, opts) do
      {:ok, output} ->
        {headers, body} = split_response(output)
        {:ok, rate_limit(headers), body}

      {:error, reason} ->
        case rate_limited(reason) do
          nil -> failed_response(reason)
          limited -> {:error, limited}
        end
    end
  end

  # `gh api graphql` exits non-zero when the response carries GraphQL errors, and appends its own
  # `gh:` line to the output; the body still says what went wrong (a PR that doesn't exist, say).
  defp failed_response({:gh_failed, _args, _status, output} = reason) when is_binary(output) do
    {headers, body} = split_response(output)
    body = String.replace(body, ~r/\n?gh: [^\n]*\s*\z/, "")

    case Jason.decode(body) do
      {:ok, %{"errors" => [_ | _]}} -> {:ok, rate_limit(headers), body}
      _other -> {:error, reason}
    end
  end

  defp failed_response(reason), do: {:error, reason}

  defp api_args("github.com"), do: ["api", "--include", "graphql"]
  defp api_args(host), do: ["api", "--include", "--hostname", host, "graphql"]

  defp repository(body, rate_limit) do
    case Jason.decode(body) do
      {:ok, %{"errors" => [_ | _] = errors} = response} ->
        cond do
          Enum.any?(errors, &(error_type(&1) == "RATE_LIMITED")) -> {:error, {:rate_limited, rate_limit.reset_at}}
          Enum.all?(errors, &(error_type(&1) == "NOT_FOUND")) and is_map(get_in(response, ["data", "repository"])) -> {:ok, response["data"]["repository"]}
          true -> {:error, {:graphql_errors, Enum.map(errors, &error_message/1)}}
        end

      {:ok, %{"data" => %{"repository" => %{} = repository}}} ->
        {:ok, repository}

      {:ok, _other} ->
        {:error, :invalid_pr_payload}

      {:error, %Jason.DecodeError{} = error} ->
        {:error, {:invalid_pr_payload, Exception.message(error)}}
    end
  end

  defp error_type(%{"type" => type}), do: type
  defp error_type(_error), do: nil

  defp error_message(%{"message" => message}) when is_binary(message), do: message
  defp error_message(error), do: inspect(error)

  # `gh api --include` prints the status line and headers, a blank line, then the body.
  defp split_response(output) do
    case String.split(output, ~r/\r?\n\r?\n/, parts: 2) do
      [head, body] -> if String.starts_with?(head, "HTTP/"), do: {headers(head), body}, else: {%{}, output}
      [_only] -> {%{}, output}
    end
  end

  defp headers(head) do
    for line <- String.split(head, ~r/\r?\n/), [name, value] <- [String.split(line, ":", parts: 2)], into: %{} do
      {name |> String.trim() |> String.downcase(), String.trim(value)}
    end
  end

  defp rate_limit(headers) do
    %{
      remaining: integer(headers["x-ratelimit-remaining"]),
      limit: integer(headers["x-ratelimit-limit"]),
      reset_at: reset_at(integer(headers["x-ratelimit-reset"]))
    }
  end

  defp integer(value) when is_binary(value) do
    case Integer.parse(value) do
      {integer, ""} when integer >= 0 -> integer
      _other -> nil
    end
  end

  defp integer(_value), do: nil

  defp reset_at(seconds) when is_integer(seconds), do: DateTime.from_unix!(seconds)
  defp reset_at(nil), do: nil

  defp missing(pr_url, number, rate_limit) do
    %{
      pr_url: pr_url,
      pr_number: number,
      pr: :missing,
      base: :ok,
      base_ref: nil,
      base_branch: nil,
      head_sha: nil,
      auto_merge: :off,
      mergeable: :unknown,
      ci: :pending,
      no_ci: :not_configured,
      awaiting_checks: false,
      missing_checks: [],
      running_checks: [],
      stale_checks: [],
      red_kind: :failure,
      runner_failure: nil,
      not_rerun_jobs: [],
      past_human_only: nil,
      past_cancelled: nil,
      base_red: nil,
      failing_check: nil,
      failed_checks: [],
      failure_causes: [],
      passed_checks: [],
      check_names: [],
      run_ids: [],
      pr_node_id: nil,
      pr_title: nil,
      pr_description: nil,
      head_ref: nil,
      base_sha: nil,
      rate_limit: rate_limit,
      required: nil,
      workflows: nil,
      comparisons: %{},
      pull_request: nil
    }
  end

  defp normalize(pr_url, pull, repository, rate_limit, repo, opts) do
    base_ref = pull["baseRefName"]
    base_branch = Keyword.get(opts, :base_branch) || get_in(repository, ["defaultBranchRef", "name"])
    head_sha = pull["headRefOid"]
    checks = pr_url |> checks(head_sha, pull, opts) |> RunnerFailures.settle(gh_repo(repo), head_sha, opts)
    {known, required} = required(pr_url, base_ref, checks, opts)
    names = known || []
    {workflows?, workflows} = workflows(pr_url, base_ref, checks, names, opts)
    ci = ci(checks, names, workflows?)
    {runner_failed, failing} = checks |> Enum.filter(&(PullRequest.check_result(&1) == :failed)) |> Enum.split_with(&is_map_key(&1, :runner_failure))
    in_progress? = PullRequest.failed_run_in_progress?(checks)
    failed = {failing, runner_failed != []}
    {red_kind, base_red, comparisons} = red(elem(ci, 0), failed, in_progress?, known, base_ref, repo, opts)
    runner_failure = RunnerFailures.describe(checks, if(red_kind == :runner_failure, do: :not_rerun, else: :awaited))
    known_required = known_required(known, base_ref, checks, opts)

    read = %{
      pr_url: pr_url,
      pr_number: pull["number"],
      pr: pr_state(pull),
      base: base(base_ref, base_branch),
      base_ref: base_ref,
      base_branch: base_branch,
      head_sha: head_sha,
      auto_merge: if(is_map(pull["autoMergeRequest"]), do: :armed, else: :off),
      mergeable: mergeable(pull["mergeable"], pull["mergeStateStatus"]),
      ci: elem(ci, 0),
      no_ci: :not_configured,
      awaiting_checks: checks == [] and elem(ci, 0) == :pending,
      missing_checks: elem(ci, 1),
      running_checks: for(check <- checks, PullRequest.check_result(check) == :pending, uniq: true, do: check.name),
      stale_checks: for(%{stale: true} = check <- checks, do: %{name: check.name, since: check.stale_since}),
      red_kind: red_kind,
      runner_failure: runner_failure,
      not_rerun_jobs: RunnerFailures.list_not_rerun(checks),
      past_human_only: past_human_only(red_kind, checks),
      past_cancelled: past_cancelled(red_kind, checks, known),
      base_red: base_red,
      failing_check: if(red_kind == :runner_failure, do: hd(runner_failure.checks), else: failing_check(red_kind, failing, known_required)),
      failed_checks: Enum.map(failing, &Map.take(&1, [:name, :run_id, :job_id, :workflow_name, :conclusion])),
      failure_causes: failure_causes(failing),
      passed_checks: passed_checks(checks),
      check_names: checks |> Enum.map(& &1.name) |> Enum.uniq(),
      run_ids: run_ids(checks),
      pr_node_id: pull["id"],
      pr_title: pull["title"],
      pr_description: pull["body"],
      head_ref: pull["headRefName"],
      base_sha: pull["baseRefOid"],
      rate_limit: rate_limit,
      required: required,
      workflows: workflows,
      comparisons: comparisons
    }

    Map.put(read, :pull_request, Snapshot.build(read, pull, checks, known_required))
  end

  # The job ids of the failed checks that caused the red: not one a person clears or GitHub cancelled, nor a job that
  # waited for another failed one, as a gate that sums up the others does. A check that is no GitHub job has a nil id.
  defp failure_causes(failing) do
    failing |> Enum.reject(&(CiPoller.human_only_check?(&1) or cancelled?(&1))) |> FailedJobs.causes() |> Enum.map(&(&1.job_id && to_string(&1.job_id)))
  end

  # The checks that ran and passed on the head: a skipped one says nothing of what it tests.
  defp passed_checks(checks) do
    for {name, named} <- Enum.group_by(checks, & &1.name), Enum.all?(named, &(PullRequest.check_result(&1) == :passed and &1.conclusion == "SUCCESS")), do: name
  end

  # The base's required checks as far as the watcher knows them, for the ticket read: a head they
  # don't matter for wasn't read for them, so what the watcher keeps of the base says, nil when it
  # keeps nothing.
  defp known_required(known, base_ref, checks, opts) do
    if required_matters?(checks), do: known, else: Map.get(Keyword.get(opts, :required_checks, %{}), base_ref)
  end

  defp pr_state(%{"merged" => true}), do: :merged
  defp pr_state(%{"state" => "MERGED"}), do: :merged
  defp pr_state(%{"state" => "CLOSED"}), do: :closed
  # Deleting an open PR's branch leaves nothing to merge: it reads as closed.
  defp pr_state(%{"state" => "OPEN", "headRef" => nil}), do: :closed
  defp pr_state(%{"isDraft" => true}), do: :draft
  defp pr_state(_pull), do: :open

  defp base(base_ref, default) when is_binary(base_ref) and is_binary(default) and base_ref != default, do: :changed
  defp base(_base_ref, _default), do: :ok

  defp mergeable("CONFLICTING", _merge_state), do: :dirty
  defp mergeable(_mergeable, "DIRTY"), do: :dirty
  defp mergeable(_mergeable, "BEHIND"), do: :behind
  defp mergeable(_mergeable, state) when state in ["CLEAN", "HAS_HOOKS"], do: :clean
  defp mergeable(_mergeable, "UNSTABLE"), do: :unstable
  defp mergeable(_mergeable, state) when state in ["BLOCKED", "DRAFT"], do: :blocked
  defp mergeable(_mergeable, _state), do: :unknown

  # The rollup's nodes, in the shape `gh pr view --json statusCheckRollup` gives, normalised, without
  # the checks of superseded runs and with the checks GitHub left open in a run that passed closed.
  defp checks(pr_url, head_sha, pull, opts) do
    rollup =
      for node <- List.wrap(get_in(pull, ["commits", "nodes"])),
          context <- List.wrap(get_in(node, ["commit", "statusCheckRollup", "contexts", "nodes"])),
          is_map(context),
          do: Map.put(context, "workflowName", get_in(context, ["checkSuite", "workflowRun", "workflow", "name"]))

    %{pr_url: pr_url, commit_sha: head_sha, checks: PullRequest.normalize_checks(rollup)}
    |> PullRequest.drop_superseded()
    |> PullRequest.close_stale_checks(opts)
    |> Map.fetch!(:checks)
  end

  # The required checks matter once nothing failed: a head is green when they passed, whatever else
  # still runs, and a required check that never reported is what keeps it from green once nothing
  # runs. They matter too when the only failures are cancellations: a cancelled check the base
  # doesn't require is set aside once its reruns are spent (`past_cancelled`), and beside a failed
  # check only a person clears it is set aside at once.
  # `{names, read}`: `read` is `{base, names}` when they were read now rather than known; `names` is
  # nil when they couldn't be read.
  defp required(pr_url, base_ref, checks, opts) when is_binary(base_ref) do
    known = Keyword.get(opts, :required_checks, %{})

    cond do
      not required_matters?(checks) -> {[], nil}
      Map.has_key?(known, base_ref) -> {Map.fetch!(known, base_ref), nil}
      true -> read_required(pr_url, base_ref, opts)
    end
  end

  defp required(_pr_url, _base_ref, _checks, _opts), do: {[], nil}

  defp read_required(pr_url, base_ref, opts) do
    case PullRequest.required_checks(pr_url, base_ref, opts) do
      {:ok, names} ->
        {names, {base_ref, names}}

      {:error, reason} ->
        Logger.warning("PR watch could not read the checks #{base_ref} requires pr_url=#{pr_url} reason=#{inspect(reason)}")
        {nil, nil}
    end
  end

  defp required_matters?(checks) do
    failed = Enum.filter(checks, &(PullRequest.check_result(&1) == :failed))

    case failed do
      [] -> true
      failed -> Enum.any?(failed, &cancelled?/1) and Enum.all?(failed, &(cancelled?(&1) or CiPoller.human_only_check?(&1)))
    end
  end

  defp cancelled?(check), do: check.conclusion == "CANCELLED"

  # A head with no check at all and nothing required: whether the base has workflow files tells no
  # CI from CI that hasn't started yet. `{workflows?, read}`, as `required/4`. A base that can't be
  # read counts as having workflows, so the head waits rather than skipping CI it has.
  defp workflows(pr_url, base_ref, [], [], opts) when is_binary(base_ref) do
    case Map.fetch(Keyword.get(opts, :base_workflows, %{}), base_ref) do
      {:ok, workflows?} -> {workflows?, nil}
      :error -> read_workflows(pr_url, base_ref, opts)
    end
  end

  defp workflows(_pr_url, _base_ref, _checks, _required, _opts), do: {true, nil}

  defp read_workflows(pr_url, base_ref, opts) do
    case PullRequest.workflow_files?(pr_url, base_ref, opts) do
      {:ok, workflows?} ->
        {workflows?, {base_ref, workflows?}}

      {:error, reason} ->
        Logger.warning("PR watch could not read the workflows of #{base_ref} pr_url=#{pr_url} reason=#{inspect(reason)}")
        {true, nil}
    end
  end

  defp ci(checks, required, workflows?) do
    results = Enum.map(checks, &PullRequest.check_result/1)
    missing = required -- Enum.map(checks, & &1.name)

    cond do
      :failed in results -> {:red, []}
      :pending in results -> if(required_passed?(checks, required), do: {:green, []}, else: {:pending, []})
      missing != [] -> {:required_missing, missing}
      checks == [] and workflows? -> {:pending, []}
      checks == [] -> {:none, []}
      true -> {:green, []}
    end
  end

  # Every check the base requires reported and passed: what still runs doesn't hold the head.
  defp required_passed?(_checks, []), do: false

  defp required_passed?(checks, required) do
    Enum.all?(required, fn name ->
      named = Enum.filter(checks, &(&1.name == name))
      named != [] and Enum.all?(named, &(PullRequest.check_result(&1) == :passed))
    end)
  end

  defp run_ids(checks), do: checks |> Enum.map(&Map.get(&1, :run_id)) |> Enum.filter(&(is_binary(&1) and &1 != "")) |> Enum.uniq()

  @doc """
  The read with the red head's failure (`failure`): the check it is named by (`failing_check`, never
  one only a person clears) and the first error line of the failed log, read by the job ids of the
  failed checks other than those (`SymphonyElixir.GitHub.FailedLog`), the signature the same-failure streak
  compares, for a red head that is a plain failure, or whose failed check's workflow run is still going and that is not red on the
  base too. `known` is the failure already read for a head:
  when it is this head's and of the same failed jobs, the log isn't read again. A log read now is carried too (`failed_log`),
  so a CI Fix sent on this read doesn't read it a second time. The failure names the tests that failed (`tests`)
  when every job that caused the red names its own (`SymphonyElixir.GitHub.FailedTests`): what else failed there would not be one of
  them. Any other read, or a log that can't be read, has no failure. `opts`: `:line_limit` (the excerpt's lines), `:base_red` (read
  the failure of a head red on the base too), `:github` and `:gh_runner`.
  """
  @spec failure(read(), Facts.failure() | nil, keyword()) :: read()
  def failure(%{head_sha: head} = read, known, opts) when is_binary(head) do
    cond do
      not failure_to_read?(read, opts) -> Map.put(read, :failure, nil)
      match?(%{head_sha: ^head}, known) and Map.get(known, :job_ids, job_ids(read)) == job_ids(read) -> Map.put(read, :failure, known)
      true -> read_failure(read, head, opts)
    end
  end

  def failure(read, _known, _opts), do: Map.put(read, :failure, nil)

  defp failure_to_read?(%{ci: :red, red_kind: :failure}, _opts), do: true
  defp failure_to_read?(%{ci: :red, red_kind: :run_in_progress, base_red: nil}, _opts), do: true
  defp failure_to_read?(%{ci: :red, red_kind: :also_red_on_base}, opts), do: Keyword.get(opts, :base_red, false)
  defp failure_to_read?(_read, _opts), do: false

  defp job_ids(read), do: read |> Map.get(:failed_checks, []) |> failures() |> Enum.reject(&CiPoller.human_only_check?/1) |> FailedLog.job_ids()

  defp read_failure(read, head, opts) do
    job_ids = job_ids(read)
    log_opts = [failed_tests: true] ++ Keyword.take(opts, [:github, :gh_runner]) ++ repo_opts(read.pr_url, opts)

    case FailedLog.read(job_ids, Keyword.get(opts, :line_limit, @log_lines), log_opts) do
      {:ok, log} ->
        read
        |> Map.put(:failure, Map.merge(%{check: read.failing_check || "a check", error: log.error, head_sha: head, job_ids: job_ids}, named_tests(log, read)))
        |> Map.put(:failed_log, log)

      {:error, reason} ->
        Logger.warning("PR watch could not read the failed log of #{head} pr_url=#{read.pr_url} reason=#{inspect(reason)}")
        Map.put(read, :failure, nil)
    end
  end

  # The tests that failed, each with its job; nothing when a cause of the red names none.
  defp named_tests(log, read) do
    jobs = Map.get(log, :jobs, [])
    named = for %{job_id: id, failed_tests: [_ | _]} <- jobs, do: id
    causes = Map.get(read, :failure_causes, [])

    if causes != [] and Enum.all?(causes, &(&1 in named)),
      do: %{tests: for(%{name: job, failed_tests: tests} <- jobs, test <- tests, uniq: true, do: %{name: test.name, file: test.file, job: job})},
      else: %{}
  end

  @doc """
  The failed checks that failed rather than being cancelled, or all of them when every one was
  cancelled: what a red head's failure is read from, so a cancellation beside a real failure is
  never taken for it.
  """
  @spec failures([check()]) :: [check()]
  def failures(checks) do
    case Enum.reject(checks, &(Map.get(&1, :conclusion) == "CANCELLED")) do
      [] -> checks
      failed -> failed
    end
  end

  @doc """
  The `repo:` option `gh run` needs for the repository of `pr_url` when it doesn't run in a clone of
  it (`owner/repo`, or `host/owner/repo` on GitHub Enterprise); none for a URL that isn't a PR's.
  """
  @spec repo_opts(String.t() | nil, keyword()) :: keyword()
  def repo_opts(pr_url, opts \\ []) do
    case PullRequest.parse_url(pr_url, opts) do
      {:ok, %{host: "github.com", owner: owner, repo: repo}} -> [repo: "#{owner}/#{repo}"]
      {:ok, %{host: host, owner: owner, repo: repo}} -> [repo: "#{host}/#{owner}/#{repo}"]
      :error -> []
    end
  end

  # The kind of a red head, what it was compared with on the base when it is red there too, and the
  # comparisons of failed logs read now: `{red_kind, base_red, comparisons}`. A head whose only real
  # failure is a check a person must clear is `:human_only` beside cancellations the base doesn't
  # require, which are set aside; beside a cancelled check the base requires, or when the required
  # checks couldn't be read, it is `:cancelled`, so R19 reruns the cancellation. Never `:failure`.
  # A real failure in a workflow run that is still going is `:run_in_progress`: GitHub refuses its
  # rerun, and its other jobs may still fail. The jobs that failed have their logs, so it is compared
  # with the base too. A failed check of a run still going holds a real failure of a run that ended
  # too, since the rerun takes them all.
  # With no real failure beside them, checks that failed for Symphony's runner and are not run again
  # (`runner_failed?`) are what holds the head: `:runner_failure`.
  defp red(:red, {failing, runner_failed?}, in_progress?, known, base_ref, repo, opts) do
    real_failure? = not Enum.all?(failures(failing), &(CiPoller.human_only_check?(&1) or cancelled?(&1)))

    if runner_failed? and not real_failure?,
      do: {:runner_failure, nil, %{}},
      else: red_for_code(failing, real_failure?, in_progress?, known, base_ref, repo, opts)
  end

  defp red(_ci, _failed, _in_progress?, _known, _base_ref, _repo, _opts), do: {:failure, nil, %{}}

  defp red_for_code(failing, real_failure?, in_progress?, known, base_ref, repo, opts) do
    cond do
      Enum.all?(failing, &CiPoller.human_only_check?/1) -> {:human_only, nil, %{}}
      Enum.all?(failing, &cancelled?/1) -> {:cancelled, nil, %{}}
      real_failure? and in_progress? -> failing |> red_on_base(base_ref, repo, opts) |> put_elem(0, :run_in_progress)
      real_failure? -> red_on_base(failing, base_ref, repo, opts)
      Enum.all?(failing, &(CiPoller.human_only_check?(&1) or not required?(&1, known))) -> {:human_only, nil, %{}}
      true -> {:cancelled, nil, %{}}
    end
  end

  defp required?(check, known), do: not is_list(known) or check.name in known

  # The check a red head is named by: a cancelled one for a `:cancelled` head (beside a check a
  # person must clear, the cancellation is what R19 reruns), the check a person must clear for a
  # `:human_only` head (R18 names it), else the failure CI Fix repairs and the red backstop counts:
  # never a check a person must clear (`protected-paths-check`, red by design on a PR a person allowed to
  # change protected files), a real failure before a cancellation, and a check the base branch
  # requires before one it doesn't, as far as the watcher knows the base's required checks.
  defp failing_check(:cancelled, failing, _known), do: failing |> Enum.sort_by(&(not cancelled?(&1))) |> Enum.map(& &1.name) |> List.first()
  defp failing_check(:human_only, failing, _known), do: failing |> Enum.sort_by(&cancelled?/1) |> Enum.map(& &1.name) |> List.first()

  defp failing_check(_red_kind, failing, known) do
    failing
    |> Enum.sort_by(&{CiPoller.human_only_check?(&1), cancelled?(&1), not listed?(&1, known)})
    |> Enum.map(& &1.name)
    |> List.first()
  end

  defp listed?(check, known), do: is_list(known) and check.name in known

  # What a head red only on checks a person must clear reads as outside `Merging`: what its other
  # checks say, `:pending` while one runs or none has reported yet, else `:green`. A cancelled check
  # beside them is one the base doesn't require (`red/7`), set aside.
  defp past_human_only(:human_only, checks) do
    checks |> Enum.reject(&(CiPoller.human_only_check?(&1) or cancelled?(&1))) |> ci([], true) |> elem(0)
  end

  defp past_human_only(_red_kind, _checks), do: nil

  # What a head red only on cancelled checks the base branch doesn't require reads as once they are
  # set aside: what its other checks say, green when there are none. Nil when one of them is
  # required, or the required checks couldn't be read: that one waits on a person past its reruns.
  defp past_cancelled(:cancelled, checks, names) when is_list(names) do
    {cancelled, rest} = Enum.split_with(checks, &(PullRequest.check_result(&1) == :failed))

    cond do
      Enum.any?(cancelled, &(&1.name in names)) -> nil
      rest == [] -> :green
      true -> rest |> ci(names, true) |> elem(0)
    end
  end

  defp past_cancelled(_red_kind, _checks, _names), do: nil

  # A repository as `gh` names it.
  defp gh_repo({"github.com", owner, name}), do: "#{owner}/#{name}"
  defp gh_repo({host, owner, name}), do: "#{host}/#{owner}/#{name}"

  # Each failing check is red on the base too: the job of the same name failed in its workflow's
  # latest finished run on the base and, when the head's failed log names failing tests, failed every
  # one of them there too. A head log that names none, or a log that can't be read, leaves the
  # comparison by name only. The base red names the first check's base run and commit.
  defp red_on_base(failing, base_ref, repo, opts) when is_binary(base_ref) do
    repo = gh_repo(repo)
    opts = Keyword.put(opts, :repo, repo)

    with false <- Enum.any?(failing, &is_nil(&1.workflow_name)),
         {:ok, runs} <- PullRequest.list_branch_runs(repo, base_ref, Keyword.put(opts, :limit, @base_runs_limit)) do
      latest = runs |> Enum.filter(&(&1.status == "COMPLETED")) |> Enum.uniq_by(& &1.workflow_name) |> Map.new(&{&1.workflow_name, &1})
      {base_red, _jobs, compared} = Enum.reduce(failing, {nil, %{}, %{}}, &on_base(&1, latest, &2, opts))
      if base_red, do: {:also_red_on_base, base_red, compared}, else: {:failure, nil, compared}
    else
      _unknown -> {:failure, nil, %{}}
    end
  end

  defp red_on_base(_failing, _base_ref, _repo, _opts), do: {:failure, nil, %{}}

  # One failing check against the base, after the checks before it: `{base_red, jobs, compared}`,
  # with each base run's jobs read once (`jobs`). The base red is `false` once a check isn't red on
  # the base.
  defp on_base(_check, _latest, {false, _jobs, _compared} = acc, _opts), do: acc

  defp on_base(check, latest, {base_red, jobs, compared}, opts) do
    case Map.get(latest, check.workflow_name) do
      %{conclusion: "FAILURE", id: run_id} when is_binary(run_id) ->
        {jobs, read} = base_jobs(jobs, run_id, opts)
        {base_red, compared} = same_job(check, run_id, read, base_red, compared, opts)
        {base_red, jobs, compared}

      _green_or_none ->
        {false, jobs, compared}
    end
  end

  defp same_job(check, run_id, {:ok, %{head_sha: sha, jobs: jobs}}, base_red, compared, opts) do
    case Enum.find(jobs, &(&1.name == check.name and &1.conclusion == "FAILURE")) do
      nil ->
        {false, compared}

      job ->
        {basis, compared} = basis(check, job, compared, opts)
        {with_basis(base_red, basis, %{check: check.name, sha: sha, run_id: run_id}), compared}
    end
  end

  defp same_job(_check, _run_id, {:error, _reason}, _base_red, compared, _opts), do: {false, compared}

  defp base_jobs(jobs, run_id, opts) do
    case Map.fetch(jobs, run_id) do
      {:ok, read} ->
        {jobs, read}

      :error ->
        read = PullRequest.run_jobs(run_id, opts)
        {Map.put(jobs, run_id, read), read}
    end
  end

  # The first check names the base red; one compared by name only makes the whole comparison so.
  defp with_basis(_base_red, :different, _compared), do: false
  defp with_basis(nil, basis, compared), do: Map.put(compared, :basis, basis)
  defp with_basis(base_red, :name, _compared), do: %{base_red | basis: :name}
  defp with_basis(base_red, :tests, _compared), do: base_red

  # Whether the head's check failed the same tests as the base's job of its name: `:tests` when the
  # base job failed every test the head's failed log names, `:different` when it didn't, `:name` when
  # the head's log names none or a log can't be read. A comparison already made for the same head
  # job and base job (`:base_comparisons`) isn't read again; one made from both logs now joins
  # `compared`, for the caller to keep.
  defp basis(check, job, compared, opts) do
    key = {check.details_url, job.id}

    case Map.fetch(Keyword.get(opts, :base_comparisons, %{}), key) do
      {:ok, basis} ->
        {basis, compared}

      :error ->
        case compare_tests(check, job, Keyword.take(opts, [:gh_runner, :cwd, :repo])) do
          {:read, basis} -> {basis, Map.put(compared, key, basis)}
          :unread -> {:name, compared}
        end
    end
  end

  defp compare_tests(check, base_job, opts) do
    with {:ok, [_ | _] = head} <- FailedLog.test_names({:job, to_string(check.job_id)}, opts),
         {:ok, base} <- FailedLog.test_names({:job, to_string(base_job.id)}, opts) do
      {:read, if(head -- base == [], do: :tests, else: :different)}
    else
      {:ok, []} -> {:read, :name}
      {:error, _reason} -> :unread
    end
  end
end
