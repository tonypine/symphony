defmodule SymphonyElixir.Runner.SavedWork do
  @moduledoc """
  A ticket's work as Symphony keeps it outside the sandbox, so the ticket can go on in another VM of the same system
  (`SymphonyElixir.RemoteRuns.SavedWork`). At the end of each of the ticket's runs, after its clone was left as the outcome
  asks (`SymphonyElixir.Runner.WorkspaceFacts`), the runner saves (`save/2`):

    * `commits.bundle`: the branch's commits Symphony's remote does not have, as a git bundle (a stopped run's, a push
      that was refused); none when it has them all;
    * `changes.patch`: what is changed and not committed, as a binary diff; none when nothing is;
    * `untracked.tar`: the files git does not track and does not ignore; none when there are none;
    * `session.jsonl`: the agent's Claude Code session file; none when the run reported no session, or its session holds
      no message of the conversation (Claude Code would not resume it);
    * `memory.tar`: the notes Claude Code keeps for the clone's folder (`memory/` beside the session files); none when
      it wrote none.

  The changes and untracked files are kept as they are: one that holds one of the run's secrets fails the save, naming
  the file, since the secret taken out would change the work put back (and a patch might no longer apply). The session
  and the notes do not hold the run's secrets either: the session is redacted as a report's transcript is, each note as
  a text, and a note that is not text and holds one fails the save, saying so
  (`SymphonyElixir.Runner.SecretRedaction.redact_file/2`).
  Both go back in the projects folder Claude Code names after the clone's path, so the agent resumes there (trial 4 of
  the VM plan: a session saved this way, finished or cut off in a tool call, resumes in another sandbox).

  Each piece is made in a folder of its own in the sandbox user's temporary folder, outside the clone, sent with its SHA-256 and
  deleted. The answer is what `work.saved` reports: the branch, its head, the session, and each piece's name, SHA-256 and size.

  A run placed on a VM that does not hold the ticket's sandbox restores it, in a clone made new (`restore_commits/3`
  before the branch is checked out, `restore_files/4` after): a piece whose SHA-256 differs stops the run's setup.
  """

  alias SymphonyElixir.Artifacts.Transcript
  alias SymphonyElixir.FailureCause
  alias SymphonyElixir.GitConfigCommands
  alias SymphonyElixir.Runner.{Prepare, SecretRedaction}

  @pieces ~w(commits.bundle changes.patch untracked.tar session.jsonl memory.tar)

  @typedoc "Sends a piece: its name, its file and its SHA-256."
  @type upload :: (String.t(), Path.t(), String.t() -> :ok | {:error, term()})
  @typedoc "Fetches a piece into a file: its name and the file."
  @type download :: (String.t(), Path.t() -> :ok | {:error, term()})
  @typedoc "A piece of saved work."
  @type piece :: %{required(String.t()) => String.t() | non_neg_integer()}

  @doc "The pieces saved work may have."
  @spec pieces() :: [String.t()]
  def pieces, do: @pieces

  @doc """
  Saves the work of the clone `clone` (`workspace`, `branch`, `base` and `session_id`, nil for none) with `upload`.
  Answers what `work.saved` reports, or why it could not.
  """
  @spec save(map(), upload()) :: {:ok, map()} | {:error, String.t()}
  def save(%{workspace: workspace} = clone, upload) do
    folder = Path.join(System.tmp_dir!(), "symphony-saved-work-#{System.unique_integer([:positive])}")
    File.mkdir_p!(folder)

    try do
      with {:ok, head} <- git(workspace, ["rev-parse", "HEAD"]),
           {:ok, made} <- make_pieces(clone, folder),
           {:ok, sent} <- send_pieces(made, upload) do
        {:ok, %{branch: clone.branch, head: head, session_id: if(File.exists?(Path.join(folder, "session.jsonl")), do: clone.session_id), pieces: sent}}
      end
    after
      File.rm_rf(folder)
    end
  end

  defp make_pieces(clone, folder) do
    makers = [
      {"commits.bundle", &bundle/2},
      {"changes.patch", &patch/2},
      {"untracked.tar", &untracked/2},
      {"session.jsonl", &session/2},
      {"memory.tar", &memory/2}
    ]

    Enum.reduce_while(makers, {:ok, []}, fn {name, make}, {:ok, made} ->
      path = Path.join(folder, name)

      case make.(clone, path) do
        :made -> {:cont, {:ok, made ++ [{name, path}]}}
        :none -> {:cont, {:ok, made}}
        {:error, why} -> {:halt, {:error, "#{name}: #{why}"}}
      end
    end)
  end

  # The branch's commits that its remote branch, else the base, does not have. A clone whose run ended before it made
  # the branch has none of them.
  defp bundle(%{workspace: workspace, branch: branch} = clone, path) when is_binary(branch) do
    if known?(workspace, "refs/heads/#{branch}"), do: bundle_past_known(clone, path), else: :none
  end

  defp bundle(_clone, _path), do: :none

  defp bundle_past_known(%{workspace: workspace, branch: branch} = clone, path) do
    known = Enum.find([remote(branch), remote(clone[:base])], &(&1 && known?(workspace, &1)))
    range = if known, do: ["^" <> known], else: []

    with {:ok, count} <- git(workspace, ["rev-list", "--count", "refs/heads/#{branch}" | range]) do
      if count == "0", do: :none, else: made(git(workspace, ["bundle", "create", path, "refs/heads/#{branch}" | range]))
    end
  end

  defp known?(workspace, ref), do: match?({:ok, _sha}, git(workspace, ["rev-parse", "--verify", "--quiet", ref]))

  defp remote(nil), do: nil
  defp remote(branch), do: "refs/remotes/origin/#{branch}"

  defp patch(%{workspace: workspace}, path) do
    with {:ok, diff} <- git(workspace, ["diff", "--binary", "HEAD"]),
         :ok <- without_secrets(String.split(diff, ~r/^(?=diff --git )/m, trim: true), &changed_file/1) do
      if diff == "", do: :none, else: written(File.write(path, diff <> "\n"))
    end
  end

  # A file's change, as `git diff` starts it: `diff --git a/<path> b/<path>`.
  defp changed_file(change), do: change |> String.split("\n", parts: 2) |> hd() |> String.split(" b/", parts: 2) |> List.last()

  defp untracked(%{workspace: workspace}, path) do
    with {:ok, listed} <- git(workspace, ["ls-files", "--others", "--exclude-standard", "-z"]) do
      case String.split(listed, <<0>>, trim: true) do
        [] -> :none
        files -> tar_untracked(workspace, files, path)
      end
    end
  end

  defp tar_untracked(workspace, files, path) do
    with :ok <- untracked_without_secrets(workspace, files), do: made(run("tar", ["-cf", path, "-C", workspace, "--" | files]))
  end

  defp untracked_without_secrets(workspace, files) do
    files
    |> Enum.reject(&File.dir?(Path.join(workspace, &1)))
    |> Enum.map(&{&1, File.read(Path.join(workspace, &1))})
    |> without_secrets(fn {file, _read} -> file end, fn
      {_file, {:ok, bytes}} -> SecretRedaction.check_work(bytes)
      {_file, {:error, reason}} -> {:error, "could not be read: #{:file.format_error(reason)}"}
    end)
  end

  # A change or a file that holds one of the run's secrets is not saved: taken out, the work put back would differ.
  defp without_secrets(parts, name, check \\ &SecretRedaction.check_work/1) do
    Enum.reduce_while(parts, :ok, fn part, :ok ->
      case check.(part) do
        :ok -> {:cont, :ok}
        {:error, why} -> {:halt, {:error, "#{name.(part)} #{why}"}}
      end
    end)
  end

  # A session with no message of the conversation (it ended before its prompt was written) is not
  # saved: Claude Code answers a resume of it with "No conversation found" (SY-132), so the next run
  # starts a new session instead.
  defp session(%{workspace: workspace, session_id: session_id}, path) when is_binary(session_id) do
    with {:ok, found} <- Transcript.locate(:claude, workspace, session_id, nil),
         true <- conversation?(found) do
      redacted_copy(found, path, :transcript)
    else
      _none -> :none
    end
  end

  defp session(_clone, _path), do: :none

  defp conversation?(session_file) do
    session_file
    |> File.stream!()
    |> Enum.any?(fn line ->
      match?({:ok, %{"type" => type}} when type in ["user", "assistant"], Jason.decode(line))
    end)
  end

  defp memory(%{workspace: workspace}, path) do
    folder = Path.join(project_folder(workspace), "memory")
    if File.dir?(folder), do: redacted_tar(folder, path), else: :none
  end

  # The notes are redacted into a copy beside the piece, which is what is put in the tar.
  defp redacted_tar(folder, path) do
    copy = Path.join(Path.dirname(path), "memory")

    with :ok <- redacted_tree(folder, copy), do: made(run("tar", ["-cf", path, "-C", Path.dirname(copy), "memory"]))
  end

  defp redacted_tree(from, to) do
    File.mkdir_p!(to)

    from
    |> Path.join("**")
    |> Path.wildcard(match_dot: true)
    |> Enum.reject(&File.dir?/1)
    |> Enum.reduce_while(:ok, fn source, :ok ->
      relative = Path.relative_to(source, from)
      target = Path.join(to, relative)
      File.mkdir_p!(Path.dirname(target))

      case redacted_copy(source, target, :text) do
        :made -> {:cont, :ok}
        {:error, why} -> {:halt, {:error, "#{relative}: #{why}"}}
      end
    end)
  end

  defp redacted_copy(source, target, kind) do
    with {:ok, bytes} <- read(source),
         {:ok, clean} <- SecretRedaction.redact_file(bytes, kind),
         do: written(File.write(target, clean))
  end

  defp read(source) do
    case File.read(source) do
      {:ok, bytes} -> {:ok, bytes}
      {:error, reason} -> {:error, "it could not be read: #{:file.format_error(reason)}"}
    end
  end

  # The folder Claude Code keeps a working directory's sessions and notes in.
  defp project_folder(workspace), do: workspace |> then(&Transcript.session_path(:claude, &1, "x")) |> Path.dirname()

  defp send_pieces(made, upload) do
    Enum.reduce_while(made, {:ok, []}, fn {name, path}, {:ok, sent} ->
      sha256 = sha256(path)

      case upload.(name, path, sha256) do
        :ok -> {:cont, {:ok, sent ++ [%{"name" => name, "sha256" => sha256, "bytes" => File.stat!(path).size}]}}
        {:error, reason} -> {:halt, {:error, "#{name} could not be sent: #{FailureCause.describe(reason)}"}}
      end
    end)
  end

  @doc """
  Takes the saved work's commits into the new clone at `workspace`, before its branch is checked out: the branch then holds
  them. `saved` is the spec's `saved_work`.
  """
  @spec restore_commits(map(), Path.t(), download()) :: :ok | {:error, String.t()}
  def restore_commits(%{"branch" => branch} = saved, workspace, download) do
    case piece(saved, "commits.bundle") do
      nil ->
        :ok

      piece ->
        with {:ok, path} <- fetched(piece, workspace, download),
             {:ok, _fetched} <- git(workspace, ["fetch", "--quiet", path, "+refs/heads/#{branch}:refs/heads/#{branch}"]) do
          File.rm(path)
          :ok
        end
    end
  end

  @doc """
  Puts the saved work's uncommitted changes, untracked files and session file back, once the branch is checked out:
  the session where Claude Code looks for it in `workspace`.
  """
  @spec restore_files(map(), Path.t(), download()) :: :ok | {:error, String.t()}
  def restore_files(saved, workspace, download) do
    with :ok <- restore(saved, "changes.patch", workspace, download, &git_ok(workspace, ["apply", "--binary", "--whitespace=nowarn", &1])),
         :ok <- restore(saved, "untracked.tar", workspace, download, &made(run("tar", ["-xf", &1, "-C", workspace]))),
         :ok <- restore(saved, "session.jsonl", workspace, download, &put_session(saved, workspace, &1)),
         do: restore(saved, "memory.tar", workspace, download, &put_memory(workspace, &1))
  end

  defp restore(saved, name, workspace, download, apply) do
    with %{} = piece <- piece(saved, name),
         {:ok, path} <- fetched(piece, workspace, download) do
      result = apply.(path)
      File.rm(path)
      applied(name, result)
    else
      nil -> :ok
      {:error, _why} = error -> error
    end
  end

  defp applied(_name, :made), do: :ok
  defp applied(name, {:error, why}), do: {:error, "#{name}: #{why}"}

  defp put_session(%{"session_id" => session_id}, workspace, path) when is_binary(session_id) do
    target = Transcript.session_path(:claude, workspace, session_id)
    File.mkdir_p!(Path.dirname(target))
    written(File.cp(path, target))
  end

  defp put_session(_saved, _workspace, _path), do: {:error, "the saved work names no session for its session file"}

  defp put_memory(workspace, path) do
    folder = project_folder(workspace)
    File.mkdir_p!(folder)
    made(run("tar", ["-xf", path, "-C", folder]))
  end

  defp piece(saved, name), do: Enum.find(saved["pieces"] || [], &(&1["name"] == name))

  # The piece in a file beside the clone (`Prepare.beside_workspace/2`), once its SHA-256 is the one saved.
  defp fetched(%{"name" => name, "sha256" => sha256}, workspace, download) do
    path = Prepare.beside_workspace(workspace, ".saved-work-" <> name)

    with {:download, :ok} <- {:download, download.(name, path)},
         {:sha256, ^sha256} <- {:sha256, sha256(path)} do
      {:ok, path}
    else
      {:download, {:error, reason}} ->
        {:error, "#{name} could not be fetched: #{FailureCause.describe(reason)}"}

      {:sha256, _other} ->
        File.rm(path)
        {:error, "#{name} is not the piece saved: its SHA-256 differs"}
    end
  end

  defp sha256(path), do: path |> File.stream!(65_536) |> Enum.reduce(:crypto.hash_init(:sha256), &:crypto.hash_update(&2, &1)) |> :crypto.hash_final() |> Base.encode16(case: :lower)

  # A diff it prints runs no driver the clone's config names (`GitConfigCommands.subcommand_args/1`).
  defp git(workspace, args), do: run("git", GitConfigCommands.subcommand_args(["-C", workspace | args]), "git " <> hd(args))
  defp git_ok(workspace, args), do: made(git(workspace, args))

  defp run(command, args), do: run(command, args, command <> " " <> hd(args))

  defp run(command, args, named) do
    case System.cmd(command, args, stderr_to_stdout: true) do
      {output, 0} -> {:ok, String.trim(output)}
      {output, status} -> {:error, "#{named} exited #{status}: #{String.slice(String.trim(output), 0, 500)}"}
    end
  end

  defp made({:ok, _output}), do: :made
  defp made({:error, _why} = error), do: error

  defp written(result), do: if(result == :ok, do: :made, else: {:error, "the file could not be written: #{FailureCause.describe(result)}"})
end
