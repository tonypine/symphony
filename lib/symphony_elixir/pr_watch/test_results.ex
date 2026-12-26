defmodule SymphonyElixir.PrWatch.TestResults do
  @moduledoc """
  What the PR and CI watcher learns of a repository's tests from its reads of a pull request, and what it knows of the ones that
  fail on it, kept in `SymphonyElixir.FailingTests`.

  A red head names the tests that failed (`failure.tests`, `SymphonyElixir.PrWatch.Fetch.failure/3`). Each stays on the
  ticket (`red_tests`, `SymphonyElixir.PrWatch.Attempts`) until its job passes (`learn/4`):

    * **on the same commit**, whoever ran it again: the test fails now and then. It is recorded for the repository, and on the
      ticket as a `ci_flake` signal, the one the epic review's rerun records too;
    * **on a new commit of the pull request that changed the test's file**: that commit fixed it. GitHub's comparison of the
      branch with its base says which commits are the pull request's own, so a fix taken in from the base is not claimed;
    * **on any other new commit**: it no longer fails here, and nothing else is known.

  `recognize/3` puts on the read what the repository knows of the tests that failed: `flake: :known` when each is known to fail
  now and then, which the rules read (R22, R20), and `known_flake`, which their sentences and the prompts name. A known flake
  that is red on the base branch too is read as a plain failure, so it is rerun rather than held until the base is green; one whose
  workflow run is still going stays so, since GitHub reruns it only once that run finishes. `flake_among_tests` says that at least
  one of the tests is known to, so its first failure on the pull request is not taken for the change's.

  `act/5` follows the watcher's own actions: what is under way for the tests, the ticket of a known flake that is red after its
  rerun too, and the end of that ticket once the pull request that fixed the test merged (`SymphonyElixir.FailingTests.FixTicket`).
  """

  require Logger

  alias SymphonyElixir.EpicReview.CiRerun
  alias SymphonyElixir.FailingTests
  alias SymphonyElixir.FailingTests.FixTicket
  alias SymphonyElixir.GitHub.{CiLog, PullRequest}
  alias SymphonyElixir.Linear.Issue
  alias SymphonyElixir.PrDecision.Action
  alias SymphonyElixir.PrWatch.{Attempts, Fetch}
  alias SymphonyElixir.TicketSignals

  @typedoc "The ticket the pull request belongs to."
  @type ticket :: %{repo_key: String.t(), issue_id: String.t(), identifier: String.t(), issue: Issue.t()}

  @doc "Whether the failure of a head red on the base too is worth reading: a test of the repository is known to fail now and then."
  @spec read_base_red?(map(), ticket(), keyword()) :: boolean()
  def read_base_red?(%{ci: :red, red_kind: :also_red_on_base}, ticket, opts), do: FailingTests.any_flake?(ticket.repo_key, store_opts(opts))
  def read_base_red?(_read, _ticket, _opts), do: false

  @doc """
  Records what `read` says of the tests that failed on the ticket's pull request, and returns the attempts with the ones that still
  do. A nil read says nothing. `opts`: `:run_store`, `:now`, `:terminal_states` and `:gh_runner`.
  """
  @spec learn(Attempts.t(), Fetch.read() | nil, ticket(), keyword()) :: Attempts.t()
  def learn(attempts, %{pr: :open} = read, ticket, opts), do: learned(attempts, read, ticket, opts)
  def learn(attempts, %{pr: :draft} = read, ticket, opts), do: learned(attempts, read, ticket, opts)
  def learn(attempts, _read, _ticket, _opts), do: attempts

  defp learned(attempts, read, ticket, opts) do
    {passed, red} = Enum.split_with(Attempts.normalize(attempts).red_tests, &(&1.job in Map.get(read, :passed_checks, [])))
    {flaked, on_new_head} = Enum.split_with(passed, &(&1.head_sha == read.head_sha))

    record_flakes(flaked, read, ticket, opts)
    unknown = Enum.filter(on_new_head, &(settle(&1, read, ticket, opts) == :unknown))
    record_failures(read, ticket, opts)
    attempts |> Attempts.put_red_tests(with_failures(red ++ unknown, read)) |> Attempts.put_first_red_heads(read)
  end

  defp record_flakes([], _read, _ticket, _opts), do: :ok

  defp record_flakes(tests, read, ticket, opts) do
    Logger.info("pr_watch.flake #{context(ticket)} pr_url=#{read.pr_url} head_sha=#{read.head_sha} tests=#{inspect(Enum.map(tests, & &1.name))}")
    :ok = FailingTests.flaked(ticket.repo_key, tests, %{on: ticket.identifier, head_sha: read.head_sha}, store_opts(opts))
    :ok = FailingTests.passed(ticket.repo_key, tests, ticket.issue_id, store_opts(opts))

    TicketSignals.record(ticket.repo_key, ticket.issue_id, CiRerun.flake_signal(), %{
      sha: read.head_sha,
      runs: Map.get(read, :run_ids, []),
      workflows: [],
      jobs: tests |> Enum.map(& &1.job) |> Enum.uniq(),
      tests: Enum.map(tests, & &1.name)
    })
  end

  # A test whose job passed on a new head: fixed by a commit of the pull request, or just no longer red. `:unknown`
  # when GitHub
  # does not say, so the next read asks again.
  defp settle(test, read, ticket, opts) do
    case fixing_commit(test, read, opts) do
      {:ok, nil} ->
        FailingTests.passed(ticket.repo_key, [test], ticket.issue_id, store_opts(opts))

      {:ok, commit} ->
        Logger.info("pr_watch.test_fixed #{context(ticket)} pr_url=#{read.pr_url} commit=#{commit} test=#{inspect(test.name)}")
        fix = %{identifier: ticket.identifier, pr_url: read.pr_url, commit: commit, at: now(opts)}
        FailingTests.fixed(ticket.repo_key, test, ticket.issue_id, fix, store_opts(opts))

      {:error, reason} ->
        Logger.warning("PR watch could not read which commit changed #{test.file} #{context(ticket)} pr_url=#{read.pr_url} reason=#{inspect(reason)}")
        :unknown
    end
  end

  # The newest commit that changed the test's file, when it is one of the pull request's own, made after the head the
  # test failed on.
  defp fixing_commit(%{file: nil}, _read, _opts), do: {:ok, nil}

  defp fixing_commit(%{file: file, head_sha: red_head}, read, opts) do
    newest = URI.encode_query(sha: read.head_sha, path: file, per_page: 1)

    with [repo: repo] <- Fetch.repo_opts(read.pr_url),
         {:ok, repo} <- CiLog.parse_repo(repo),
         {:ok, %{"commits" => own}} when is_list(own) <- get(repo, "compare/#{segment(read.base_ref)}...#{read.head_sha}", opts),
         {:ok, changed} when is_list(changed) <- get(repo, "commits?" <> newest, opts) do
      since_red = own |> shas() |> Enum.drop_while(&(&1 != red_head)) |> Enum.drop(1)
      {:ok, Enum.find(shas(changed), &(&1 in since_red))}
    else
      {:error, reason} -> {:error, reason}
      _unexpected -> {:error, :invalid_commits_payload}
    end
  end

  defp segment(ref), do: URI.encode(ref, &URI.char_unreserved?/1)
  defp shas(commits), do: for(%{"sha" => sha} <- commits, do: sha)

  defp get(repo, path, opts) do
    with {:ok, output} <- PullRequest.run_gh(CiLog.api_args(repo, "repos/#{repo.owner}/#{repo.name}/#{path}"), Keyword.take(opts, [:gh_runner])), do: Jason.decode(output)
  end

  # The failure read now, not one the ticket already carried.
  defp record_failures(%{failed_log: _log, failure: %{tests: [_ | _] = tests}} = read, ticket, opts) do
    red = %{identifier: ticket.identifier, pr_url: read.pr_url, head_sha: read.head_sha}
    FailingTests.failed(ticket.repo_key, tests, ticket.issue_id, red, store_opts(opts))
  end

  defp record_failures(_read, _ticket, _opts), do: :ok

  defp with_failures(red, %{failure: %{tests: [_ | _] = tests}} = read) do
    names = Enum.map(tests, & &1.name)
    Enum.reject(red, &(&1.name in names)) ++ Enum.map(tests, &Map.put(&1, :head_sha, read.head_sha))
  end

  defp with_failures(red, _read), do: red

  @doc "The read with what the repository knows of the tests that failed on its head, as the moduledoc says."
  @spec recognize(Fetch.read() | nil, ticket(), keyword()) :: Fetch.read() | nil
  def recognize(%{failure: %{tests: [_ | _] = tests}} = read, ticket, opts) do
    names = Enum.map(tests, & &1.name)
    read = Map.put(read, :flake_among_tests, FailingTests.flake_among?(ticket.repo_key, names, store_opts(opts)))

    case FailingTests.known_flake(ticket.repo_key, names, ticket.identifier, store_opts(opts)) do
      nil -> read
      known -> read |> Map.merge(%{known_flake: known, flake: :known, base_red: nil}) |> plain_when_finished()
    end
  end

  def recognize(read, _ticket, _opts), do: read

  defp plain_when_finished(%{red_kind: :run_in_progress} = read), do: read
  defp plain_when_finished(read), do: %{read | red_kind: :failure}

  @doc """
  Records what an action the watcher applied starts for the tests that fail on the ticket's pull request, and settles their ticket as the
  moduledoc says. `opts` also takes `SymphonyElixir.FailingTests.FixTicket`'s.
  """
  @spec act(Action.t(), :applied | :recorded | {:error, term()}, Fetch.read() | nil, ticket(), keyword()) :: :ok
  def act(%Action{kind: :rerun_failed, rule: "R22"}, :applied, _read, ticket, opts), do: FailingTests.acting(ticket.repo_key, ticket.issue_id, :rerun, store_opts(opts))

  def act(%Action{kind: :ci_fix, args: %{cause: :red}}, :applied, read, ticket, opts) do
    :ok = FailingTests.acting(ticket.repo_key, ticket.issue_id, :ci_fix, store_opts(opts))
    if match?(%{flake: :known}, read), do: FixTicket.file(ticket.repo_key, ticket.issue, read, opts), else: :ok
  end

  def act(%Action{kind: :close_ticket}, :applied, _read, ticket, opts), do: FixTicket.cancel_fixed(ticket.repo_key, opts)
  def act(_action, _outcome, _read, _ticket, _opts), do: :ok

  defp context(ticket), do: "issue_id=#{ticket.issue_id} issue_identifier=#{ticket.identifier} repo_key=#{ticket.repo_key}"
  defp now(opts), do: Keyword.get_lazy(opts, :now, &DateTime.utc_now/0)
  defp store_opts(opts), do: Keyword.take(opts, [:run_store, :now, :terminal_states])
end
