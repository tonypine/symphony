defmodule SymphonyElixir.AgentTools.GitHub do
  @moduledoc """
  Narrow GitHub operations exposed to agent prompts.

  Repository, branch, and pull request scope are derived from the Symphony
  session context. Callers cannot pass repo, remote, head, or refspec values
  through tool arguments.
  """

  require Logger

  alias SymphonyElixir.AgentTools.{Linear, ProtectedPaths, PushCheck, SecretScanner, TicketRepo}
  alias SymphonyElixir.AgentTools.Linear.CommentRegistry
  alias SymphonyElixir.CiPoller
  alias SymphonyElixir.Config
  alias SymphonyElixir.Config.Schema
  alias SymphonyElixir.GitHub.{CiLog, CiRefusal, CiRuns, CommentMarker, PullRequest}
  alias SymphonyElixir.Handoff
  alias SymphonyElixir.Repo.Fetcher
  alias SymphonyElixir.RepoManifest
  alias SymphonyElixir.RepoManifest.MapRules
  alias SymphonyElixir.TicketJourney
  alias SymphonyElixir.TicketPullRequest
  alias SymphonyElixir.Workspace

  @merging_state "Merging"
  @manifest_path ".symphony/manifest.yml"
  @pr_view_fields "number,state,title,body,url,headRefName,baseRefName"
  @pr_head_fields "state,url,headRefOid"
  @failed_conclusions MapSet.new(["ACTION_REQUIRED", "CANCELLED", "FAILURE", "STARTUP_FAILURE", "TIMED_OUT"])
  @max_git_output_bytes 4_096
  @merge_config ["-c", "rerere.enabled=true", "-c", "rerere.autoupdate=true", "-c", "merge.conflictstyle=zdiff3"]
  # The words after which Linear's GitHub integration links the issues a PR body names.
  @linking_words Enum.join(
                   ~w(close closes closed closing fix fixes fixed fixing resolve resolves resolved resolving) ++
                     ~w(complete completes completed completing ref refs references toward towards) ++
                     ["part\\s+of", "related\\s+to", "contributes\\s+to"],
                   "|"
                 )

  @type context :: %{
          optional(:issue) => map() | nil,
          optional(:issue_id) => String.t() | nil,
          optional(:comment_registry) => CommentRegistry.t() | nil,
          optional(:command_security) => map(),
          optional(:workspace) => Path.t(),
          optional(atom()) => term()
        }

  @no_pull_request_message "No pull request for this branch yet."

  @doc """
  The pull request of the session's branch. A branch with no pull request yet is no failure: the
  answer says so (`"pull_request" => nil`), so an agent asking whether one exists reads its answer.
  """
  @spec get_pull_request(context(), keyword()) :: {:ok, map()} | {:error, term()}
  def get_pull_request(context, opts \\ []) do
    context |> view_current_pull_request(opts) |> or_no_pull_request(%{})
  end

  @doc """
  Whether the session's branch has commits on GitHub that no pull request carries, so one is still to
  be opened: none is open for it, and it is ahead of its base branch, or of the head its closed or
  merged pull request had (that one was ended on purpose with what it held). `:none_owed` with
  nothing to open one for, `{:open, url, branch}` for an open one, an error when GitHub cannot be read.
  """
  @spec owed_pull_request(context(), keyword()) ::
          {:ok, :owed | :none_owed | {:open, String.t(), String.t()}} | {:error, term()}
  def owed_pull_request(context, opts) do
    with {:ok, repo} <- origin_repo(context),
         {:ok, branch} <- current_branch(context, opts),
         {:ok, newest} <- context |> view_current_pull_request(opts, @pr_head_fields) |> or_no_pull_request(%{}) do
      case newest do
        %{"state" => "OPEN", "url" => url} -> {:ok, {:open, url, branch}}
        %{"headRefOid" => ended_head} when is_binary(ended_head) -> owed_since(ended_head, repo, branch, context, opts)
        %{"pull_request" => nil} -> owed_since(Map.get(command_security(context), :base_branch), repo, branch, context, opts)
        _unreadable -> {:error, :invalid_pull_request_payload}
      end
    end
  end

  defp owed_since(nil, _repo, _branch, _context, _opts), do: {:error, :missing_base_branch}

  defp owed_since(ref, repo, branch, context, opts) do
    with {:ok, compare} <- PullRequest.compare_to_branch(repo, URI.encode(ref, &URI.char_unreserved?/1), branch, github_opts(context, opts)),
         do: {:ok, if(compare.total_commits > 0, do: :owed, else: :none_owed)}
  end

  # A branch with no pull request yet answers `none`, with `"pull_request" => nil`, instead of failing.
  defp or_no_pull_request({:error, reason} = error, none) do
    if CiRefusal.no_pull_request?(reason), do: {:ok, Map.merge(%{"pull_request" => nil, "message" => @no_pull_request_message}, none)}, else: error
  end

  defp or_no_pull_request(result, _none), do: result

  # Reads the branch's pull request at its URL with `read`; a branch with none yet answers `none`.
  defp read_pull_request(context, opts, none, read) do
    case current_pull_request_url(context, opts) do
      {:ok, pr_url} -> read.(pr_url)
      error -> or_no_pull_request(error, none)
    end
  end

  # The number at the end of a pull request's URL; nil for a URL that names none.
  defp pull_request_number(url), do: with([_whole, number] <- Regex.run(~r{/pull/(\d+)}, url), do: String.to_integer(number))

  @spec fetch_origin(context(), keyword()) :: {:ok, map()} | {:error, term()}
  def fetch_origin(context, opts \\ []) do
    if ssh_worker?(context) do
      {:error, {:unsupported_for_ssh_worker, :github_fetch_origin}}
    else
      with {:ok, workspace} <- workspace(context),
           :ok <- verify_current_origin(context, workspace, opts),
           {:ok, output} <- run_fetch_origin(workspace, opts) do
        {:ok, %{"remote" => "origin", "output" => output |> sanitize_git_output() |> String.trim()}}
      end
    end
  end

  @doc """
  Fetches `origin` and merges the base branch into the checked-out branch, outside the agent sandbox.

  The sandbox write-protects paths such as `.agents/skills`, so the agent's own `git merge` fails when
  the base branch changed one. Symphony first fast-forwards to the branch's remote copy when that
  is ahead, then merges with `--no-commit` and repo hooks off: the agent commits the merge (or
  resolves the conflicts) in its sandbox. It refuses a branch that changes a protected path itself,
  but for a path a person's decision unlocked for this run (`opts[:unlocked_paths]`).
  """
  @spec sync_base(context(), keyword()) :: {:ok, map()} | {:error, term()}
  def sync_base(context, opts \\ []) do
    if ssh_worker?(context) do
      {:error, {:unsupported_for_ssh_worker, :github_sync_base}}
    else
      with {:ok, workspace} <- workspace(context),
           {:ok, branch} <- current_branch_from_workspace(context, opts),
           :ok <- verify_current_origin(context, workspace, opts),
           {:ok, _output} <- run_fetch_origin(workspace, opts),
           {:ok, heads} <- remote_heads(context, workspace, branch, opts),
           :ok <- refuse_merge_in_progress(workspace, opts),
           :ok <- ProtectedPaths.verify(heads.base_sha, "HEAD", heads.branch_sha, &run_git(&1, workspace, opts), unlocked_paths(opts)),
           :ok <- fast_forward_to_remote_branch(workspace, heads.branch_sha, opts) do
        merge_base_ref(workspace, branch, heads, opts)
      end
    end
  end

  @doc """
  Opens the pull request of the session's branch and records it, with the handoff, on the run's
  ticket, into the base branch the ticket's repository names, else the remote's default branch. When
  GitHub refuses it, Symphony tells why from what it reads there, never from the refusal's
  words, which name several causes at once: the base branch itself (`:branch_is_base`), a pull request that is open already
  (`{:pull_request_already_open, url}`, which records no handoff: the push into it is the handoff), a
  branch that is not on GitHub yet (`:branch_not_on_github`) or one with no commits of its own
  (`:no_commits_for_pull_request`), the last two with who pushes the branch
  (`t:SymphonyElixir.AgentTools.FailureAnswer.pushed_by/0`). Any other refusal is GitHub's own.
  """
  @spec create_pull_request(context(), term(), term(), term(), keyword()) :: {:ok, map()} | {:error, term()}
  def create_pull_request(context, title, body, draft \\ nil, opts \\ []) do
    with {:ok, title} <- require_string(title, :invalid_title),
         {:ok, body} <- require_string(body, :invalid_body),
         :ok <-
           SecretScanner.reject_fields_if_secret_pattern(
             [body: body, title: title],
             context,
             "github_create_pull_request",
             opts
           ),
         :ok <- reject_other_issue_links(context, title: title, body: body),
         {:ok, draft?} <- resolve_draft(draft, opts),
         {:ok, origin_repo} <- origin_repo(context),
         {:ok, branch} <- current_branch(context, opts),
         context = with_base_branch(context, opts),
         create =
           ["pr", "create", "--repo", origin_repo, "--head", branch] ++
             base_args(context) ++ ["--title", title, "--body", body] ++ draft_args(draft?),
         opened = PullRequest.run_gh(create, github_opts(context, opts)),
         {:ok, output} <- or_why_not_opened(opened, origin_repo, branch, context, opts) do
      pr_url = String.trim(output)
      CommentRegistry.record_pull_request(Map.get(context, :comment_registry))

      with :ok <- record_opened(context, pr_url, branch),
           :ok <- record_handoff(context, opts, %{branch: branch, pr_url: pr_url}) do
        {:ok, %{"url" => pr_url, "number" => pull_request_number(pr_url), "repo" => origin_repo, "head" => branch, "draft" => draft?}}
      end
    end
  end

  # A run on a host records its base; a session on this machine reads it as `sync_base/2` does.
  defp with_base_branch(context, opts) do
    with nil <- Map.get(command_security(context), :base_branch),
         {:ok, workspace} <- workspace(context),
         {:ok, base} <- base_branch(context, workspace, opts) do
      Map.put(context, :command_security, Map.put(command_security(context), :base_branch, base))
    else
      _recorded_or_unread -> context
    end
  end

  defp or_why_not_opened({:error, {:gh_failed, _args, _status, _output}} = refused, repo, branch, context, opts) do
    with nil <- base_itself(branch, context),
         nil <- already_open(context, opts),
         nil <- not_on_github(repo, branch, context, opts),
         nil <- no_commits(repo, branch, context, opts),
         do: refused
  end

  defp or_why_not_opened(answer, _repo, _branch, _context, _opts), do: answer

  defp base_itself(branch, context) do
    if branch == Map.get(command_security(context), :base_branch), do: {:error, {:branch_is_base, branch}}
  end

  defp already_open(context, opts) do
    case view_current_pull_request(context, opts, @pr_head_fields) do
      {:ok, %{"state" => "OPEN", "url" => url}} -> {:error, {:pull_request_already_open, url}}
      _none_or_unread -> nil
    end
  end

  # GitHub answers 422 for a branch the repository does not have, and 404 for a repository it does not show.
  defp not_on_github(repo, branch, context, opts) do
    head = PullRequest.branch_head(repo, branch, github_opts(context, opts))

    with {:error, {:gh_failed, _args, _status, output}} <- head,
         true <- output =~ "HTTP 422" do
      {:error, {:branch_not_on_github, branch, pushed_by(context)}}
    else
      _there_or_unread -> nil
    end
  end

  # `HEAD` is the repository's default branch, which `gh` opens a pull request into when its base could not be read.
  defp no_commits(repo, branch, context, opts) do
    base = Map.get(command_security(context), :base_branch)
    base_ref = URI.encode(base || "HEAD", &URI.char_unreserved?/1)

    case PullRequest.compare_to_branch(repo, base_ref, branch, github_opts(context, opts)) do
      {:ok, %{total_commits: 0}} -> {:error, {:no_commits_for_pull_request, branch, base, pushed_by(context)}}
      _ahead_or_unread -> nil
    end
  end

  # A run on a host has no workspace here, and no push tool: Symphony pushes its branch.
  defp pushed_by(context), do: if(Map.get(context, :workspace), do: :push_tool, else: :handoff_step)

  @spec update_pull_request_body(context(), term(), keyword()) :: {:ok, map()} | {:error, term()}
  def update_pull_request_body(context, body, opts \\ []) do
    with {:ok, body} <- require_string(body, :invalid_body),
         :ok <- SecretScanner.reject_fields_if_secret_pattern([body: body], context, "github_update_pull_request_body", opts),
         :ok <- reject_other_issue_links(context, body: body),
         {:ok, pr_url} <- current_pull_request_url(context, opts),
         {:ok, _output} <- PullRequest.run_gh(["pr", "edit", pr_url, "--body", body], github_opts(context, opts)) do
      {:ok, %{"url" => pr_url}}
    end
  end

  @spec add_pr_comment(context(), term(), keyword()) :: {:ok, map()} | {:error, term()}
  def add_pr_comment(context, body, opts \\ []) do
    with {:ok, body} <- require_string(body, :invalid_body),
         :ok <- SecretScanner.reject_fields_if_secret_pattern([body: body], context, "github_add_pr_comment", opts),
         {:ok, pr_url} <- current_pull_request_url(context, opts),
         {:ok, _output} <- PullRequest.run_gh(["pr", "comment", pr_url, "--body", CommentMarker.mark(body)], github_opts(context, opts)) do
      {:ok, %{"url" => pr_url}}
    end
  end

  @spec reply_to_review_comment(context(), term(), term(), keyword()) :: {:ok, map()} | {:error, term()}
  def reply_to_review_comment(context, comment_id, body, opts \\ []) do
    with {:ok, comment_id} <- require_comment_id(comment_id),
         {:ok, body} <- require_string(body, :invalid_body),
         :ok <-
           SecretScanner.reject_fields_if_secret_pattern(
             [body: body],
             context,
             "github_reply_to_review_comment",
             opts
           ),
         {:ok, pr_url} <- current_pull_request_url(context, opts),
         {:ok, payload} <-
           PullRequest.post_inline_comment_reply(pr_url, comment_id, CommentMarker.mark(body), github_opts(context, opts)) do
      {:ok,
       %{
         "pr_url" => pr_url,
         "comment_id" => comment_id,
         "reply_id" => Map.get(payload, "id"),
         "url" => Map.get(payload, "html_url")
       }}
    end
  end

  @spec push_branch(context(), keyword()) :: {:ok, map()} | {:error, term()}
  def push_branch(context, opts \\ []) do
    if ssh_worker?(context) do
      {:error, {:unsupported_for_ssh_worker, :github_push_branch}}
    else
      with {:ok, workspace} <- workspace(context),
           {:ok, branch} <- current_branch(context, opts),
           {:ok, output} <- push_branch_to_origin(context, workspace, branch, opts),
           :ok <- record_handoff(context, opts, %{branch: branch}) do
        {:ok, %{"remote" => "origin", "branch" => branch, "output" => String.trim(output)}}
      end
    end
  end

  @doc """
  Pushes `branch` of the repository at `workspace` to its `origin` with Symphony's own git
  credentials, once the push guards pass: `origin` and every push URL are the session's
  (`context.command_security.origin_url`); the branch changes no protected path but those a
  person's decision unlocked (`opts[:unlocked_paths]`) and adds no line matching a secret pattern
  (`SecretScanner`), both since the remote's base branch and the branch's remote copy; a
  `.symphony/manifest.yml` the branch changes since the base branch is one Symphony's loader takes
  (`RepoManifest.parse/2`, its map checked against the branch's files), and one it leaves as it was
  still owns every file of the branch and lists its workflows (`RepoManifest.check_tree/2`), else
  `{:manifest_invalid, problems}` with the loader's problems; and the
  repo's push check passes (`PushCheck`): from its result file in `workspace`, or, given
  `opts[:proved_heads]`, at one of those heads (`PushCheck.verify_proved/4`). Git runs through `Workspace.safe_git/2` (or the
  `:git_runner` option). The push of `github_push_branch` and of a remote run's accepted push
  (`SymphonyElixir.RemoteRuns.GitEndpoint`).
  """
  @spec push_branch_to_origin(context(), Path.t(), String.t(), keyword()) :: {:ok, String.t()} | {:error, term()}
  def push_branch_to_origin(context, workspace, branch, opts) when is_binary(workspace) and is_binary(branch) do
    with :ok <- verify_current_origin(context, workspace, opts),
         :ok <- verify_push_urls(context, workspace, opts),
         :ok <- verify_push_contents(context, workspace, branch, opts),
         {:ok, push_check} <- push_check_settings(context, opts),
         :ok <- verify_push_check(workspace, branch, push_check, opts) do
      run_git(["push", "origin", branch], workspace, opts)
    end
  end

  defp verify_push_check(workspace, branch, push_check, opts) do
    case Keyword.fetch(opts, :proved_heads) do
      {:ok, heads} -> PushCheck.verify_proved(branch, push_check, heads, &run_git(&1, workspace, opts))
      :error -> PushCheck.verify(workspace, branch, push_check, &run_git(&1, workspace, opts))
    end
  end

  @doc """
  Squash-merges the current branch's pull request at the head commit whose checks were read.

  A human approves the merge by moving the Linear issue to `Merging`, so the merge is refused in
  any other state, and while a check of the ticket's plan the merge waits on is open
  (`SymphonyElixir.TicketJourney.owed_before_merge/1`): `{:plan_checks_open, ids}`. It is also
  refused while a check is failing or pending; when the base branch
  requires checks, only those must have passed (see `CiPoller.landing_action/1`). A pull request
  with no checks at all is mergeable. Merging an already merged pull request succeeds without a
  second merge.
  """
  @spec merge_pull_request(context(), keyword()) :: {:ok, map()} | {:error, term()}
  def merge_pull_request(context, opts \\ []) do
    with :ok <- require_merging_state(context, opts),
         :ok <- require_plan_checks(context),
         {:ok, pr} <- view_current_pull_request(context, opts),
         {:ok, pr_url} <- pull_request_url(pr) do
      case Map.get(pr, "state") do
        "MERGED" -> {:ok, %{"url" => pr_url, "merged" => true, "already_merged" => true}}
        "OPEN" -> squash_merge_pull_request(pr, pr_url, context, opts)
        state -> {:error, {:pull_request_not_open, state}}
      end
    end
  end

  @doc """
  The pull request's status and checks. One that failed for Symphony's own runner, not for the code, has a `runner_failure`
  (`SymphonyElixir.PrWatch.RunnerFailures`), and waits while Symphony has it run again.
  """
  @spec get_pr_checks(context(), keyword()) :: {:ok, map()} | {:error, term()}
  def get_pr_checks(context, opts \\ []) do
    read_pull_request(context, opts, %{"checks" => []}, fn pr_url ->
      with {:ok, ci_status} <- PullRequest.fetch_ci_status(pr_url, github_opts(context, opts)),
           do: {:ok, CiPoller.settle_runner_failures(ci_status, github_opts(context, opts))}
    end)
  end

  @spec list_pr_comments(context(), keyword()) :: {:ok, map()} | {:error, term()}
  def list_pr_comments(context, opts \\ []) do
    read_pull_request(context, opts, %{"comments" => []}, fn pr_url ->
      with {:ok, comments} <- PullRequest.fetch_pr_comments(pr_url, github_opts(context, opts)),
           do: {:ok, %{"pr_url" => pr_url, "comments" => comments}}
    end)
  end

  @spec list_pr_review_comments(context(), keyword()) :: {:ok, map()} | {:error, term()}
  def list_pr_review_comments(context, opts \\ []) do
    read_pull_request(context, opts, %{"comments" => []}, fn pr_url ->
      with {:ok, comments} <- PullRequest.fetch_pr_review_comments(pr_url, github_opts(context, opts)),
           do: {:ok, %{"pr_url" => pr_url, "comments" => comments}}
    end)
  end

  @spec list_pr_reviews(context(), keyword()) :: {:ok, map()} | {:error, term()}
  def list_pr_reviews(context, opts \\ []) do
    read_pull_request(context, opts, %{"reviews" => []}, fn pr_url ->
      with {:ok, reviews} <- PullRequest.fetch_pr_reviews(pr_url, github_opts(context, opts)),
           do: {:ok, %{"pr_url" => pr_url, "reviews" => reviews}}
    end)
  end

  @doc """
  The failed log of the latest failing run among the checks of the session's pull request: `ci_log/3` of
  that run, with the `check` that names it and the pull request's `pr_url`. `args` may name the run's
  `attempt`; else it is the one `SymphonyElixir.GitHub.CiLog` reads, the newest that failed.
  """
  @spec get_failed_run_log(context(), map(), keyword()) :: {:ok, map()} | {:error, term()}
  def get_failed_run_log(context, args \\ %{}, opts \\ []) when is_map(args) do
    with {:ok, %{checks: checks} = status} <- get_pr_checks(context, opts),
         {:ok, check, run_id} <- latest_failed_check(checks),
         {:ok, max_chars} <- failed_run_log_max_chars(opts),
         {:ok, read} <- ci_log(context, args |> Map.take(["attempt"]) |> Map.put("run_id", run_id), Keyword.put(opts, :max_chars, max_chars)) do
      {:ok, Map.merge(read, %{pr_url: Map.get(status, :pr_url), check: check})}
    else
      {:ok, %{"pull_request" => nil} = none} -> {:ok, Map.put(none, "jobs", [])}
      {:error, _reason} = error -> error
    end
  end

  @doc """
  The failed jobs of a workflow run (`run_id`), one job (`job_id`) or a pull request's checks
  (`pr_number`) in the session's repository only (its `origin`, else its ticket's), with their failed steps, annotations and
  their logs (`SymphonyElixir.GitHub.CiLog`). `failed_only` (default true) refuses a job that did not
  fail and reads only the failed steps' log; `attempt` names a run's attempt, `from_line` the line a
  job's log is read from. GitHub is asked by Symphony, with its own login, so the session needs none;
  what GitHub refuses comes back in GitHub's words (`SymphonyElixir.AgentTools.FailureAnswer`).
  """
  @spec ci_log(context(), map(), keyword()) :: {:ok, map()} | {:error, term()}
  def ci_log(context, args, opts \\ []) when is_map(args) do
    with {:ok, repo} <- ci_repo(context),
         {:ok, target} <- CiLog.target(args),
         {:ok, options} <- CiLog.options(args),
         {:ok, failed_only} <- failed_only(Map.get(args, "failed_only", true)) do
      CiLog.read(
        repo,
        target,
        [failed_only: failed_only] ++ options ++ Keyword.take(opts, [:max_chars]) ++ Keyword.take(github_opts(context, opts), [:gh_runner, :cwd])
      )
    end
  end

  @doc """
  The workflow runs of the session's repository (its `origin`, else its ticket's), on any branch, or one run's attempts and
  artifacts, or an artifact's text files (`SymphonyElixir.GitHub.CiRuns`). It only reads.
  """
  @spec ci_runs(context(), map(), keyword()) :: {:ok, map()} | {:error, term()}
  def ci_runs(context, args, opts) when is_map(args) do
    with {:ok, repo} <- ci_repo(context),
         do: CiRuns.read(repo, args, Keyword.take(github_opts(context, opts), [:gh_runner, :cwd]))
  end

  # The repository whose CI a session reads: its checkout's `origin`, else the one its ticket's record
  # names, for a Conductor turn that runs in an empty folder.
  defp ci_repo(context) do
    with {:error, _no_origin} = missing <- origin_repo(context) do
      case TicketRepo.attributes(context, log: false) do
        {:ok, %{"github_repository" => repo}} when is_binary(repo) -> {:ok, repo}
        _no_ticket_repo -> missing
      end
    end
  end

  defp failed_only(value) when is_boolean(value), do: {:ok, value}
  defp failed_only(_value), do: {:error, :invalid_failed_only}

  defp current_pull_request_url(context, opts) do
    with {:ok, pr} <- view_current_pull_request(context, opts) do
      pull_request_url(pr)
    end
  end

  defp pull_request_url(pr) do
    case Map.get(pr, "url") do
      url when is_binary(url) and url != "" -> {:ok, url}
      _missing -> {:error, :missing_pull_request_url}
    end
  end

  defp require_merging_state(context, opts) do
    with {:ok, issue} <- Linear.get_current_issue(context, opts) do
      case get_in(issue, ["state", "name"]) do
        @merging_state -> :ok
        state_name -> {:error, {:issue_not_in_merging_state, state_name}}
      end
    end
  end

  # A pull request whose plan still has an open check does not merge: Symphony's PR watcher merges it
  # once the check is proved.
  defp require_plan_checks(context) do
    with {:ok, issue_id} <- TicketRepo.issue_id(context) do
      case TicketJourney.owed_before_merge(issue_id) do
        [] -> :ok
        checks -> {:error, {:plan_checks_open, Enum.map(checks, & &1.id)}}
      end
    end
  end

  defp squash_merge_pull_request(pr, pr_url, context, opts) do
    with {:ok, ci_status} <- PullRequest.fetch_ci_status(pr_url, github_opts(context, opts) ++ [required_checks: true]),
         ci_status = CiPoller.settle_runner_failures(ci_status, github_opts(context, opts)),
         :ok <- require_passing_checks(ci_status, context),
         {:ok, head_sha} <- head_commit_sha(ci_status),
         {:ok, _output} <-
           PullRequest.run_gh(
             [
               "pr",
               "merge",
               pr_url,
               "--squash",
               "--match-head-commit",
               head_sha,
               "--subject",
               to_string(Map.get(pr, "title")),
               "--body",
               to_string(Map.get(pr, "body"))
             ],
             github_opts(context, opts)
           ) do
      {:ok, %{"url" => pr_url, "merged" => true, "already_merged" => false, "head_sha" => head_sha}}
    end
  end

  defp require_passing_checks(%{checks: []}, _context), do: :ok

  defp require_passing_checks(ci_status, _context) do
    case CiPoller.landing_action(ci_status) do
      :success -> :ok
      outcome -> {:error, {:checks_not_passing, outcome}}
    end
  end

  defp head_commit_sha(%{commit_sha: head_sha}) when is_binary(head_sha) and head_sha != "", do: {:ok, head_sha}
  defp head_commit_sha(_ci_status), do: {:error, :missing_head_commit_sha}

  defp view_current_pull_request(context, opts, fields \\ @pr_view_fields) do
    with {:ok, origin_repo} <- origin_repo(context),
         {:ok, selector} <- pull_request_selector(context, opts),
         {:ok, output} <-
           PullRequest.run_gh(
             ["pr", "view", selector, "--repo", origin_repo, "--json", fields],
             github_opts(context, opts)
           ),
         {:ok, pr} when is_map(pr) <- Jason.decode(output) do
      {:ok, pr}
    else
      {:ok, _decoded} -> {:error, :invalid_pull_request_payload}
      {:error, %Jason.DecodeError{} = error} -> {:error, {:invalid_pull_request_payload, Exception.message(error)}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp origin_repo(context) do
    command_security = command_security(context)
    repo = Map.get(command_security, :origin_gh_repo) || Map.get(command_security, :origin_repo)

    case repo do
      repo when is_binary(repo) and repo != "" -> {:ok, repo}
      _missing -> {:error, :missing_github_origin_repo}
    end
  end

  defp current_branch(context, opts) do
    case captured_current_branch(context) do
      {:ok, branch} ->
        {:ok, branch}

      {:error, _reason} = error ->
        error

      :missing ->
        current_branch_from_workspace(context, opts)
    end
  end

  # What names the session's pull request to `gh`: its address, when the session was given one (a QA run on a
  # host, whose own branch no pull request has), else its branch.
  defp pull_request_selector(context, opts) do
    case Map.get(command_security(context), :pull_request_url) do
      url when is_binary(url) -> {:ok, url}
      _none -> pull_request_branch(context, opts)
    end
  end

  # The branch of the session's pull request. A workspace on no branch still has one when its
  # ticket's pull request is recorded: a run on a host pushes the ticket's branch through Symphony
  # (`SymphonyElixir.RemoteRuns.GitEndpoint`), which leaves the Mac's workspace of the ticket
  # detached at the head, so the review, QA and landing runs that read the pull request there name
  # its branch from the ticket's record. A push still needs the workspace on its branch.
  defp pull_request_branch(context, opts) do
    case current_branch(context, opts) do
      {:error, :missing_current_branch} = no_branch -> recorded_pull_request_branch(context) || no_branch
      answer -> answer
    end
  end

  defp recorded_pull_request_branch(context) do
    with {:ok, %{repo_key: repo_key, issue_id: issue_id}} <- TicketRepo.ticket(context, log: false),
         %{branch: branch} when is_binary(branch) and branch != "" <- TicketPullRequest.get(repo_key, issue_id) do
      {:ok, branch}
    else
      _no_recorded_branch -> nil
    end
  end

  defp captured_current_branch(context) do
    case command_security(context) |> Map.get(:current_branch) do
      branch when is_binary(branch) ->
        normalize_branch(branch)

      _missing ->
        :missing
    end
  end

  defp current_branch_from_workspace(context, opts) do
    with {:ok, workspace} <- workspace(context),
         {:ok, output} <- run_git(["branch", "--show-current"], workspace, opts) do
      normalize_branch(output)
    end
  end

  defp normalize_branch(branch) when is_binary(branch) do
    case String.trim(branch) do
      "" -> {:error, :missing_current_branch}
      "HEAD" -> {:error, :detached_head}
      branch -> {:ok, branch}
    end
  end

  defp workspace(context) do
    workspace = Map.get(context, :workspace) || Map.get(command_security(context), :workspace)

    cond do
      is_binary(workspace) and File.dir?(workspace) -> {:ok, workspace}
      is_binary(workspace) -> {:error, :workspace_not_found}
      true -> {:error, :missing_workspace}
    end
  end

  defp command_security(context) when is_map(context), do: Map.get(context, :command_security) || %{}
  defp command_security(_context), do: %{}

  defp ssh_worker?(context) do
    case Map.get(command_security(context), :worker_host) do
      worker_host when is_binary(worker_host) and worker_host != "" -> true
      _worker_host -> false
    end
  end

  defp verify_current_origin(context, workspace, opts) do
    expected_origin_url = Map.get(command_security(context), :origin_url)

    with expected when is_binary(expected) and expected != "" <- expected_origin_url,
         {:ok, current_origin_url} <- current_origin_url(workspace, opts),
         true <- normalize_git_url(current_origin_url) == normalize_git_url(expected) do
      :ok
    else
      _reason -> {:error, :origin_url_mismatch}
    end
  end

  # `remote get-url --push --all` resolves `pushurl`, `pushInsteadOf` and `insteadOf`
  # the same way `git push` does, so a planted rewrite cannot redirect the push.
  defp verify_push_urls(context, workspace, opts) do
    expected = context |> command_security() |> Map.get(:origin_url) |> normalize_git_url()

    with {:ok, output} <- run_git(["remote", "get-url", "--push", "--all", "origin"], workspace, opts),
         [_ | _] = push_urls <- String.split(output, "\n", trim: true),
         true <- Enum.all?(push_urls, &(normalize_git_url(&1) == expected)) do
      :ok
    else
      _reason -> {:error, :origin_url_mismatch}
    end
  end

  # Under the per-repo fetch lock, which retries a fetch that fails on `cannot lock ref`.
  defp run_fetch_origin(workspace, opts) do
    fetch = fn ->
      case run_git(["fetch", "origin"], workspace, opts) do
        {:error, {:git_failed, ["fetch", "origin"], status, output}} -> {output, status}
        result -> result
      end
    end

    case Fetcher.fetch(workspace, fetch) do
      {:ok, output} -> {:ok, output}
      {:error, reason} -> {:error, reason}
      {output, status} -> {:error, {:git_fetch_failed, status, sanitize_git_output(output)}}
    end
  end

  # The protected paths a person's decision unlocked for this run (`SymphonyElixir.PathUnlock`).
  defp unlocked_paths(opts), do: Keyword.get(opts, :unlocked_paths, [])

  # A repository whose remote has no base branch can't tell the branch's own changes apart, so the
  # push goes ahead as it did before the check existed.
  defp verify_push_contents(context, workspace, branch, opts) do
    case remote_heads(context, workspace, branch, opts) do
      {:ok, heads} ->
        with {:ok, _output} <- run_fetch_origin(workspace, opts),
             :ok <-
               ProtectedPaths.verify(heads.base_sha, "refs/heads/#{branch}", heads.branch_sha, &run_git(&1, workspace, opts), unlocked_paths(opts)),
             :ok <- verify_push_secrets(context, workspace, branch, heads, opts) do
          verify_manifest(workspace, branch, heads, opts)
        end

      {:error, {:base_branch_not_found, _base_ref}} ->
        :ok

      {:error, reason} ->
        {:error, reason}
    end
  end

  # The lines the branch adds since it left the base branch hold no secret pattern. Not since its
  # remote copy: a merge of the base would bring in every line the base gained meanwhile, which
  # GitHub already has, and scanning those can take longer than the push may wait.
  defp verify_push_secrets(context, workspace, branch, heads, opts) do
    with {:ok, from} <- secret_scan_start(workspace, branch, heads, opts),
         {:ok, diff} <- run_git(["diff", "--no-color", "--no-ext-diff", "--unified=0", from, "refs/heads/#{branch}"], workspace, opts) do
      SecretScanner.reject_if_secret_pattern(added_lines(diff), context, "github_push_branch", "diff", opts)
    end
  end

  defp secret_scan_start(workspace, branch, %{base_sha: base_sha}, opts) do
    with {:ok, output} <- run_git(["merge-base", base_sha, "refs/heads/#{branch}"], workspace, opts), do: {:ok, String.trim(output)}
  end

  # A branch that changes the repository's manifest since the base branch pushes one Symphony's
  # loader takes (`RepoManifest.parse/2`, the read a run's dispatch makes of it): a refused one on
  # the base branch would hold every run of the repository. Its map, changed or not, is checked
  # against the branch's files (`RepoManifest.tree_findings/3`: files the map owns, workflows it
  # lists), so a file no entry owns is refused at the push that adds or changes it, and QA never meets
  # it. Any other finding is refused only when the branch adds it: one the tree it forked from (the
  # merge-base with the base branch) already had, compared file by file, is not the branch's to fix.
  # A branch that removes the manifest, or whose unchanged manifest Symphony does not take, is not
  # this guard's.
  defp verify_manifest(workspace, branch, %{base_sha: base_sha}, opts) do
    ref = "refs/heads/#{branch}"

    with {:ok, listed} <- run_git(["diff", "--name-only", "#{base_sha}...#{ref}"], workspace, opts),
         changed = String.split(listed, "\n", trim: true),
         {:ok, findings} <- branch_findings(@manifest_path in changed, tree_read(workspace, ref, opts)) do
      forked = fork_findings(workspace, base_sha, ref, opts)

      case Enum.reject(findings, &(&1 in forked and not unowned_change?(&1, changed))) do
        [] -> :ok
        added -> {:error, {:manifest_invalid, MapRules.render(added)}}
      end
    else
      {:error, {:manifest_invalid, _problems}} = refused -> refused
      _removed_or_unreadable -> :ok
    end
  end

  defp unowned_change?({:unowned, file}, changed), do: file in changed
  defp unowned_change?(_finding, _changed), do: false

  # The manifest, the files and a file reader of the tree at `ref`.
  defp tree_read(workspace, ref, opts) do
    with {:ok, yaml} <- run_git(["show", "#{ref}:#{@manifest_path}"], workspace, opts),
         {:ok, listed} <- run_git(["ls-tree", "-r", "--name-only", ref], workspace, opts) do
      {:ok, yaml, String.split(listed, "\n", trim: true), fn file -> run_git(["show", "#{ref}:#{file}"], workspace, opts) end}
    end
  end

  # A changed manifest the loader refuses is refused whole; an unchanged one is not this guard's.
  defp branch_findings(changed?, {:ok, yaml, files, read_file}) do
    case {RepoManifest.parse(yaml), changed?} do
      {{:ok, manifest}, _changed} -> {:ok, RepoManifest.tree_findings(manifest, files, read_file)}
      {{:error, {:invalid, problems}}, true} -> {:error, {:manifest_invalid, problems}}
      {{:error, _refused}, false} -> :not_this_guards
    end
  end

  defp branch_findings(_changed, _removed), do: :removed

  # The findings of the tree the branch forked from: none when it cannot be read or holds no map
  # Symphony takes.
  defp fork_findings(workspace, base_sha, ref, opts) do
    with {:ok, output} <- run_git(["merge-base", base_sha, ref], workspace, opts),
         {:ok, yaml, files, read_file} <- tree_read(workspace, String.trim(output), opts),
         {:ok, manifest} <- RepoManifest.parse(yaml) do
      RepoManifest.tree_findings(manifest, files, read_file)
    else
      _none -> []
    end
  end

  # The `+` lines of a diff's hunks; a file's `+++ ` header comes before its first hunk.
  defp added_lines(diff) do
    diff
    |> String.split("\n")
    |> Enum.reduce({:header, []}, fn
      "diff --git " <> _rest, {_state, added} -> {:header, added}
      "@@" <> _rest, {_state, added} -> {:hunk, added}
      "+" <> line, {:hunk, added} -> {:hunk, [line | added]}
      _line, acc -> acc
    end)
    |> elem(1)
    |> Enum.reverse()
    |> Enum.join("\n")
  end

  # Read from the remote itself: the agent can rewrite its own `refs/remotes/origin/*`.
  defp remote_heads(context, workspace, branch, opts) do
    with {:ok, base} <- base_branch(context, workspace, opts),
         {:ok, output} <- run_git(["ls-remote", "origin", "refs/heads/#{base}", "refs/heads/#{branch}"], workspace, opts) do
      heads = for line <- String.split(output, "\n", trim: true), [sha, ref] <- [String.split(line, "\t")], into: %{}, do: {ref, sha}

      case Map.fetch(heads, "refs/heads/#{base}") do
        {:ok, base_sha} -> {:ok, %{base_ref: "origin/#{base}", base_sha: base_sha, branch_sha: Map.get(heads, "refs/heads/#{branch}")}}
        :error -> {:error, {:base_branch_not_found, "origin/#{base}"}}
      end
    end
  end

  # The base branch the ticket's repository names. Without one, or without a repository the ticket's
  # record names (which the handoff then reports as the tool's error), the branch is compared with
  # the remote's HEAD, never with the default repository's base.
  defp base_branch(context, workspace, opts) do
    with {:ok, repo_key} <- TicketRepo.resolve(context),
         {:ok, branch} when is_binary(branch) and branch != "" <- Config.repo_base_branch(repo_key) do
      {:ok, branch}
    else
      _none -> remote_default_branch(workspace, opts)
    end
  end

  # Without a configured base branch, a new workspace branch starts from the remote's HEAD.
  defp remote_default_branch(workspace, opts) do
    with {:ok, output} <- run_git(["ls-remote", "--symref", "origin", "HEAD"], workspace, opts) do
      case Regex.run(~r{^ref: refs/heads/(\S+)\tHEAD$}m, output) do
        [_line, branch] -> {:ok, branch}
        nil -> {:ok, "main"}
      end
    end
  end

  defp refuse_merge_in_progress(workspace, opts) do
    if merge_in_progress?(workspace, opts), do: {:error, :merge_in_progress}, else: :ok
  end

  defp merge_in_progress?(workspace, opts) do
    match?({:ok, _sha}, run_git(["rev-parse", "--verify", "--quiet", "MERGE_HEAD"], workspace, opts))
  end

  # Pulls in what was pushed to the branch since (a base-branch update GitHub made, say). A branch
  # with local commits its remote copy lacks, or with no remote copy, stays as it is.
  defp fast_forward_to_remote_branch(_workspace, nil, _opts), do: :ok

  defp fast_forward_to_remote_branch(workspace, branch_sha, opts) do
    case run_git(["merge-base", "--is-ancestor", "HEAD", branch_sha], workspace, opts) do
      {:ok, _output} ->
        with {:ok, _output} <- run_merge(["merge", "--ff-only", branch_sha], workspace, opts), do: :ok

      {:error, _reason} ->
        :ok
    end
  end

  defp merge_base_ref(workspace, branch, %{base_ref: base_ref, base_sha: base_sha}, opts) do
    message = "Merge #{base_ref} into #{branch}"

    case run_merge(["merge", "--no-commit", "-m", message, base_sha], workspace, opts) do
      {:error, {:git_merge_failed, _status, output}} = error ->
        if merge_in_progress?(workspace, opts), do: merge_result(workspace, base_ref, output, opts), else: error

      {:ok, output} ->
        merge_result(workspace, base_ref, output, opts)

      error ->
        error
    end
  end

  defp run_merge(args, workspace, opts) do
    case run_git(@merge_config ++ args, workspace, opts) do
      {:error, {:git_failed, _args, status, output}} ->
        {:error, {:git_merge_failed, status, sanitize_git_output(output)}}

      result ->
        result
    end
  end

  defp merge_result(workspace, base_ref, output, opts) do
    with {:ok, head} <- run_git(["rev-parse", "HEAD"], workspace, opts),
         {:ok, conflicts} <- run_git(["diff", "--name-only", "--diff-filter=U"], workspace, opts) do
      conflicts = String.split(conflicts, "\n", trim: true)
      status = merge_status(merge_in_progress?(workspace, opts), conflicts)

      {:ok,
       %{
         "base" => base_ref,
         "status" => status,
         "head" => String.trim(head),
         "conflicts" => conflicts,
         "message" => merge_message(status, base_ref),
         "output" => output |> sanitize_git_output() |> String.trim()
       }}
    end
  end

  defp merge_status(false, _conflicts), do: "synced"
  defp merge_status(true, []), do: "merge_staged"
  defp merge_status(true, _conflicts), do: "conflicts"

  defp merge_message("synced", base_ref), do: "The branch contains #{base_ref}; there is nothing to commit."
  defp merge_message("merge_staged", base_ref), do: "#{base_ref} merged without conflicts. Run `git commit --no-edit` to record the merge."

  defp merge_message("conflicts", base_ref) do
    "Merging #{base_ref} left conflicts in the listed files. Resolve them, `git add` them, then run " <>
      "`git -c rerere.enabled=true commit --no-edit` so rerere records the resolution."
  end

  defp current_origin_url(workspace, opts) do
    with {:ok, output} <- run_git(["remote", "get-url", "origin"], workspace, opts),
         origin_url when is_binary(origin_url) <- output |> String.trim() |> blank_to_nil() do
      {:ok, origin_url}
    else
      _reason -> {:error, :origin_url_unavailable}
    end
  end

  defp normalize_git_url(url) when is_binary(url) do
    url
    |> String.trim()
    |> String.trim_trailing("/")
    |> String.replace_suffix(".git", "")
    |> String.downcase()
  end

  defp blank_to_nil(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      present -> present
    end
  end

  # Linear links a PR to every issue its title names, or its body names after a linking
  # word ("Closes", "Part of", ...), and its PR automation then moves that issue with the
  # PR: a sub-ticket's PR saying "Part of <parent>" lands on the parent and moves it out of
  # `Waiting on sub-tickets`. So a PR may link only the run's own issue. Issues of its team
  # named any other way ("See TP-1") stay plain mentions.
  defp reject_other_issue_links(context, fields) do
    case own_issue_identifier(context) do
      {:ok, team_key, own} ->
        case Enum.flat_map(fields, &linked_issue_identifiers(&1, team_key)) |> Enum.uniq() |> List.delete(own) do
          [] -> :ok
          others -> {:error, {:pr_links_other_issues, others}}
        end

      :error ->
        :ok
    end
  end

  defp own_issue_identifier(context) do
    identifier =
      case Map.get(context, :issue) do
        %{identifier: identifier} -> identifier
        %{"identifier" => identifier} -> identifier
        _issue -> nil
      end

    with true <- is_binary(identifier),
         [_identifier, team_key] <- Regex.run(~r/\A([A-Za-z][A-Za-z0-9]*)-\d+\z/, identifier) do
      {:ok, team_key, String.upcase(identifier)}
    else
      _missing -> :error
    end
  end

  defp linked_issue_identifiers({:title, title}, team_key), do: issue_identifiers(title, team_key)

  defp linked_issue_identifiers({:body, body}, team_key) do
    reference = "\\[?(?:https?://linear\\.app/[^/\\s]+/issue/)?#{Regex.escape(team_key)}-\\d+[^\\s,]*"
    linking = Regex.compile!("\\b(?:#{@linking_words})[\\s:]+(#{reference}(?:\\s*(?:,|&|\\band\\b)\\s*#{reference})*)", "i")

    linking
    |> Regex.scan(body, capture: :all_but_first)
    |> Enum.flat_map(fn [references] -> issue_identifiers(references, team_key) end)
  end

  defp issue_identifiers(text, team_key) do
    ~r/\b#{Regex.escape(team_key)}-\d+\b/i
    |> Regex.scan(text)
    |> Enum.map(fn [identifier] -> String.upcase(identifier) end)
  end

  defp require_string(value, _reason) when is_binary(value), do: {:ok, value}
  defp require_string(_value, reason), do: {:error, reason}

  defp require_comment_id(value) when is_integer(value) and value > 0, do: {:ok, Integer.to_string(value)}

  defp require_comment_id(value) when is_binary(value) do
    case String.trim(value) do
      "" -> {:error, :invalid_comment_id}
      trimmed -> if String.match?(trimmed, ~r/^\d+$/), do: {:ok, trimmed}, else: {:error, :invalid_comment_id}
    end
  end

  defp require_comment_id(_value), do: {:error, :invalid_comment_id}

  # An explicit boolean from the caller always wins. When the caller omits `draft`
  # (nil) — e.g. the agent's prompt was compacted and never carried the draft
  # directive — fall back to the repo's configured default so PR review-state does
  # not silently depend on prompt survival.
  defp resolve_draft(value, _opts) when is_boolean(value), do: {:ok, value}
  defp resolve_draft(nil, opts), do: {:ok, default_open_pr_as_draft(opts)}
  defp resolve_draft(_value, _opts), do: {:error, :invalid_draft}

  defp default_open_pr_as_draft(opts) do
    case Keyword.get(opts, :settings) do
      %Schema{} = settings -> settings.github.open_pull_requests_as_draft
      _settings -> Config.settings!().github.open_pull_requests_as_draft
    end
  end

  # The issue's repository's WORKFLOW.md owns `push_check`.
  defp push_check_settings(context, opts) do
    case Keyword.get(opts, :settings) do
      %Schema{} = settings ->
        {:ok, settings.push_check}

      _settings ->
        with {:ok, repo_key} <- TicketRepo.resolve(context),
             {:ok, settings} <- Config.settings_for_repo(repo_key) do
          {:ok, settings.push_check}
        end
    end
  end

  # The PR just opened, on the record of the run's ticket, under the repository that record belongs
  # to (`SymphonyElixir.AgentTools.TicketRepo`, `SymphonyElixir.TicketPullRequest.record_created/4`).
  # A PR that is open on GitHub but not on the record is the tool's error, so the agent never reports
  # a handoff that did not happen.
  defp record_opened(context, pr_url, branch) do
    with {:ok, ticket} <- TicketRepo.ticket(context),
         :ok <- TicketPullRequest.record_created(ticket.repo_key, ticket.issue_id, pr_url, branch) do
      :ok
    else
      {:error, reason} -> {:error, {:pull_request_not_recorded, pr_url, reason}}
    end
  end

  # The explicit handoff signal, emitted mechanically where it is unambiguous: a successful push
  # or pull request is the session saying its work is on the PR. It is recorded bound to the head
  # it pushed, so the runner may advance the ticket from `In Progress` to `Code Review`
  # (`SymphonyElixir.Handoff`), and in the run's registry, so a Rework run that pushed its unchanged
  # head hands it off too (TP-1186). It is stored under the repository of the ticket's record
  # (`SymphonyElixir.AgentTools.TicketRepo`): a session that names no ticket, or whose ticket's
  # record names no configured repository, stores no handoff, and that is the tool's error, logged.
  defp record_handoff(context, opts, details) do
    case TicketRepo.ticket(context) do
      {:ok, %{repo_key: repo_key, issue_id: issue_id}} ->
        head = workspace_head(context, opts)
        CommentRegistry.record_handoff(Map.get(context, :comment_registry), head)
        Handoff.emit(repo_key, issue_id, Map.put(details, :head, head))

      {:error, reason} ->
        Logger.error("Failed to store the handoff details=#{inspect(details)}: #{inspect(reason)}")
        {:error, {:handoff_not_recorded, details, reason}}
    end
  end

  # The head the handoff is bound to: the one the session names (a remote run's, read from the
  # branch it pushed to Symphony), else its workspace's. A workspace the tool cannot read gives no
  # head, and the signal then counts for whatever head the runner asks about.
  defp workspace_head(context, opts) do
    case Map.get(command_security(context), :head) do
      head when is_binary(head) and head != "" -> head
      _none -> checked_out_head(context, opts)
    end
  end

  defp checked_out_head(context, opts) do
    with {:ok, workspace} <- workspace(context),
         {:ok, output} <- run_git(["rev-parse", "HEAD"], workspace, opts) do
      case String.trim(output) do
        "" -> nil
        head -> head
      end
    else
      _error -> nil
    end
  end

  # The base a session names (a remote run's, from its ticket's repository); `gh` picks the
  # repository's default branch otherwise.
  defp base_args(context) do
    case Map.get(command_security(context), :base_branch) do
      base when is_binary(base) and base != "" -> ["--base", base]
      _none -> []
    end
  end

  defp draft_args(true), do: ["--draft"]
  defp draft_args(false), do: []

  defp github_opts(context, opts) do
    opts
    |> Keyword.put_new(:cwd, Map.get(context, :workspace))
  end

  defp latest_failed_check(checks) do
    checks
    |> Enum.filter(&failed_check?/1)
    |> Enum.find_value(&failed_check_with_run_id/1)
    |> case do
      nil -> {:error, :no_failed_github_actions_run}
      result -> result
    end
  end

  defp failed_check?(check) when is_map(check) do
    case Map.get(check, :conclusion) || Map.get(check, "conclusion") do
      conclusion when is_binary(conclusion) ->
        MapSet.member?(@failed_conclusions, normalize_status_value(conclusion))

      _missing ->
        false
    end
  end

  defp failed_check_with_run_id(check) do
    case Map.get(check, :run_id) || Map.get(check, "run_id") do
      run_id when is_binary(run_id) and run_id != "" -> {:ok, check, run_id}
      _missing -> nil
    end
  end

  defp normalize_status_value(value) when is_binary(value), do: value |> String.trim() |> String.upcase()

  # The setting is a bound of the read, under the one every read has (`CiLog.answer_chars/0`).
  defp failed_run_log_max_chars(opts) do
    case Keyword.get(opts, :failed_run_log_max_bytes) do
      value when is_integer(value) and value > 0 ->
        {:ok, value}

      nil ->
        {:ok, settings_failed_run_log_max_bytes(opts)}

      _invalid ->
        {:error, :invalid_failed_run_log_max_bytes}
    end
  end

  defp settings_failed_run_log_max_bytes(opts) do
    case Keyword.get(opts, :settings) do
      %Schema{} = settings -> settings.github.failed_run_log_max_bytes
      _settings -> Config.settings!().github.failed_run_log_max_bytes
    end
  end

  defp sanitize_git_output(output) do
    output
    |> IO.iodata_to_binary()
    |> redact_home_path()
    |> clamp_valid_output(@max_git_output_bytes)
  end

  defp redact_home_path(output) do
    :binary.replace(output, Path.expand("~"), "~", [:global])
  end

  defp clamp_valid_output(output, max_bytes) when byte_size(output) <= max_bytes do
    valid_output_prefix(output, byte_size(output))
  end

  defp clamp_valid_output(output, max_bytes) do
    valid_output_prefix(output, max_bytes) <> "... (truncated)"
  end

  defp valid_output_prefix(output, max_bytes) do
    prefix = binary_part(output, 0, min(byte_size(output), max_bytes))

    if String.valid?(prefix) do
      prefix
    else
      valid_output_prefix(output, max_bytes - 1)
    end
  end

  defp run_git(args, workspace, opts) do
    cmd_opts = [stderr_to_stdout: true, cd: workspace]

    case git_runner(opts).(args, cmd_opts) do
      {:ok, output} -> {:ok, output}
      {:error, reason} -> {:error, reason}
      {output, 0} -> {:ok, output}
      {output, status} -> {:error, {:git_failed, args, status, output}}
    end
  rescue
    error in ErlangError -> {:error, {:git_unavailable, Exception.message(error)}}
  end

  defp git_runner(opts) do
    case Keyword.get(opts, :git_runner) do
      runner when is_function(runner, 2) -> runner
      _ -> &Workspace.safe_git/2
    end
  end
end
