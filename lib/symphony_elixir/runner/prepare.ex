defmodule SymphonyElixir.Runner.Prepare do
  @moduledoc """
  Sets up a remote run's workspace in its sandbox before the walk (`SymphonyElixir.Runner.Walk`):

    1. `clone`: `git clone` of the spec's `repo.git_url`, Symphony's smart-HTTP endpoint
       (`SymphonyElixir.RemoteRuns.GitEndpoint`), or `git fetch` when the sandbox already holds
       the clone (a run of the ticket that was stopped);
    2. `checkout`: the spec's branch, the sandbox's own when it has one (a stopped run's work is
       kept), else origin's, else a new one at `repo.base_commit`; a QA run's branch is always set
       to the head its pass verifies (`qa.head`), whatever the sandbox held; then the spec's
       `commit_identity` is written into the clone's config (`user.name`, `user.email`), with an
       empty `credential.helper` (no credential helper of the machine's runs): the
       sandbox user has no git identity, and the clone's config is read by every git command run
       in it, the agent's, the machine steps' and the runner's own, whatever their environment;
       last, when the spec says so (`repo.merge_base`: a ticket's branch behind the base that git
       merges cleanly), `repo.base_commit` is merged into the branch (a merge commit, never a
       rebase; aborted when it conflicts all the same);
    3. `runtimes`: `mise install` of the manifest toolchain's `runtimes`, then made the agent's
       (`SymphonyElixir.Runner.Runtimes.activate/2`) so its shell has them, with the agent's
       environment (`SymphonyElixir.AgentEnv`): the clone's own mise config never sees the run's
       tokens;
    When the spec carries `saved_work` (the ticket's work from a VM that no longer holds its sandbox, or that its sandbox
     here is older than), a clone the sandbox holds first drops its own work (`reset --hard`, `clean -d`, its branch
     deleted), then the save's commits are taken in before the checkout and its changes, untracked files and session put
     back after it (`SymphonyElixir.Runner.SavedWork`), before any merge; then origin's branch, when it moved on since
     the save, and the base are merged in, each left out when it conflicts or would overwrite a saved change.
    A merge left out is told on the ticket as a `note` naming the files it conflicts in (else git's own words). One that
     fails for any other reason, or whose abort fails, fails the clone step with git's output: a run that went on would
     work without commits its branch has on GitHub.
  4. `install` and `prepare`: the toolchain's commands, each in the workspace with those runtimes
       (`mise exec`), the way a machine step runs a command (`SymphonyElixir.Workspace.run_step_command/5`);
       `install`'s with the host's package cache (`SymphonyElixir.Runner.PackageCache`).

  5. the files attached to the ticket (the spec's `ticket_files`) are fetched beside the clone
       (`SymphonyElixir.Runner.TicketFiles`), right after it.

  Each part is reported as a setup step of the run as it begins and ends (`run.setup_step`: "Clone
  the repository", "Fetch the attached files", "Install the runtimes", "Install dependencies"; a part with nothing to do is
  none). Then it reports `run.prepared`. Every git command carries the run token as
  `-c http.extraHeader=Authorization: Bearer <token>`: never in the URL, never in `.git/config`,
  and never in what a failure answers.
  """

  alias SymphonyElixir.FailureCause
  alias SymphonyElixir.RemoteRuns.RunSpec
  alias SymphonyElixir.RepoManifest
  alias SymphonyElixir.RepoManifest.Toolchain
  alias SymphonyElixir.Runner.{Git, MemoryKills, PackageCache, ReportBuffer, RunApiClient, Runtimes, SavedWork}
  alias SymphonyElixir.Runner.{SecretRedaction, TicketFiles}
  alias SymphonyElixir.StepList.Inputs
  alias SymphonyElixir.Workspace

  @command_timeout_ms 1_800_000
  # The most of a failed setup step's output its report carries: its end.
  @error_max 2_000

  @typedoc "Why preparing stopped: the step that failed (`clone`, `checkout`, `ticket_files`, `runtimes`, `install`, `prepare`) and its output; a command's ends with the command and how it ended."
  @type failure :: {:error, String.t(), String.t()}

  @doc """
  Prepares the workspace for `spec` (the run spec as the runner reads it, string keys). Options:
  `workspace` (the clone's path, `default_workspace/0` by default), `run_token` (reads the token,
  `SymphonyElixir.Runner.Git.run_token_from_environment/0` by default), `report_buffer`,
  `command_runner` (runs a command of the run: command, workspace, timeout; for tests) and `git_command`
  (runs a git command as `SymphonyElixir.Runner.Git.run/3` does; for tests).
  """
  @spec run(map(), keyword()) :: :ok | failure()
  def run(spec, options) do
    workspace = Keyword.get(options, :workspace) || default_workspace()
    buffer = Keyword.get(options, :report_buffer, ReportBuffer)
    run_token = Keyword.get(options, :run_token, &Git.run_token_from_environment/0)
    git_command = Keyword.get(options, :git_command, &Git.run/3)
    git = git_runner(git_command, run_token)
    toolchain = toolchain(spec["manifest"])

    merging = %{
      list_files: &list_files(git_command.(&1, &2, run_token)),
      note: &ReportBuffer.append("note", %{text: &1}, nil, server: buffer)
    }

    download = Keyword.get(options, :saved_work_download, &RunApiClient.get_saved_work(&1, &2, RunApiClient))

    with :ok <- setup_step(buffer, "Clone the repository", true, fn -> clone({git, merging}, spec, workspace, download) end),
         :ok <- fetch_ticket_files(spec, workspace, buffer, options),
         :ok <- setup_step(buffer, "Install the runtimes", runtimes?(toolchain), fn -> install_runtimes(toolchain, workspace, options) end),
         :ok <- install_dependencies(spec, workspace, options) do
      _seq = ReportBuffer.append("run.prepared", %{run_id: spec["run_id"]}, nil, server: buffer)
      :ok
    end
  end

  @doc """
  Runs the manifest's `install` and `prepare` commands in `workspace`, reported as the setup step
  "Install dependencies": as a run is prepared, once the run took the base branch in, which may
  have changed what they read, and before the steps that check work which changed it (`dependency_files/2`,
  `SymphonyElixir.Runner.Walk`).
  """
  @spec install_dependencies(map(), Path.t(), keyword()) :: :ok | failure()
  def install_dependencies(spec, workspace, options) do
    toolchain = toolchain(spec["manifest"])
    buffer = Keyword.get(options, :report_buffer, ReportBuffer)
    setup_step(buffer, "Install dependencies", commands?(toolchain), fn -> install(toolchain, workspace, options) end)
  end

  @typedoc "What an install reads: each dependency manifest and lockfile of the workspace, with its content's digest."
  @type dependency_files :: %{optional(String.t()) => binary()}

  @doc """
  What an install in `workspace` reads now (`SymphonyElixir.StepList.Inputs.dependency_files/2`), committed or not.
  Two of them that differ are two installs.
  """
  @spec dependency_files(RepoManifest.t(), Path.t()) :: dependency_files()
  def dependency_files(manifest, workspace) do
    for file <- Inputs.dependency_files(manifest, Git.files(workspace)),
        {:ok, content} <- [File.read(Path.join(workspace, file))],
        into: %{},
        do: {file, :crypto.hash(:sha256, content)}
  end

  @doc """
  Makes `checkout`, another checkout of the repository beside the run's workspace (the base a QA pass compares its
  gallery with), ready to be built as a run's workspace is: `toolchain`'s runtimes, then its `install` and `prepare`
  commands, with the host's package cache. It is no setup step of the run, and the agent's shell keeps the run's
  own runtimes.
  """
  @spec prepare_checkout(Toolchain.t() | nil, Path.t(), keyword()) :: :ok | failure()
  def prepare_checkout(toolchain, checkout, options) do
    options = Keyword.put(options, :activate_runtimes, fn _runtimes -> :ok end)
    with :ok <- install_runtimes(toolchain, checkout, options), do: install(toolchain, checkout, options)
  end

  # A run of a ticket with no files leaves none of an earlier run's behind, and tells no step.
  defp fetch_ticket_files(spec, workspace, buffer, options) do
    attachments = spec["ticket_files"] || []
    folder = TicketFiles.folder(workspace, get_in(spec, ["ticket", "issue_id"]))
    download = Keyword.get(options, :ticket_file_download, &RunApiClient.get_ticket_file(&1, &2, RunApiClient))

    setup_step(buffer, "Fetch the attached files", attachments != [], fn ->
      with {:error, why} <- TicketFiles.sync(attachments, folder, download), do: {:error, "ticket_files", "The files attached to the ticket could not be put in place: " <> why}
    end)
  end

  defp clone({git, merging}, spec, workspace, download) do
    repo = spec["repo"]
    # Symphony sends saved work only when the sandbox holds no clone of the ticket's, or one older than the save (the
    # ticket went on in another VM since): the older clone's work gives way to the save's.
    saved = spec["saved_work"]
    older_clone? = saved != nil and File.dir?(Path.join(workspace, ".git"))

    with :ok <- clone_or_fetch(git, repo, workspace),
         :ok <- if(older_clone?, do: discard_older_work(git, repo, workspace), else: :ok),
         :ok <- restored(saved && SavedWork.restore_commits(saved, workspace, download)),
         :ok <- check_out(git, repo, get_in(spec, ["qa", "head"]), workspace),
         :ok <- clear_credential_helpers(git, workspace),
         :ok <- set_commit_identity(git, spec["commit_identity"], workspace),
         # The saved changes go back on the commit they were made on, before any merge: a merge that would overwrite
         # one of them is refused by git and left out, the change kept.
         :ok <- restored(saved && SavedWork.restore_files(saved, workspace, download)),
         :ok <- take_origin_branch({git, merging}, repo, get_in(spec, ["qa", "head"]), workspace),
         do: merge_base({git, merging}, repo, workspace)
  end

  # A sandbox kept from an earlier run, and a save put back, hold the branch as that run left it, while the branch may
  # have moved on GitHub since (its Update branch merged the base in, a person pushed): Symphony's clone caught up
  # with it before the dispatch, so `origin/<branch>` holds it. The run takes it in, a fast-forward or a merge commit,
  # or its push is refused as not a fast-forward with no way past it from the sandbox. A merge that conflicts, or
  # would overwrite a change, is aborted, the branch stays as it was and the ticket is told; the walk asks the agent
  # to settle it before the push (`SymphonyElixir.Runner.Walk`). A QA run checks out the head it verifies, and takes
  # nothing.
  defp take_origin_branch({git, merging}, %{"branch" => branch}, nil, workspace) do
    origin = "refs/remotes/origin/#{branch}"

    with :ok <- git.(["rev-parse", "--verify", "--quiet", origin], workspace, "checkout"),
         {:error, _step, _not_in_branch} <- git.(["merge-base", "--is-ancestor", origin, "HEAD"], workspace, "checkout") do
      message = "Merge GitHub's #{branch} into the run's branch"
      merge_or_leave({git, merging}, ["--no-edit", "-m", message, origin], {"origin/#{branch}", branch}, workspace)
    else
      _none_or_held -> :ok
    end
  end

  defp take_origin_branch(_merger, _repo, _qa_head, _workspace), do: :ok

  # No hook of the repository's runs. A merge that conflicts, or that git refused to start as it would overwrite a
  # change not committed, leaves the branch as it was, and the ticket is told why: the files it conflicts in, else
  # git's own words. A conflicting merge is aborted; an abort that fails leaves the clone half merged. That, and a
  # merge that failed for any other reason (a full disk, a broken clone), fails the clone step with git's output.
  defp merge_or_leave({git, merging}, args, {merged, branch}, workspace) do
    case git.(["merge", "--no-verify" | args], workspace, "checkout") do
      :ok ->
        :ok

      {:error, _step, output} ->
        cause = merge_failure_cause(merging, List.last(args), output, workspace)

        with :ok <- abort_merge(git, workspace), {:left_out, why} <- cause do
          _seq = merging.note.("#{merged} was not merged into #{branch}: #{why}")
          :ok
        else
          :failed -> {:error, "clone", "#{merged} could not be merged into #{branch}: #{output}"}
          {:error, _step, _output} = abort_failed -> abort_failed
        end
    end
  end

  defp merge_failure_cause(merging, commit, output, workspace) do
    case merging.list_files.(["diff", "--name-only", "-z", "--diff-filter=U"], workspace) do
      [_ | _] = conflicting ->
        {:left_out, "it conflicts in " <> Enum.join(conflicting, ", ")}

      [] ->
        git_words = output |> String.trim() |> SecretRedaction.last_characters(@error_max)
        if overwrites_changes?(merging, commit, workspace), do: {:left_out, git_words}, else: :failed
    end
  end

  # Whether the merge of `commit` would overwrite what is not committed: a file the commit's side changed is changed or
  # not tracked here. With anything staged git starts no merge commit at all.
  defp overwrites_changes?(merging, commit, workspace) do
    list = &merging.list_files.(&1 ++ ["-z"], workspace)
    merged = list.(["diff", "--name-only", "--no-renames", "HEAD...#{commit}"])
    uncommitted = list.(["diff", "--name-only", "--no-renames", "HEAD"]) ++ list.(["ls-files", "--others", "--exclude-standard"])

    list.(["diff", "--name-only", "--cached"]) != [] or
      Enum.any?(uncommitted, fn file -> Enum.any?(merged, &same_place?(&1, file)) end)
  end

  # One file, or a file where the other side has a folder.
  defp same_place?(one, other), do: one == other or String.starts_with?(one, other <> "/") or String.starts_with?(other, one <> "/")

  defp list_files({:ok, listed}), do: String.split(listed, <<0>>, trim: true)
  defp list_files({:error, _unread}), do: []

  # Only a merge that started is aborted: one git refused to start left nothing to undo.
  defp abort_merge(git, workspace) do
    case git.(["rev-parse", "--verify", "--quiet", "MERGE_HEAD"], workspace, "clone") do
      :ok -> git.(["merge", "--abort"], workspace, "clone")
      {:error, _step, _no_merge} -> :ok
    end
  end

  # The older clone back to its last commit with nothing of its own beside it (ignored files, such as dependencies,
  # stay), and its branch gone, so the save's branch, or origin's, is the one checked out.
  defp discard_older_work(git, %{"branch" => branch}, workspace) do
    with :ok <- git.(["reset", "--quiet", "--hard"], workspace, "clone"),
         :ok <- git.(["clean", "--quiet", "--force", "-d"], workspace, "clone"),
         :ok <- git.(["checkout", "--quiet", "--detach"], workspace, "clone") do
      _deleted_or_absent = git.(["branch", "--quiet", "-D", branch], workspace, "clone")
      :ok
    end
  end

  defp restored(nil), do: :ok
  defp restored(:ok), do: :ok
  defp restored({:error, why}), do: {:error, "clone", "The saved work could not be put back: " <> why}

  # A ticket's branch behind the base is brought up to date before anything runs on it: Symphony
  # found at dispatch that git merges the base commit into it cleanly (`git merge-tree`) and sent
  # the base's manifest, so the runner makes that merge commit here. The run's pushes carry it. A merge that
  # conflicts all the same (the sandbox's own branch held work Symphony's clone did not) is aborted:
  # the branch stays as it was, and the ticket is told.
  defp merge_base({git, _merging} = merger, %{"merge_base" => true, "base_commit" => base_commit} = repo, workspace)
       when is_binary(base_commit) do
    if git.(["merge-base", "--is-ancestor", base_commit, "HEAD"], workspace, "checkout") == :ok do
      :ok
    else
      base = repo["base_branch"] || base_commit
      message = "Merge #{base} into #{repo["branch"]}"
      merge_or_leave(merger, ["--no-ff", "--no-edit", "-m", message, base_commit], {base, repo["branch"]}, workspace)
    end
  end

  defp merge_base(_merger, _repo, _workspace), do: :ok

  # Git authenticates with the run token's header alone. A helper the machine's git config names
  # (macOS's osxkeychain) can't reach the keychain from the sandbox and only adds an error and a
  # prompt to a refused push: an empty `credential.helper` in the clone's config resets the list.
  defp clear_credential_helpers(git, workspace), do: git.(["config", "credential.helper", ""], workspace, "checkout")

  defp install(toolchain, workspace, options) do
    with :ok <- run_commands("install", toolchain, workspace, options), do: run_commands("prepare", toolchain, workspace, options)
  end

  # A part of preparing reported as a setup step of the run (`SymphonyElixir.RemoteRuns.SetupSteps`):
  # `run.setup_step` as it begins and as it ends, done or failed with the end of its output. A part
  # with nothing to do (`does?` false) is no step.
  defp setup_step(_buffer, _step, false, fun), do: fun.()

  defp setup_step(buffer, step, true, fun) do
    started_at = now()
    report_step(buffer, %{step: step, state: "running", started_at: started_at})

    case fun.() do
      :ok ->
        report_step(buffer, %{step: step, state: "done", started_at: started_at, ended_at: now()})
        :ok

      {:error, _part, output} = failed ->
        error = SecretRedaction.last_characters(output, @error_max)
        report_step(buffer, %{step: step, state: "failed", started_at: started_at, ended_at: now(), error: error})
        failed
    end
  end

  defp report_step(buffer, payload), do: _seq = ReportBuffer.append("run.setup_step", payload, nil, server: buffer)

  defp now, do: DateTime.utc_now() |> DateTime.truncate(:millisecond) |> DateTime.to_iso8601()

  defp runtimes?(%Toolchain{runtimes: runtimes}), do: map_size(runtimes) > 0
  defp runtimes?(_toolchain), do: false

  defp commands?(toolchain), do: commands(toolchain, "install") != [] or commands(toolchain, "prepare") != []

  @doc """
  Where the clone goes when the caller names no workspace: the folder the sandbox names in
  `SYMPHONY_WORKSPACE` (a Linux sandbox's volume, which outlives its container), else `workspace`
  in the sandbox user's home folder.
  """
  @spec default_workspace() :: Path.t()
  def default_workspace do
    case System.get_env("SYMPHONY_WORKSPACE") do
      folder when folder in [nil, ""] -> Path.join(System.user_home!(), "workspace")
      folder -> folder
    end
  end

  @doc """
  Where a pass keeps `name` beside the clone `workspace`, never in it (`SymphonyElixir.Runner.QaEvidence`):
  the clone's parent folder, else, when the sandbox user may not write there, the user's home folder. A
  Linux sandbox's clone is at the root of its volume (`/work`), whose parent is the container's `/`.
  """
  @spec beside_workspace(Path.t(), String.t()) :: Path.t()
  def beside_workspace(workspace, name) do
    parent = workspace |> Path.expand() |> Path.dirname()

    case File.stat(parent) do
      {:ok, %File.Stat{access: access}} when access in [:read, :none] -> Path.join(System.get_env("HOME") || System.user_home!(), name)
      _writable_or_not_made_yet -> Path.join(parent, name)
    end
  end

  defp clone_or_fetch(git, repo, workspace) do
    if File.dir?(Path.join(workspace, ".git")) do
      # `origin` is the first run's URL, which is per run: this run's token is refused there.
      with :ok <- git.(["remote", "set-url", "origin", repo["git_url"]], workspace, "clone"),
           :ok <- git.(["fetch", "--prune", "origin"], workspace, "clone") do
        fetch_base(git, repo, workspace)
      end
    else
      :ok = File.mkdir_p(Path.dirname(workspace))

      with :ok <- git.(["clone", repo["git_url"], workspace], Path.dirname(workspace), "clone"),
           do: fetch_base(git, repo, workspace)
    end
  end

  # `origin/<base>` is the base as Symphony last fetched it from GitHub (its clone's remote-tracking
  # ref), not the clone's local branch, which no fetch moves. A clone that has none keeps the local one.
  # Every later fetch of the run's (the hand-over's, a tool's) takes it from there too: a plain fetch
  # would map the clone's local branch onto `origin/<base>` and move it back.
  defp fetch_base(git, %{"base_branch" => base_branch}, workspace) when is_binary(base_branch) do
    ref = "refs/remotes/origin/#{base_branch}"

    with :ok <- git.(["fetch", "--quiet", "origin", "+#{ref}:#{ref}"], workspace, "clone"),
         :ok <- git.(["config", "--replace-all", "remote.origin.fetch", "+refs/heads/*:refs/remotes/origin/*"], workspace, "clone"),
         :ok <- git.(["config", "--add", "remote.origin.fetch", "^refs/heads/#{base_branch}"], workspace, "clone") do
      git.(["config", "--add", "remote.origin.fetch", "+#{ref}:#{ref}"], workspace, "clone")
    end

    :ok
  end

  defp fetch_base(_git, _repo, _workspace), do: :ok

  defp check_out(git, %{"branch" => branch}, qa_head, workspace) when is_binary(qa_head),
    do: git.(["checkout", "--force", "-B", branch, qa_head], workspace, "checkout")

  defp check_out(git, %{"branch" => branch} = repo, nil, workspace) do
    cond do
      git.(["rev-parse", "--verify", "--quiet", "refs/heads/#{branch}"], workspace, "checkout") == :ok ->
        git.(["checkout", branch], workspace, "checkout")

      git.(["rev-parse", "--verify", "--quiet", "refs/remotes/origin/#{branch}"], workspace, "checkout") == :ok ->
        git.(["checkout", "-B", branch, "origin/#{branch}"], workspace, "checkout")

      true ->
        git.(["checkout", "-B", branch, repo["base_commit"]], workspace, "checkout")
    end
  end

  # With none in the spec, the clone keeps its own, else gets the default: no merge depends on the machine's.
  defp set_commit_identity(git, %{"name" => name, "email" => email}, workspace) do
    with :ok <- git.(["config", "user.name", name], workspace, "checkout"),
         do: git.(["config", "user.email", email], workspace, "checkout")
  end

  defp set_commit_identity(git, _none, workspace) do
    case git.(["config", "--local", "user.email"], workspace, "checkout") do
      :ok ->
        :ok

      {:error, _step, _none} ->
        %{name: name, email: email} = RunSpec.default_commit_identity()
        set_commit_identity(git, %{"name" => name, "email" => email}, workspace)
    end
  end

  # `mise install` runs in the clone, which holds the repository's own mise config: it runs as
  # every command of the run does, with the agent's environment (`SymphonyElixir.AgentEnv`), so
  # neither the run token nor the model credential reaches what the repository makes it run.
  defp install_runtimes(%Toolchain{runtimes: runtimes}, workspace, options) when map_size(runtimes) > 0 do
    runner = Keyword.get(options, :command_runner, &run_command/3)
    command = install_command(tools(runtimes))
    activate = Keyword.get(options, :activate_runtimes, &Runtimes.activate(&1, System.user_home!()))

    with {:ok, {_output, 0}} <- runner.(command, workspace, @command_timeout_ms),
         # The agent's own shell has them too (`SymphonyElixir.Runner.Runtimes`), as every check's command does.
         :ok <- activate.(runtimes) do
      :ok
    else
      {:error, detail} when is_binary(detail) -> {:error, "runtimes", detail}
      failed -> {:error, "runtimes", failure_output(command, failed)}
    end
  end

  defp install_runtimes(_toolchain, _workspace, _options), do: :ok

  @doc """
  The shell command that installs `tools` (`node@24`, ...) only when mise does not already have
  every one of them: a Linux host's runtime cache holds them as mise's system installs, and a
  `mise install` that finds a tool there rebuilds mise's system shims, root's, which the sandbox
  user cannot.
  """
  @spec install_command([String.t()]) :: String.t()
  def install_command(tools) do
    found = Enum.map_join(tools, " && ", &"mise where #{&1} >/dev/null 2>&1")
    "#{found} || mise install #{Enum.join(tools, " ")}"
  end

  defp run_commands(box, toolchain, workspace, options) do
    runner = Keyword.get(options, :command_runner, &run_command/3)
    run = fn command, prefix -> runner.(prefix <> in_runtimes(command, toolchain), workspace, @command_timeout_ms) end

    run_in_box =
      case box do
        "install" -> fn command -> PackageCache.run_install(workspace, &run.(command, &1)) end
        "prepare" -> &run.(&1, "")
      end

    toolchain
    |> commands(box)
    |> Enum.reduce_while(:ok, fn command, :ok ->
      case run_in_box.(command) do
        {:ok, {_output, 0}} -> {:cont, :ok}
        failed -> {:halt, {:error, box, failure_output(command, failed)}}
      end
    end)
  end

  # What the command printed, then how it ended: what is kept of a long output is its end.
  defp failure_output(command, {:ok, {output, status}}), do: ended(output, "`#{command}` exited with status #{status}")
  defp failure_output(command, {:timeout, output}), do: ended(output, "`#{command}` had not ended after #{div(@command_timeout_ms, 60_000)} minutes")
  defp failure_output(command, {:error, reason}), do: "`#{command}` could not run: #{FailureCause.describe(reason)}"

  defp ended(output, how), do: String.trim_leading(String.trim_trailing(output) <> "\n" <> how)

  defp run_command(command, workspace, timeout_ms),
    do: MemoryKills.run(fn -> Workspace.run_step_command(command, workspace, nil, %{}, timeout_ms) end)

  defp commands(nil, _box), do: []
  defp commands(%Toolchain{install: install}, "install"), do: Enum.map(install, & &1["run"])
  defp commands(%Toolchain{prepare: prepare}, "prepare"), do: Enum.map(prepare, & &1["run"])

  @doc """
  `command` run with the runtimes of the manifest `toolchain` and the ones `added` during the run
  (`SymphonyElixir.Runner.Runtimes.added/1`; an added version wins) (`mise exec <tool>@<version> … --
  sh -c <command>`), as every command of the run runs; `command` itself when there are none.
  """
  @spec in_runtimes(String.t(), Toolchain.t() | nil, %{optional(String.t()) => String.t()}) :: String.t()
  def in_runtimes(command, toolchain, added \\ %{}) do
    case Map.merge(runtimes_of(toolchain), added) do
      runtimes when map_size(runtimes) > 0 -> Enum.join(["mise", "exec" | tools(runtimes)] ++ ["--", "sh", "-c", shell_quote(command)], " ")
      _none -> command
    end
  end

  @doc "The runtimes the manifest `toolchain` declares (name -> version); none without one."
  @spec runtimes_of(Toolchain.t() | nil) :: %{optional(String.t()) => String.t()}
  def runtimes_of(%Toolchain{runtimes: runtimes}), do: runtimes
  def runtimes_of(_toolchain), do: %{}

  @typedoc "The version of each runtime added during the run, by its name."
  @type added_runtimes :: %{optional(String.t()) => String.t()}

  @typedoc "Runs a shell command as `SymphonyElixir.Workspace.run_step_command/5` does: command, directory, worker host, env, timeout."
  @type step_command :: (String.t(), Path.t(), nil, map(), pos_integer() -> Runtimes.command_result())

  @doc """
  How every command the runner runs for the run runs, whoever asks for it (a machine step of the
  walk, the agent's `run_tests` and `run_checks`): in its directory with the runtimes of the
  manifest `toolchain` and the ones added during the run (`in_runtimes/3`, read at each command, so a
  runtime added a moment ago is there), as the setup steps run theirs, and with the agent's
  environment plus the command's own `env` (`run`, `SymphonyElixir.Workspace.run_step_command/5`
  by default), so the tool homes (`SymphonyElixir.Runner.ToolHomes`) and the run's services'
  addresses reach it; one that failed for the sandbox's memory says so
  (`SymphonyElixir.Runner.MemoryKills`). Answers a runner of the shape `t:SymphonyElixir.TestRunner.command_runner/0`.
  `added` reads the runtimes added so far (default `SymphonyElixir.Runner.Runtimes.added/1`), and `agent_socket` is the
  host agent's, which says what of the host's memory is guaranteed to the run.
  """
  @spec command_runner(Toolchain.t() | nil, step_command(), (-> added_runtimes()), Path.t() | nil) ::
          SymphonyElixir.TestRunner.command_runner()
  def command_runner(toolchain, run \\ &Workspace.run_step_command/5, added \\ &Runtimes.added/0, agent_socket \\ nil) do
    fn command, directory, env, timeout_ms ->
      command_in_runtimes = in_runtimes(command, toolchain, added.())
      run_command = fn -> run.(command_in_runtimes, directory, nil, env, timeout_ms) end
      MemoryKills.run(run_command, agent_socket: agent_socket)
    end
  end

  @doc "The first toolchain of the manifest `document` a spec carries, nil when it has none or is not one."
  @spec toolchain(map() | nil) :: Toolchain.t() | nil
  def toolchain(document) when is_map(document) do
    case RepoManifest.from_document(document) do
      {:ok, %RepoManifest{toolchains: [toolchain | _rest]}} -> toolchain
      _none -> nil
    end
  end

  def toolchain(_none), do: nil

  defp tools(runtimes), do: runtimes |> Enum.sort() |> Enum.map(fn {tool, version} -> "#{tool}@#{version}" end)

  defp shell_quote(text), do: "'" <> String.replace(text, "'", "'\\''") <> "'"

  # Git with the run token (`SymphonyElixir.Runner.Git`); a failure names the step it failed in.
  defp git_runner(git_command, run_token) do
    fn args, directory, step ->
      case git_command.(args, directory, run_token) do
        {:ok, _output} -> :ok
        {:error, output} -> {:error, step, output}
      end
    end
  end
end
