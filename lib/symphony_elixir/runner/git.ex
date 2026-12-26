defmodule SymphonyElixir.Runner.Git do
  @moduledoc """
  Git as the runner runs it against Symphony's smart-HTTP endpoint
  (`SymphonyElixir.RemoteRuns.GitEndpoint`): the run token goes in each command as
  `-c http.extraHeader=Authorization: Bearer <token>`, never in a URL and never in `.git/config`,
  and what a command printed is answered with the token hidden. A command that prints a diff gets
  `SymphonyElixir.GitConfigCommands.subcommand_args/1`, so the repo's diff drivers never run.

  A push goes to Symphony in one request when its pack fits `TransferLimits.body_max_bytes/0`
  (Cloudflare refuses a request over 100 MB). A larger one goes in parts (`push_branch/4`): the
  longest run of its commits whose pack fits is pushed to a part ref of its own
  (`SymphonyElixir.RemoteRuns.GitEndpoint.part_ref/2`, kept in Symphony's clone and never sent to
  GitHub), then the next, each sending only the objects Symphony doesn't hold yet, until the branch's
  own push fits. A single commit whose objects alone don't fit is refused with why.

  A clone, a fetch or a push that failed because Symphony was out of reach (its app restarts, its
  tunnel is down) is run again once Symphony answers (`RunApiClient.await_reachable/2`, which bounds
  the wait). Symphony is asked, git's words are not read: one it was out of reach for after the
  command failed is run again, and so is, once, one git ended with no answer about any ref (exit
  status 128) while Symphony answers again already.

  The token is held as a function that reads it (`t:run_token/0`) and called only here, so it is in
  no map, option list or exit reason a crash could print.
  """

  alias SymphonyElixir.GitConfigCommands
  alias SymphonyElixir.RemoteRuns.{GitEndpoint, TransferLimits}
  alias SymphonyElixir.Runner.RunApiClient

  @run_token_variable "SYMPHONY_RUN_TOKEN"
  # The commands that reach Symphony.
  @remote_commands ~w(clone fetch push)
  # How git ends a command that got no answer to it.
  @unanswered_status 128

  @typedoc "Reads the run token when a git command needs it (nil for none), or nil for a command that takes none."
  @type run_token :: (-> String.t() | nil) | nil

  @doc "The run token the host agent put in the runner's environment (`#{@run_token_variable}`), or nil."
  @spec run_token_from_environment() :: String.t() | nil
  def run_token_from_environment, do: System.get_env(@run_token_variable)

  @doc "Runs `git args` in `directory` with the token `run_token` reads (nil for none): `{:ok, output}` or `{:error, output}`."
  @spec run([String.t()], Path.t(), run_token()) :: {:ok, String.t()} | {:error, String.t()}
  def run(args, directory, read_run_token) when is_function(read_run_token, 0) or is_nil(read_run_token) do
    run_token = if read_run_token, do: read_run_token.()

    case run_until_answered(args, directory, run_token, true) do
      {output, 0} -> {:ok, hide(output, run_token)}
      {output, _status} -> {:error, hide(output, run_token)}
    end
  end

  defp run_until_answered([command | _rest] = args, directory, run_token, once_more?) do
    {_output, status} = ended = run_once(args, directory, run_token)

    if status == 0 or run_token == nil or command not in @remote_commands do
      ended
    else
      case symphony_reachable() do
        {:ok, :waited} ->
          run_until_answered(args, directory, run_token, true)

        {:ok, :at_once} when once_more? and status == @unanswered_status ->
          run_until_answered(args, directory, run_token, false)

        _refused_or_away ->
          ended
      end
    end
  end

  # With no client running (a command outside a run) there is nobody to ask.
  defp symphony_reachable, do: if(Process.whereis(RunApiClient), do: RunApiClient.await_reachable(), else: :no_client)

  defp run_once(args, directory, run_token) do
    header = if run_token, do: ["-c", "http.extraHeader=Authorization: Bearer #{run_token}"], else: []

    System.cmd("git", GitConfigCommands.subcommand_args(header ++ args), cd: directory, stderr_to_stdout: true, env: [{"GIT_TERMINAL_PROMPT", "0"}])
  end

  @doc "The files of the repository checked out in `directory`, those git does not hold yet among them and none of what it ignores; none when it is no checkout."
  @spec files(Path.t()) :: [String.t()]
  def files(directory) do
    case run(["ls-files", "--cached", "--others", "--exclude-standard", "-z"], directory, nil) do
      {:ok, listed} -> String.split(listed, <<0>>, trim: true)
      {:error, _not_a_checkout} -> []
    end
  end

  @doc """
  Pushes `HEAD` of `directory` to `branch` on Symphony (`origin`), with no hook of the repository's,
  in parts when it is larger than one request (see the moduledoc). `opts`: `:max_bytes`, the most
  one push carries (`TransferLimits.body_max_bytes/0` by default).
  """
  @spec push_branch(Path.t(), String.t(), run_token(), keyword()) :: {:ok, String.t()} | {:error, String.t()}
  def push_branch(directory, branch, read_run_token, opts \\ []) do
    max_bytes = Keyword.get(opts, :max_bytes, TransferLimits.body_max_bytes())

    with {:ok, sent} <- push_parts(directory, branch, read_run_token, max_bytes) do
      push = run(["push", "--no-verify", "origin", "HEAD:refs/heads/#{branch}"], directory, read_run_token)
      with {:ok, output} <- push, do: {:ok, sent <> output}
    end
  end

  @typedoc "What taking GitHub's branch in did: nothing to take, taken, or left out for the files that conflict."
  @type taken :: :current | :taken | {:conflict, [String.t()]}

  @doc """
  Takes `origin/<branch>`, the branch as GitHub holds it, into the branch checked out in `directory`,
  as the clone last fetched it: a fast-forward or a merge commit. A merge that conflicts is undone, and
  the branch stays as it was. Without it the push is refused as not a fast-forward.
  """
  @spec take_origin_branch(Path.t(), String.t()) :: taken()
  def take_origin_branch(directory, branch) do
    origin = "refs/remotes/origin/#{branch}"

    with {:ok, _sha} <- run(["rev-parse", "--verify", "--quiet", origin], directory, nil),
         {:error, _behind} <- run(["merge-base", "--is-ancestor", origin, "HEAD"], directory, nil) do
      merge_origin_branch(directory, branch, origin)
    else
      _absent_or_held -> :current
    end
  end

  @doc """
  Whether `origin/<branch>`, as the clone last fetched it, has commits the branch checked out in `directory`
  lacks and they merge with no conflict: what `take_origin_branch/2` would take. The checkout is not touched.
  """
  @spec takes_origin_branch?(Path.t(), String.t()) :: boolean()
  def takes_origin_branch?(directory, branch) do
    origin = "refs/remotes/origin/#{branch}"

    with {:ok, _sha} <- run(["rev-parse", "--verify", "--quiet", origin], directory, nil),
         {:error, _behind} <- run(["merge-base", "--is-ancestor", origin, "HEAD"], directory, nil) do
      match?({:ok, _tree}, run(["merge-tree", "--write-tree", "HEAD", origin], directory, nil))
    else
      _absent_or_held -> false
    end
  end

  @doc """
  The files that conflicted in the merges the branch checked out in `directory` made since `commit`, those
  still there: git merges
  each one's two parents again (`git merge-tree`), so it does not matter who made the merge or when. The checkout
  is not touched. Nil when they cannot be known: no `commit`, a branch that no longer holds it (a rebase), a merge
  git cannot make again, or no merge that conflicted in a file still there.
  """
  @spec conflicted_files(Path.t(), String.t() | nil) :: [String.t()] | nil
  def conflicted_files(_directory, nil), do: nil

  def conflicted_files(directory, commit) do
    with {_none, 0} <- run_once(["merge-base", "--is-ancestor", commit, "HEAD"], directory, nil),
         {merges, 0} <- run_once(["rev-list", "--first-parent", "--merges", "--parents", "#{commit}..HEAD"], directory, nil),
         files = merges |> String.split("\n", trim: true) |> Enum.map(&conflicts_of_merge(&1, directory)),
         false <- :unknown in files,
         [_ | _] = conflicted <- files |> List.flatten() |> Enum.uniq() |> Enum.filter(&File.exists?(Path.join(directory, &1))) do
      conflicted
    else
      _unknown -> nil
    end
  end

  # `git merge-tree` ends with 1 when the merge conflicts, and names the tree it wrote, then the files.
  defp conflicts_of_merge(merge, directory) do
    [_merge | parents] = String.split(merge)

    case run_once(["merge-tree", "--write-tree", "--name-only", "--no-messages", "-z" | parents], directory, nil) do
      {_tree, 0} -> []
      {named, 1} -> named |> String.split(<<0>>, trim: true) |> tl()
      {_refused, _status} -> :unknown
    end
  end

  defp merge_origin_branch(directory, branch, origin) do
    case run(["merge", "--no-verify", "--no-edit", "-m", "Merge GitHub's #{branch} into the run's branch", origin], directory, nil) do
      {:ok, _output} ->
        :taken

      {:error, _output} ->
        unmerged = run(["diff", "--name-only", "--diff-filter=U"], directory, nil)
        _aborted = run(["merge", "--abort"], directory, nil)
        {:conflict, with({:ok, files} <- unmerged, do: String.split(files, "\n", trim: true))}
    end
  end

  # Until the commits left fit one push, the longest run of them that fits goes to a part ref.
  defp push_parts(directory, branch, read_run_token, max_bytes, sent \\ "") do
    held = held(directory, branch)
    commits = commits(directory, held)

    if commits == [] or pack_bytes(directory, List.last(commits), held) <= max_bytes do
      {:ok, sent}
    else
      case longest_fitting(directory, commits, held, max_bytes) do
        nil -> {:error, too_large(directory, hd(commits), held, max_bytes)}
        commit -> push_part(directory, branch, read_run_token, max_bytes, sent, commit)
      end
    end
  end

  defp push_part(directory, branch, read_run_token, max_bytes, sent, commit) do
    case run(["push", "--no-verify", "origin", "#{commit}:#{GitEndpoint.part_ref(branch, commit)}"], directory, read_run_token) do
      {:ok, output} ->
        # The part is held by Symphony now: its objects aren't sent again.
        _recorded = System.cmd("git", GitConfigCommands.subcommand_args(["update-ref", local_part(branch, commit), commit]), cd: directory, stderr_to_stdout: true)
        push_parts(directory, branch, read_run_token, max_bytes, sent <> output)

      {:error, output} ->
        {:error, output}
    end
  end

  # What Symphony holds already: origin's branches, and the parts this run pushed.
  defp held(directory, branch) do
    {output, 0} = System.cmd("git", GitConfigCommands.subcommand_args(["for-each-ref", "--format=%(objectname)", "refs/remotes/origin/", local_part(branch, "")]), cd: directory)
    String.split(output, "\n", trim: true)
  end

  defp local_part(branch, commit), do: "refs/symphony-parts/#{branch}/#{commit}"

  # The commits HEAD has that Symphony doesn't, oldest first.
  defp commits(directory, held) do
    {output, 0} = System.cmd("git", GitConfigCommands.subcommand_args(["rev-list", "--reverse", "--topo-order", "HEAD", "--not" | held]), cd: directory)
    String.split(output, "\n", trim: true)
  end

  # The size of the pack a push of `commit` would send.
  defp pack_bytes(directory, commit, held) do
    revs = Path.join(System.tmp_dir!(), "symphony-push-revs-#{System.unique_integer([:positive])}")
    File.write!(revs, Enum.map_join([commit | Enum.map(held, &("^" <> &1))], &(&1 <> "\n")))

    try do
      {output, 0} = System.cmd("sh", ["-c", ~s(git pack-objects --stdout --revs --thin --delta-base-offset -q < "$0" | wc -c), revs], cd: directory)
      output |> String.trim() |> String.to_integer()
    after
      File.rm(revs)
    end
  end

  # The packs of longer runs are larger: the last commit whose pack fits.
  defp longest_fitting(directory, commits, held, max_bytes) do
    commits |> Enum.take_while(&(pack_bytes(directory, &1, held) <= max_bytes)) |> List.last()
  end

  defp too_large(directory, commit, held, max_bytes) do
    megabytes = div(pack_bytes(directory, commit, held), 1_000_000)

    "Commit #{String.slice(commit, 0, 12)} alone carries #{megabytes} MB of new objects, more than the #{div(max_bytes, 1_000_000)} MB one push " <>
      "to Symphony carries (Cloudflare refuses a request over 100 MB): keep large generated files out of the commit, or split it"
  end

  defp hide(output, nil), do: output
  defp hide(output, run_token), do: String.replace(output, run_token, "[run token]")
end
