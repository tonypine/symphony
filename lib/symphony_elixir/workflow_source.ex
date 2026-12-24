defmodule SymphonyElixir.WorkflowSource do
  @moduledoc """
  Resolves where a repo's `WORKFLOW.md` is read from.

  With `workflow_source: ref` (the default) the workflow is read from the fetched
  remote base branch (`origin/<base_branch>`) of the git checkout that holds the
  configured workflow file, so uncommitted or unpulled edits in that checkout never
  reach a run. The committed content is copied into a snapshot under the Symphony
  state root, and the running app watches that snapshot's folder (`watch_dir/1`).

  A workflow whose body has a `{% render "playbook" %}` line takes its instruction
  files from the same ref, and the snapshot holds the expanded text (see
  `SymphonyElixir.Workflow.assemble/2`). So neither the checkout nor a run's own
  branch can change the prompt: an instruction change reaches runs once it is merged
  into the base branch.

  The snapshot is only replaced with content that parses and whose prompts render
  (`SymphonyElixir.WorkflowPreview.render_faults/2`, a sample ticket with every variable
  Symphony supplies), so a missing or invalid `WORKFLOW.md` on the ref, or one that names a
  variable or a partial Symphony does not know, logs an error and keeps the last known good
  workflow. A `WORKFLOW.md` that does not render because the running build is behind it
  (`SymphonyElixir.InstructionsHold`) is not broken: it is taken, and its tickets wait for the
  build. With no last good one to keep, a first `WORKFLOW.md` that does not render is taken with
  its error, and its runs are held (`SymphonyElixir.WorkflowRenderHold`). The error is kept next to the snapshot until the ref loads again, so
  `GET /api/v1/repos` reports it even across a restart (see `ref_error/1`).

  With `workflow_source: local`, or when the workflow file is not inside a git
  checkout, the configured file is read directly. The configured file is also read
  directly, with a warning, while no snapshot has been written yet, for example in
  a checkout with no `origin` remote or no resolvable base branch ref. Once the ref
  resolves and the first snapshot is written, the repo's workflow store switches to
  the snapshot without a restart.

  A repo with `workspace.source` has no checkout of the engineer's: its workflow is
  read from Symphony's own clone (see `SymphonyElixir.ManagedClone`), which
  `refresh_all/1` makes at startup when it is missing. A refresh while that clone is
  not there reads nothing and keeps the snapshot.

  The snapshot is refreshed at startup (`refresh_all/1`), at every dispatch after its
  fetch (`SymphonyElixir.Workspace`), and when GitHub delivers a push to the repo's
  base branch or a pull request merged into it (`SymphonyElixir.RemoteRuns.BasePush`),
  so a `WORKFLOW.md` merged into the base reaches the next dispatch with no restart
  and no poll. A snapshot that changed releases the tickets held for the one before
  (`SymphonyElixir.WorkflowRenderHold.release_repo/1`).
  """

  require Logger

  alias SymphonyElixir.Config.{Cache, SystemSchema}
  alias SymphonyElixir.{InstructionsHold, ManagedClone, Paths, Workflow, WorkflowPreview, WorkflowRenderHold, Workspace}
  alias SymphonyElixir.Playbook.Assembly
  alias SymphonyElixir.Repo.{Fetcher, FetchLog}

  @default_branch_refs ["origin/HEAD", "origin/main", "origin/master"]

  @architecture_path ".symphony/architecture.md"

  @type refresh_result :: :ok | :unchanged | :skipped | {:error, term()}

  @doc """
  `repo`'s architecture map, `.symphony/architecture.md` beside its `WORKFLOW.md`: what the software
  is made of, what it does not have and how its main flows go, for a reader that cannot read the
  code (`SymphonyElixir.Conductor`). It is read where the workflow is: from the fetched base branch
  of the workflow's checkout, or from the folder of the file for a repo read from its local file.
  Nil when the repo has no map, the map is blank or it cannot be read.
  """
  @spec architecture(SystemSchema.Repo.t()) :: String.t() | nil
  def architecture(%SystemSchema.Repo{} = repo) do
    local_path = SystemSchema.repo_workflow_path(repo)

    read =
      case ref_checkout(repo, local_path) do
        {:ok, checkout} -> architecture_at_ref(repo, checkout, Path.relative_to(Path.dirname(local_path), checkout))
        :local -> File.read(Path.join(Path.dirname(local_path), @architecture_path))
      end

    with {:ok, text} <- read,
         text when text != "" <- String.trim(text) do
      text
    else
      _ -> nil
    end
  end

  defp architecture_at_ref(repo, checkout, workflow_dir) do
    with {:ok, ref} <- base_ref(repo, checkout) do
      path = if workflow_dir == ".", do: @architecture_path, else: Path.join(workflow_dir, @architecture_path)
      git_show(checkout, "#{ref}:#{path}")
    end
  end

  @doc """
  Returns the path the workflow loaders read for `repo`: the ref snapshot once one
  has been written, otherwise the configured file.
  """
  @spec read_path(SystemSchema.Repo.t()) :: Path.t()
  def read_path(%SystemSchema.Repo{} = repo) do
    local_path = SystemSchema.repo_workflow_path(repo)

    with {:ok, _checkout} <- ref_checkout(repo, local_path),
         snapshot = snapshot_path(repo, local_path),
         true <- File.regular?(snapshot) do
      snapshot
    else
      _ -> local_path
    end
  end

  @doc """
  The folder in Symphony's state that holds `repo`'s workflow snapshot, made when missing so a
  watcher can start before the first snapshot lands; nil for a repo read from its local file, whose
  folder is a checkout's and is never watched.
  """
  @spec watch_dir(SystemSchema.Repo.t()) :: Path.t() | nil
  def watch_dir(%SystemSchema.Repo{} = repo) do
    local_path = SystemSchema.repo_workflow_path(repo)

    case ref_checkout(repo, local_path) do
      {:ok, _checkout} ->
        dir = Path.dirname(snapshot_path(repo, local_path))
        File.mkdir_p!(dir)
        dir

      :local ->
        nil
    end
  end

  @doc """
  Why the repo's `WORKFLOW.md` on the ref did not load at the last refresh, while
  the last known good snapshot is kept, or nil.
  """
  @spec ref_error(SystemSchema.Repo.t()) :: term() | nil
  def ref_error(%SystemSchema.Repo{} = repo) do
    local_path = SystemSchema.repo_workflow_path(repo)

    with {:ok, _checkout} <- ref_checkout(repo, local_path),
         {:ok, binary} <- File.read(ref_error_path(snapshot_path(repo, local_path))) do
      :erlang.binary_to_term(binary, [:safe])
    else
      _ -> nil
    end
  rescue
    ArgumentError -> nil
  end

  @doc """
  Copies the committed `WORKFLOW.md` from the remote base branch into the repo's
  snapshot. `:skipped` for a repo read from its local file, and for a `workspace.source`
  repo whose clone is not there yet.

  Options:

    * `:fetch` - run `git fetch origin` in the checkout first (default `false`).
    * `:fetched_repo` - a checkout already fetched for this dispatch; the fetch is
      skipped when it is the workflow checkout.
    * `:instructions_check` - replaces `SymphonyElixir.InstructionsHold.check/1`, asked when the
      prompts do not render.
  """
  @spec refresh(SystemSchema.Repo.t(), keyword()) :: refresh_result()
  def refresh(%SystemSchema.Repo{} = repo, opts \\ []) do
    result = refresh_from_ref(repo, opts)
    if result == :ok, do: WorkflowRenderHold.release_repo(repo.name)
    result
  end

  defp refresh_from_ref(repo, opts) do
    local_path = SystemSchema.repo_workflow_path(repo)

    case ref_checkout(repo, local_path) do
      {:ok, checkout} ->
        if managed_clone_missing?(repo, checkout) do
          :skipped
        else
          maybe_fetch(repo, checkout, opts)
          refresh_snapshot(repo, checkout, local_path, opts)
        end

      :local ->
        :skipped
    end
  end

  defp managed_clone_missing?(%SystemSchema.Repo{workspace: %{github: github}}, clone) when is_binary(github),
    do: not ManagedClone.cloned?(clone)

  defp managed_clone_missing?(_repo, _checkout), do: false

  @doc """
  Loads the workflow Symphony would use for `repo` at startup, without fetching or
  writing the snapshot: the committed `WORKFLOW.md` on the remote base branch when
  it parses and renders, otherwise the file `read_path/1` returns (the last good snapshot, or
  the configured file before the first one). One that does not render is loaded when there is no
  snapshot to keep, as startup does. It never asks GitHub whether the build is behind.
  """
  @spec load_for_check(SystemSchema.Repo.t()) :: {:ok, Workflow.loaded_workflow()} | {:error, term()}
  def load_for_check(%SystemSchema.Repo{} = repo) do
    local_path = SystemSchema.repo_workflow_path(repo)

    with {:ok, checkout} <- ref_checkout(repo, local_path),
         {:ok, _content, workflow} <- ref_workflow(repo, checkout, Path.relative_to(local_path, checkout)),
         true <- not File.regular?(snapshot_path(repo, local_path)) or WorkflowPreview.render_faults(workflow, repo.name) == [] do
      {:ok, workflow}
    else
      _ -> Workflow.load(read_path(repo))
    end
  end

  @doc """
  Refreshes every configured repo's snapshot without fetching, after cloning a
  `workspace.source` repo that has no clone yet.

  Returns `{:error, message}` naming the repo and git's error when such a clone
  cannot be made: the repo then has no `WORKFLOW.md` to read. The other repos are
  still refreshed. It runs before the run store starts, so it releases no held ticket: the
  orchestrator's first cycle does.
  """
  @spec refresh_all(SystemSchema.t()) :: :ok | {:error, String.t()}
  def refresh_all(%SystemSchema{repos: repos}) do
    repos
    |> Enum.map(fn repo ->
      with :ok <- clone_managed_repo(repo) do
        refresh_from_ref(repo, [])
        :ok
      end
    end)
    |> Enum.find(:ok, &match?({:error, _message}, &1))
  end

  defp clone_managed_repo(%SystemSchema.Repo{name: name, workspace: %{github: github, repo: clone}}) when is_binary(github) do
    case ManagedClone.sync(name, github, clone, fetch: false) do
      :ok ->
        :ok

      {:error, {:managed_clone_failed, _repo_key, {_step, reason}}} ->
        {:error,
         "Could not clone repo #{name} from #{ManagedClone.clone_url(github)} into #{clone}: " <>
           "#{ManagedClone.describe_reason(reason)}\nSymphony reads the repo's WORKFLOW.md from this clone, so it cannot start without it."}
    end
  end

  defp clone_managed_repo(_repo), do: :ok

  defp ref_checkout(%SystemSchema.Repo{workflow_source: "local"}, _local_path), do: :local

  # Never look above Symphony's own clone for a checkout, even before it exists.
  defp ref_checkout(%SystemSchema.Repo{workspace: %{github: github, repo: clone}}, _local_path) when is_binary(github),
    do: {:ok, clone}

  defp ref_checkout(%SystemSchema.Repo{}, local_path) do
    case git_checkout_root(Path.dirname(local_path)) do
      nil -> :local
      checkout -> {:ok, checkout}
    end
  end

  defp git_checkout_root(dir) do
    cond do
      File.exists?(Path.join(dir, ".git")) -> dir
      Path.dirname(dir) == dir -> nil
      true -> git_checkout_root(Path.dirname(dir))
    end
  end

  defp snapshot_path(%SystemSchema.Repo{name: name}, local_path) do
    Path.join([Paths.state_root(), "workflows", Workspace.safe_identifier(name), Path.basename(local_path)])
  end

  defp ref_error_path(snapshot), do: snapshot <> ".ref-error"

  defp maybe_fetch(repo, checkout, opts) do
    fetched_repo = Keyword.get(opts, :fetched_repo)

    if Keyword.get(opts, :fetch, false) and not same_checkout?(checkout, fetched_repo) do
      case FetchLog.record(repo.name, git_result(Fetcher.fetch_origin(checkout), ["fetch", "origin"])) do
        {:ok, _output} ->
          :ok

        {:error, reason} ->
          Logger.warning("Failed to fetch workflow checkout repo=#{repo.name} checkout=#{checkout} reason=#{inspect(reason)}; reading the last fetched ref")
      end
    end
  end

  defp same_checkout?(_checkout, nil), do: false
  defp same_checkout?(checkout, fetched_repo), do: Path.expand(fetched_repo) == checkout

  defp refresh_snapshot(repo, checkout, local_path, opts) do
    workflow_in_repo = Path.relative_to(local_path, checkout)
    snapshot = snapshot_path(repo, local_path)

    with {:ok, content, workflow} <- ref_workflow(repo, checkout, workflow_in_repo),
         {:render_error, nil, _content} <- {:render_error, find_render_error(repo, workflow, opts), content} do
      result = store_snapshot(repo, snapshot, content)
      File.rm(ref_error_path(snapshot))
      result
    else
      {:render_error, reason, content} ->
        # With no last good workflow to keep, the broken one is the only one there is: runs are held on it.
        if not File.regular?(snapshot), do: store_snapshot(repo, snapshot, content)
        keep_ref_error(repo, checkout, workflow_in_repo, snapshot, reason)

      {:error, reason} ->
        keep_ref_error(repo, checkout, workflow_in_repo, snapshot, reason)
    end
  end

  defp keep_ref_error(repo, checkout, workflow_in_repo, snapshot, reason) do
    log_refresh_error(repo, checkout, workflow_in_repo, snapshot, reason)
    {:error, reason}
  end

  # Renders each prompt of the workflow for a sample ticket: what does not render, or nil. One the
  # running build is behind on names what a newer build knows, so it is not broken.
  defp find_render_error(repo, workflow, opts) do
    with [_ | _] = faults <- WorkflowPreview.render_faults(workflow, repo.name),
         check = Keyword.get(opts, :instructions_check, &InstructionsHold.check/1),
         false <- match?({:ok, %{commit: _commit}}, check.(repo.name)) do
      {:workflow_unrenderable, Enum.join(faults, "; ")}
    else
      _renders_or_behind -> nil
    end
  end

  defp store_snapshot(repo, snapshot, content) do
    first_snapshot? = not File.regular?(snapshot)
    result = write_snapshot(snapshot, content)
    if first_snapshot?, do: switch_primary_store_to_snapshot(repo, snapshot)
    result
  end

  defp ref_workflow(repo, checkout, workflow_in_repo) do
    with {:ok, ref} <- base_ref(repo, checkout),
         {:ok, content} <- git_show(checkout, "#{ref}:#{workflow_in_repo}"),
         read_instructions = instructions_at_ref(checkout, ref, Path.dirname(workflow_in_repo)),
         {:ok, content} <- Workflow.assemble(content, read_instructions),
         {:ok, workflow} <- Workflow.parse_repo_workflow(content) do
      {:ok, content, workflow}
    end
  end

  # Reads a playbook's instruction files from the ref, never from the checkout's files.
  defp instructions_at_ref(checkout, ref, workflow_dir) do
    fn dir ->
      path = if workflow_dir == ".", do: dir, else: Path.join(workflow_dir, dir)

      with {:ok, listing} <- git_stdout(checkout, ["ls-tree", "-z", ref, "--", String.trim_trailing(path, "/") <> "/"]) do
        listing
        |> String.split("\0", trim: true)
        |> Enum.flat_map(&instruction_blob/1)
        |> read_at_ref(checkout, ref)
      end
    end
  end

  # Only regular files count, as on disk: a symlink (mode 120000) or a tree is skipped.
  defp instruction_blob(entry) do
    [mode, type, _sha, file] = String.split(entry, [" ", "\t"], parts: 4)
    name = Path.basename(file)

    if type == "blob" and mode != "120000" and Assembly.instruction_file?(name),
      do: [{name, file}],
      else: []
  end

  defp read_at_ref(files, checkout, ref) do
    Enum.reduce_while(files, {:ok, []}, fn {name, file}, {:ok, read} ->
      case git_show(checkout, "#{ref}:#{file}") do
        {:ok, body} -> {:cont, {:ok, [{name, body} | read]}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  # The primary workflow store follows the configured workflow path, which points at
  # the local file when no snapshot existed at boot. Other repos' stores resolve
  # `read_path/1` on every reload.
  defp switch_primary_store_to_snapshot(%SystemSchema.Repo{name: name}, snapshot) do
    if name == Application.get_env(:symphony_elixir, :primary_repo_name) do
      Workflow.set_workflow_file_path(snapshot)
    end
  end

  defp log_refresh_error(repo, checkout, workflow_in_repo, snapshot, reason) do
    if File.regular?(snapshot) do
      File.write(ref_error_path(snapshot), :erlang.term_to_binary(reason))
      Logger.error("Failed to load workflow from ref repo=#{repo.name} checkout=#{checkout} workflow=#{workflow_in_repo} reason=#{inspect(reason)}; keeping last known good workflow")
    else
      File.rm(ref_error_path(snapshot))

      Logger.warning(
        "Failed to load workflow from ref repo=#{repo.name} checkout=#{checkout} workflow=#{workflow_in_repo} reason=#{inspect(reason)}; reading the local workflow file until the ref resolves (set workflow_source: local to silence this)"
      )
    end
  end

  defp base_ref(%SystemSchema.Repo{base_branch: base_branch}, checkout) do
    candidates =
      case sanitize_branch(base_branch) do
        nil -> @default_branch_refs
        branch -> ["origin/#{branch}"]
      end

    case Enum.find(candidates, &ref_exists?(checkout, &1)) do
      nil -> {:error, {:workflow_ref_not_found, candidates}}
      ref -> {:ok, ref}
    end
  end

  defp sanitize_branch(branch) when is_binary(branch) do
    case String.trim(branch) do
      "origin/" <> name -> name
      "refs/heads/" <> name -> name
      name -> name
    end
  end

  defp sanitize_branch(_branch), do: nil

  defp ref_exists?(checkout, ref) do
    match?({:ok, _output}, git(checkout, ["rev-parse", "--verify", "--quiet", "--end-of-options", "#{ref}^{commit}"]))
  end

  defp write_snapshot(snapshot, content) do
    if File.read(snapshot) == {:ok, content} do
      :unchanged
    else
      File.mkdir_p!(Path.dirname(snapshot))
      tmp = "#{snapshot}.#{System.unique_integer([:positive])}.tmp"
      File.write!(tmp, content)
      File.rename!(tmp, snapshot)
      Cache.invalidate(snapshot)
      :ok
    end
  end

  defp git(checkout, args), do: git_result(Workspace.safe_git(["-C", checkout | args]), args)

  # The output becomes the snapshot, so it is stdout only; git's stderr goes in the error.
  defp git_show(checkout, object), do: git_stdout(checkout, ["show", object])

  defp git_stdout(checkout, args) do
    case Workspace.safe_git_stdout(["-C", checkout | args]) do
      {content, 0, _stderr} -> {:ok, content}
      {_content, status, stderr} -> git_result({stderr, status}, args)
    end
  end

  defp git_result({output, 0}, _args), do: {:ok, output}
  defp git_result({output, status}, args), do: {:error, {:git_failed, args, status, String.trim(output)}}
end
