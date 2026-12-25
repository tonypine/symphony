defmodule SymphonyElixir.RemoteRuns.SavedWork do
  @moduledoc """
  A ticket's work, saved by its runner at the end of each of its runs (`SymphonyElixir.Runner.SavedWork`) and kept by
  Symphony outside every clone, under `saved-work/<repo_key>/<issue_id>/<run_id>/` of its state folder: so the ticket goes on
  in another VM of the same system when the VM that held its sandbox is replaced or gone.

  The runner sends each piece first (`put_piece/4`, `PUT /run-api/:run_id/saved_work/:piece`), with its SHA-256, then reports
  `work.saved` naming them. `keep/2` checks every piece it names is there with that SHA-256, writes `saved.json` and removes
  every older save of the ticket. A save that failed is the runner's `work.save_failed`, with why, on the ticket.

  The session file in a save may be the only copy of its run's session (a runner killed before it sent it), so no save is
  removed before its session is on the ticket (`file_session/3`, `SymphonyElixir.RemoteRuns.SessionTranscripts.file_saved/2`).

  A run placed on a host of the same system as the save gets it in its spec (`for_run/4`) when the host's last report does
  not list the ticket's sandbox, or when the save was made on another host: the sandbox the host holds is then older than
  the save (the ticket went from A to B and back to A): its runner fetches the pieces (`piece_path/2`) and puts them back. Whether its agent goes on in
  the saved session or starts a new one from the saved work and the ticket's record is decided in one place,
  `continuation/1`.
  """

  require Logger

  alias SymphonyElixir.FailureCause
  alias SymphonyElixir.Infrastructure.{Host, Store}
  alias SymphonyElixir.Paths
  alias SymphonyElixir.PhaseSteps.LocalSink
  alias SymphonyElixir.RemoteRuns.{Places, RunSpec, SessionTranscripts}

  @pieces ~w(commits.bundle changes.patch untracked.tar session.jsonl memory.tar)
  @manifest "saved.json"
  # The manifest of an older save that stays only for its session, which is not on the ticket yet: never put back.
  @superseded_manifest "superseded.json"
  @session_piece "session.jsonl"

  @typedoc "The ticket a run works for, with whatever else the caller holds of it."
  @type ticket :: %{required(:repo_key) => String.t(), required(:issue_id) => String.t(), optional(atom()) => term()}

  @typedoc "A save as kept: the run that made it, its system, branch, head and session, and its pieces."
  @type saved :: %{required(String.t()) => term()}

  @doc "Where Symphony keeps the tickets' saved work."
  @spec root() :: Path.t()
  def root, do: Application.get_env(:symphony_elixir, :saved_work_root) || Path.join(Paths.state_root(), "saved-work")

  @doc """
  Keeps the file `received` as piece `name` of the work of run `run_id`, when its SHA-256 is `sha256`; the file is moved, or
  removed when it is refused. `:unknown_run` for a run with no ticket, `:unknown_piece` for a name that is no piece,
  `:sha256_differs` for a file that is not the one sent, `:save_too_large` when the run's pieces with it would pass
  `max_bytes/0`.
  """
  @spec put_piece(String.t(), String.t(), Path.t(), String.t()) ::
          :ok | {:error, :unknown_run | :unknown_piece | :sha256_differs | :save_too_large}
  def put_piece(run_id, name, received, sha256) do
    with {:ok, folder} <- run_folder(run_id),
         :ok <- known(name),
         ^sha256 <- digest_file(received),
         :ok <- keep_within_max(run_id, folder, name, received) do
      :ok
    else
      sha when is_binary(sha) ->
        File.rm(received)
        {:error, :sha256_differs}

      {:error, _reason} = error ->
        File.rm(received)
        error
    end
  end

  @doc "The most a run's save may hold, its pieces together: 8 GB; a test sets less."
  @spec max_bytes() :: pos_integer()
  def max_bytes, do: Application.get_env(:symphony_elixir, :saved_work_max_bytes, 8 * 1_073_741_824)

  # The check and the move are one step per run: pieces received at once never pass the most together.
  defp keep_within_max(run_id, folder, name, received) do
    :global.trans({{__MODULE__, run_id}, self()}, fn ->
      with :ok <- within_max(folder, name, received) do
        File.mkdir_p!(folder)
        File.rename!(received, Path.join(folder, name))
      end
    end)
  end

  # The run's other pieces, and this one in place of one of the same name sent before.
  defp within_max(folder, name, received) do
    others = folder |> listed() |> Enum.reject(&(&1 == name)) |> Enum.map(&File.stat!(Path.join(folder, &1)).size) |> Enum.sum()

    if others + File.stat!(received).size > max_bytes(), do: {:error, :save_too_large}, else: :ok
  end

  @doc "A new file to receive a piece into, beside where the pieces are kept."
  @spec receiving_file() :: Path.t()
  def receiving_file do
    folder = receiving_folder()
    File.mkdir_p!(folder)
    Path.join(folder, "#{System.unique_integer([:positive])}")
  end

  @doc """
  Removes the pieces whose upload never ended (Symphony stopped while it was received): each file being received not
  written to for an hour. One still being received is written to with each part of its body, so it stays.
  """
  @spec sweep_receiving() :: :ok
  def sweep_receiving do
    folder = receiving_folder()
    cutoff = System.os_time(:second) - 3_600

    for name <- listed(folder),
        path = Path.join(folder, name),
        match?({:ok, %File.Stat{mtime: mtime}} when mtime < cutoff, File.stat(path, time: :posix)) do
      with {:error, reason} <- File.rm(path) do
        Logger.warning("Couldn't remove a piece of saved work never received whole at #{path}: #{:file.format_error(reason)}")
      end
    end

    :ok
  end

  defp receiving_folder, do: Path.join(root(), ".receiving")

  defp listed(folder) do
    case File.ls(folder) do
      {:ok, names} -> names
      {:error, _none} -> []
    end
  end

  @doc "The tickets Symphony keeps saved work of: a folder each, under its repository's (`root/0`)."
  @spec list_tickets() :: [%{repo_key: String.t(), issue_id: String.t()}]
  def list_tickets do
    for repo_key <- listed(root()), not String.starts_with?(repo_key, "."), issue_id <- listed(Path.join(root(), repo_key)) do
      %{repo_key: repo_key, issue_id: issue_id}
    end
  end

  @doc """
  Removes the ticket's saved work: its end, or Start over, leaves nothing to go on from. Each session in it that is not on
  the ticket yet is put there first; while one can't be, nothing is removed, and the answer says why.
  """
  @spec forget(String.t(), String.t()) :: :ok | {:error, String.t()}
  def forget(repo_key, issue_id) do
    with :ok <- file_sessions(repo_key, issue_id) do
      case File.rm_rf(Path.join([root(), repo_key, issue_id])) do
        {:ok, _removed} -> :ok
        {:error, reason, path} -> {:error, "#{path} could not be removed: #{:file.format_error(reason)}"}
      end
    end
  end

  @doc "`file_session/3` for every run whose work is saved for the ticket; the first error."
  @spec file_sessions(String.t(), String.t()) :: :ok | {:error, String.t()}
  def file_sessions(repo_key, issue_id) do
    filed = for run_id <- listed(Path.join([root(), repo_key, issue_id])), do: file_session(repo_key, issue_id, run_id)
    Enum.find(filed, :ok, &match?({:error, _why}, &1))
  end

  @doc """
  Puts the session run `run_id` saved on the ticket, when Symphony was not sent it: whether or not the run said its save was
  whole. `:ok` for a run that saved none. The error says why it is not there yet.
  """
  @spec file_session(String.t(), String.t(), String.t()) :: :ok | {:error, String.t()}
  def file_session(repo_key, issue_id, run_id) do
    folder = Path.join([root(), repo_key, issue_id, run_id])
    path = Path.join(folder, @session_piece)
    ticket = %{repo_key: repo_key, issue_id: issue_id}
    if File.regular?(path), do: file_session_at(path, folder, ticket, run_id), else: :ok
  end

  defp file_session_at(path, folder, ticket, run_id) do
    saved = %{run_id: run_id, session_id: session_id(folder, ticket.issue_id, run_id), path: path}

    with {:error, reason} <- SessionTranscripts.file_saved(ticket, saved) do
      why = FailureCause.describe(reason)
      {:error, "the agent's session run #{run_id} saved is not on the ticket yet: #{why}"}
    end
  end

  # As the save says it; for a runner gone before it said so, the last session the run reported, else the one it was
  # sent to save.
  defp session_id(folder, issue_id, run_id) do
    saved = read(Path.join(folder, @manifest)) || read(Path.join(folder, @superseded_manifest)) || %{}
    saved["session_id"] || LocalSink.reported_session(issue_id, run_id) || resumed_session(run_id) || "unknown"
  end

  defp resumed_session(run_id) do
    case RunSpec.stored(run_id) do
      {:ok, %{session: %{resume_id: session_id}}} -> session_id
      _none -> nil
    end
  end

  @doc """
  Keeps the save `work.saved` reported for run `run_id`, once each piece it names is there with its SHA-256; removes the
  ticket's older saves. Answers why not, in a sentence.
  """
  @spec keep(String.t(), map()) :: :ok | {:error, String.t()}
  def keep(run_id, said) do
    with {:ok, folder} <- run_folder(run_id),
         {:ok, spec} <- RunSpec.stored(run_id),
         {:ok, kind} <- host_kind(spec, run_id),
         {:ok, pieces} <- pieces_there(folder, Map.get(said, "pieces") || Map.get(said, :pieces) || []) do
      saved = %{
        "run_id" => run_id,
        "host_id" => Map.get(spec, :host_id),
        "host_kind" => kind,
        "branch" => field(said, :branch),
        "head" => field(said, :head),
        "session_id" => field(said, :session_id),
        "pieces" => pieces
      }

      File.mkdir_p!(folder)
      File.write!(Path.join(folder, @manifest), Jason.encode!(saved))
      for older <- File.ls!(Path.dirname(folder)), older != run_id, do: drop_older(spec.ticket, older)
      :ok
    else
      {:error, :unknown_run} -> {:error, "Symphony has no ticket for run #{run_id}."}
      {:error, why} -> {:error, why}
    end
  end

  # An older save whose session can't be put on the ticket now stays for the next try, and is no save to put back.
  defp drop_older(%{repo_key: repo_key, issue_id: issue_id}, run_id) do
    folder = Path.join([root(), repo_key, issue_id, run_id])

    case file_session(repo_key, issue_id, run_id) do
      :ok ->
        File.rm_rf!(folder)

      {:error, why} ->
        Logger.warning("An older save of the ticket stays issue_id=#{issue_id} run_id=#{run_id}: #{why}")
        _renamed_or_none = File.rename(Path.join(folder, @manifest), Path.join(folder, @superseded_manifest))
    end
  end

  defp pieces_there(folder, said) do
    Enum.reduce_while(said, {:ok, []}, fn piece, {:ok, kept} ->
      name = field(piece, :name)
      path = name && Path.join(folder, name)

      cond do
        name not in @pieces -> {:halt, {:error, "#{inspect(name)} is no piece of saved work."}}
        not File.regular?(path) -> {:halt, {:error, "#{name} was never received."}}
        digest_file(path) != field(piece, :sha256) -> {:halt, {:error, "#{name} is not the piece the runner saved: its SHA-256 differs."}}
        true -> {:cont, {:ok, kept ++ [%{"name" => name, "sha256" => field(piece, :sha256), "bytes" => File.stat!(path).size}]}}
      end
    end)
  end

  @doc "The ticket's last save, nil when it has none."
  @spec latest(String.t(), String.t()) :: saved() | nil
  def latest(repo_key, issue_id) do
    folder = Path.join([root(), repo_key, issue_id])

    folder
    |> File.ls()
    |> case do
      {:ok, runs} -> Enum.find_value(runs, &read(Path.join([folder, &1, @manifest])))
      {:error, _none} -> nil
    end
  end

  defp read(path) do
    with {:ok, text} <- File.read(path), {:ok, %{} = saved} <- Jason.decode(text), do: saved, else: (_unread -> nil)
  end

  @doc """
  The save a run of `ticket` placed on host `host_id` of `host_kind` with `capacity` (its last report's) puts back: the
  ticket's last one, of the same system, when the host's sandboxes do not include the ticket's (a VM replaced, or another
  than the one that held it), or when the save was made on another host (the ticket's sandbox there is older than the
  save: it went on elsewhere since). Nil otherwise, and for a host whose agent does not list its sandboxes.
  """
  @spec for_run(ticket(), map() | nil, atom() | String.t(), String.t() | nil) ::
          saved() | nil
  def for_run(%{repo_key: repo_key, issue_id: issue_id}, capacity, host_kind, host_id) do
    with %{"sandboxes" => sandboxes} when is_list(sandboxes) <- capacity,
         %{"host_kind" => kind} = saved <- latest(repo_key, issue_id),
         true <- kind == to_string(host_kind),
         true <- Places.ticket_sandbox(repo_key, issue_id) not in sandboxes or saved_elsewhere?(saved, host_id) do
      saved
    else
      _held_or_none -> nil
    end
  end

  # A save from before saves named their host is taken as the host's own.
  defp saved_elsewhere?(%{"host_id" => saved_on}, host_id) when is_binary(saved_on), do: saved_on != host_id
  defp saved_elsewhere?(_saved, _host_id), do: false

  @doc """
  Whether a run that puts `saved` back goes on in its session (`:resume`) or starts a new one from the saved work and the
  ticket's record (`:new_session`), and why, in a sentence for the ticket. The one place this is decided. Trial 4 of the VM
  plan found Claude Code resumes a session whose file came from another sandbox at the same path, finished or cut off in
  a tool call: it resumes whenever the file was saved.
  """
  @spec continuation(saved()) :: {:resume | :new_session, String.t()}
  def continuation(%{"session_id" => session_id, "pieces" => pieces}) when is_binary(session_id) do
    if Enum.any?(pieces, &(&1["name"] == "session.jsonl")),
      do: {:resume, "Its agent goes on in the session it had, from the saved session file."},
      else: {:new_session, "No session file was saved, so its agent starts a new session from the saved work and the ticket's record."}
  end

  def continuation(_saved), do: {:new_session, "The run before it had no session, so its agent starts a new session from the saved work and the ticket's record."}

  @doc "The file of piece `name` of the save run `run_id`'s spec puts back, for that run alone."
  @spec piece_path(String.t(), String.t()) :: {:ok, Path.t()} | {:error, :unknown_run | :unknown_piece | :none}
  def piece_path(run_id, name) do
    with {:ok, %{ticket: ticket} = spec} <- RunSpec.stored(run_id),
         :ok <- known(name),
         %{"run_id" => from} <- Map.get(spec, :saved_work),
         path = Path.join([root(), ticket.repo_key, ticket.issue_id, from, name]),
         true <- File.regular?(path) do
      {:ok, path}
    else
      {:error, _reason} = error -> error
      _none -> {:error, :none}
    end
  end

  defp run_folder(run_id) do
    with {:ok, %{ticket: ticket}} <- RunSpec.stored(run_id), do: {:ok, Path.join([root(), ticket.repo_key, ticket.issue_id, run_id])}
  end

  defp known(name) when name in @pieces, do: :ok
  defp known(_name), do: {:error, :unknown_piece}

  # The system of the host the run was on: its saved work goes back only to one of the same, so a save with none would
  # go back nowhere.
  defp host_kind(spec, run_id) do
    host_id = Map.get(spec, :host_id)

    case is_binary(host_id) && Store.read(fn -> Store.get(Host, host_id) end) do
      {:error, reason} -> {:error, "Symphony could not read the host run #{run_id} was on: #{FailureCause.describe(reason)}"}
      %{} = host -> said_host_kind(get_in(host, [:last_report, "capacity", "host_kind"]), run_id)
      _gone -> said_host_kind(nil, run_id)
    end
  end

  defp said_host_kind(kind, _run_id) when is_binary(kind), do: {:ok, kind}
  defp said_host_kind(_unsaid, run_id), do: {:error, "The host run #{run_id} was on is gone, or never said its system: its save could go back to no VM."}

  defp field(map, key), do: Map.get(map, Atom.to_string(key), Map.get(map, key))

  defp digest_file(path) do
    path |> File.stream!(65_536) |> Enum.reduce(:crypto.hash_init(:sha256), &:crypto.hash_update(&2, &1)) |> :crypto.hash_final() |> Base.encode16(case: :lower)
  end
end
