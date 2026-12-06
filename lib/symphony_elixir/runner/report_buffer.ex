defmodule SymphonyElixir.Runner.ReportBuffer do
  @moduledoc """
  The runner's durable record of what its run reported, kept on the sandbox's disk until Symphony
  has applied it (`POST /api/v1/runs/:run_id/reports`, `SymphonyElixir.RemoteRuns.Report`).

  Every `append/4` numbers a report with the next `seq` (from 1) and writes it, synced to disk,
  to two files in the buffer's directory (`<home>/.symphony-runner` by default):

    * `reports.log`, the reports Symphony has not acknowledged yet. `ack/2` drops those at or below
      the `applied_through` Symphony answered; `SymphonyElixir.Runner.RunApiClient` sends what is
      left (`unacked/1`).
    * `journal.log`, every report of the run, never truncated: what the run itself recorded, which
      `SymphonyElixir.PhaseSteps.RemoteSink` reads back (`journal/1`), and where numbering goes on
      after a restart.

  A line is one JSON object: the report's envelope (`seq`, `type`, `payload`, `artifact` as base64,
  `artifact_meta`, `head_sha`), the time it was recorded (`at`) and the id the artifact was kept
  under (`artifact_id`). A restarted buffer reads both files back (a line torn by a crash is
  skipped) and, when reports are still unacknowledged, calls `on_append` so they are sent again.
  """

  use GenServer

  require Logger

  @reports_file "reports.log"
  @journal_file "journal.log"

  @typedoc "An artifact a report carries: the id it was kept under, its bytes and what it is."
  @type artifact :: %{id: String.t(), bytes: binary(), kind: String.t(), label: String.t(), extension: String.t()}

  @typedoc "A report as written to disk and read back: string keys, the artifact as base64."
  @type entry :: %{String.t() => term()}

  @typedoc "Options of `start_link/1`: the `directory`, the process `name`, and `on_append`, called after each append."
  @type option :: {:directory, Path.t()} | {:name, GenServer.name()} | {:on_append, (-> term()) | nil}

  @doc "Starts the buffer on its directory, reading back what an earlier start left there."
  @spec start_link([option()]) :: GenServer.on_start()
  def start_link(options) do
    GenServer.start_link(__MODULE__, options, name: Keyword.get(options, :name, __MODULE__))
  end

  @doc "Where the runner keeps its buffer when none is given: `.symphony-runner` in the home folder."
  @spec default_directory() :: Path.t()
  def default_directory, do: Path.join(System.user_home!(), ".symphony-runner")

  @doc """
  Records a report of `type` with `payload` and `artifact` (or nil), synced to disk, and answers its
  `seq`. Options: `head_sha`, the commit the report passed on, and `server`.
  """
  @spec append(String.t(), map(), artifact() | nil, keyword()) :: pos_integer()
  def append(type, payload, artifact, options \\ []) when is_binary(type) and is_map(payload) do
    GenServer.call(Keyword.get(options, :server, __MODULE__), {:append, type, payload, artifact, Keyword.get(options, :head_sha)})
  end

  @doc "Drops the reports Symphony applied, those at or below `applied_through`, from the unacknowledged ones."
  @spec ack(non_neg_integer(), GenServer.server()) :: :ok
  def ack(applied_through, server \\ __MODULE__) when is_integer(applied_through), do: GenServer.call(server, {:ack, applied_through})

  @doc "The reports Symphony has not acknowledged, oldest first."
  @spec unacked(GenServer.server()) :: [entry()]
  def unacked(server \\ __MODULE__), do: GenServer.call(server, :unacked)

  @doc "Every report of the run, oldest first, acknowledged or not."
  @spec journal(GenServer.server()) :: [entry()]
  def journal(server \\ __MODULE__), do: GenServer.call(server, :journal)

  @doc "The directory the buffer keeps its files in."
  @spec directory(GenServer.server()) :: Path.t()
  def directory(server \\ __MODULE__), do: GenServer.call(server, :directory)

  @impl true
  def init(options) do
    directory = Keyword.get(options, :directory) || default_directory()
    File.mkdir_p!(directory)
    File.chmod(directory, 0o700)

    unacked = read_entries(Path.join(directory, @reports_file))
    journal = read_entries(Path.join(directory, @journal_file))
    last_seq = (unacked ++ journal) |> Enum.map(& &1["seq"]) |> Enum.max(fn -> 0 end)

    state = %{
      directory: directory,
      on_append: Keyword.get(options, :on_append),
      unacked: unacked,
      journal: journal,
      last_seq: last_seq,
      reports: open!(Path.join(directory, @reports_file)),
      journal_file: open!(Path.join(directory, @journal_file))
    }

    {:ok, state, {:continue, :replay}}
  end

  @impl true
  def handle_continue(:replay, %{unacked: []} = state), do: {:noreply, state}
  def handle_continue(:replay, state), do: {:noreply, notify(state)}

  @impl true
  def handle_call({:append, type, payload, artifact, head_sha}, _from, state) do
    seq = state.last_seq + 1
    line = Jason.encode!(entry(seq, type, payload, artifact, head_sha))
    entry = Jason.decode!(line)

    write!(state.reports, line)
    write!(state.journal_file, line)

    state = %{state | last_seq: seq, unacked: state.unacked ++ [entry], journal: state.journal ++ [entry]}
    {:reply, seq, notify(state)}
  end

  def handle_call({:ack, applied_through}, _from, state) do
    case Enum.split_with(state.unacked, &(&1["seq"] <= applied_through)) do
      {[], _kept} -> {:reply, :ok, state}
      {_applied, kept} -> {:reply, :ok, %{state | unacked: kept, reports: rewrite!(state, kept)}}
    end
  end

  def handle_call(:unacked, _from, state), do: {:reply, state.unacked, state}
  def handle_call(:journal, _from, state), do: {:reply, state.journal, state}
  def handle_call(:directory, _from, state), do: {:reply, state.directory, state}

  defp entry(seq, type, payload, artifact, head_sha) do
    %{
      seq: seq,
      type: type,
      payload: payload,
      artifact: artifact && Base.encode64(artifact.bytes),
      artifact_meta: artifact && Map.take(artifact, [:kind, :label, :extension]),
      artifact_id: artifact && artifact.id,
      head_sha: head_sha,
      at: DateTime.to_iso8601(DateTime.utc_now())
    }
  end

  defp notify(%{on_append: on_append} = state) when is_function(on_append, 0) do
    on_append.()
    state
  end

  defp notify(state), do: state

  defp open!(path) do
    {:ok, file} = :file.open(path, [:append, :binary, :raw])
    file
  end

  defp write!(file, line) do
    :ok = :file.write(file, [line, ?\n])
    :ok = :file.sync(file)
  end

  # The kept reports go to a new file, synced, which then takes the old one's place.
  defp rewrite!(state, kept) do
    path = Path.join(state.directory, @reports_file)
    temporary = path <> ".new"
    :ok = :file.close(state.reports)
    File.write!(temporary, Enum.map(kept, &[Jason.encode!(&1), ?\n]))
    {:ok, file} = :file.open(temporary, [:read, :binary, :raw])
    :ok = :file.sync(file)
    :ok = :file.close(file)
    File.rename!(temporary, path)
    open!(path)
  end

  defp read_entries(path) do
    case File.read(path) do
      {:ok, contents} -> contents |> String.split("\n", trim: true) |> Enum.flat_map(&read_line(&1, path))
      {:error, :enoent} -> []
    end
  end

  defp read_line(line, path) do
    case Jason.decode(line) do
      {:ok, %{"seq" => seq} = entry} when is_integer(seq) ->
        [entry]

      _torn ->
        Logger.warning("Runner report buffer skipped a line it could not read in #{Path.basename(path)}")
        []
    end
  end
end
