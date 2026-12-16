defmodule SymphonyElixir.Runner.ReportBuffer do
  @moduledoc """
  The runner's durable record of what its run reported, kept on the sandbox's disk until Symphony
  has applied it (`POST /run-api/:run_id/reports`, `SymphonyElixir.RemoteRuns.Report`).

  Every `append/4` numbers a report with the next `seq` (from 1) and writes it, synced to disk,
  to two files in the buffer's directory (`<home>/.symphony-runner` by default), the journal first:

    * `journal.log`, every report of the run, never truncated: what the run itself recorded, which
      `SymphonyElixir.PhaseSteps.RemoteSink` reads back (`journal/1`), and where numbering goes on
      after a restart.
    * `reports.log`, the reports Symphony has not acknowledged yet. `ack/2` drops those at or below
      the `applied_through` Symphony answered, which the rewritten file's first line records;
      `SymphonyElixir.Runner.RunApiClient` sends what is left (`unacked/1`).

  Beside them, `remembered.log` holds the ticket events Symphony recorded for the run on its
  agent's behalf, through a forwarded tool (`remember/2`): the agent's own end of a step, which the
  walker reads back (`remembered/1`) as it reads the ledger on the Mac. They are never sent: Symphony
  already holds them. Each is kept with the time the runner took it (`received_at`), on the runner's
  clock as its own reports are: Symphony's `at` comes from another machine's clock, which the walker
  never compares with its own.

  A line is one JSON object: the report's envelope (`seq`, `type`, `payload`, `artifact` as base64,
  `artifact_meta`, `head_sha`), the time it was recorded (`at`) and the id the artifact was kept
  under (`artifact_id`). A restarted buffer reads both files back, drops a line a crash tore from
  its file, takes as unacknowledged every journal report past the recorded `applied_through` (so a
  crash between the two writes loses nothing), and, when some are left, calls `on_append` so they
  are sent again. Every rewrite goes through a synced file renamed in place, and the directory is
  synced after the rename.

  A report's payload is written without the values of the run's secrets (`secret_values/1`,
  `SymphonyElixir.Runner.SecretRedaction`), so neither file holds one nor does Symphony get one: what an
  agent says as it works, a step's reason, the run's end. Its artifact came without them
  (`SymphonyElixir.PhaseSteps.RemoteSink`).
  """

  use GenServer

  require Logger

  alias SymphonyElixir.Runner.SecretRedaction

  @reports_file "reports.log"
  @journal_file "journal.log"
  @remembered_file "remembered.log"

  @typedoc "An artifact a report carries: the id it was kept under, its bytes and what it is."
  @type artifact :: %{id: String.t(), bytes: binary(), kind: String.t(), label: String.t(), extension: String.t()}

  @typedoc "A report as written to disk and read back: string keys, the artifact as base64."
  @type entry :: %{String.t() => term()}

  @typedoc """
  Options of `start_link/1`: the `directory`, the process `name`, `on_append`, called after each
  append, and `secret_values`, a function returning the texts no report may carry (none by default),
  so the buffer's state never shows them.
  """
  @type option :: {:directory, Path.t()} | {:name, GenServer.name()} | {:on_append, (-> term()) | nil} | {:secret_values, (-> [String.t()])}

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

  @doc "True when the run's journal holds a report of `type`: a run reports its end once."
  @spec reported?(String.t(), GenServer.server()) :: boolean()
  def reported?(type, server \\ __MODULE__) when is_binary(type), do: Enum.any?(journal(server), &(&1["type"] == type))

  @doc """
  Keeps `record`, a ticket event Symphony recorded for the run (`SymphonyElixir.TicketEvents.Event.to_record/1`
  as JSON), with the runner's time now as its `received_at`, synced to disk.
  """
  @spec remember(map(), GenServer.server()) :: :ok
  def remember(record, server \\ __MODULE__) when is_map(record), do: GenServer.call(server, {:remember, record})

  @doc "The events `remember/2` kept, oldest first."
  @spec remembered(GenServer.server()) :: [map()]
  def remembered(server \\ __MODULE__), do: GenServer.call(server, :remembered)

  @doc "The directory the buffer keeps its files in."
  @spec directory(GenServer.server()) :: Path.t()
  def directory(server \\ __MODULE__), do: GenServer.call(server, :directory)

  @doc "The texts no report may carry: the values of the run's secrets."
  @spec secret_values(GenServer.server()) :: [String.t()]
  def secret_values(server \\ __MODULE__), do: GenServer.call(server, :secret_values).()

  @impl true
  def init(options) do
    directory = Keyword.get(options, :directory) || default_directory()
    File.mkdir_p!(directory)
    File.chmod(directory, 0o700)

    reports_path = Path.join(directory, @reports_file)
    journal_path = Path.join(directory, @journal_file)
    {reports, applied_through} = read!(reports_path)
    {journal, _none} = read!(journal_path)
    remembered_path = Path.join(directory, @remembered_file)
    remembered = read_remembered(remembered_path)

    journal = complete_journal(journal, reports, journal_path)
    unacked = Enum.filter(journal, &(&1["seq"] > applied_through))
    if unacked != reports, do: replace!(reports_path, applied_through, unacked)

    state = %{
      directory: directory,
      on_append: Keyword.get(options, :on_append),
      secret_values: Keyword.get(options, :secret_values, fn -> [] end),
      unacked: unacked,
      journal: journal,
      last_seq: journal |> Enum.map(& &1["seq"]) |> Enum.max(fn -> 0 end),
      reports: open!(reports_path),
      journal_file: open!(journal_path),
      remembered: remembered,
      remembered_file: open!(remembered_path)
    }

    {:ok, state, {:continue, :replay}}
  end

  @impl true
  def handle_continue(:replay, %{unacked: []} = state), do: {:noreply, state}
  def handle_continue(:replay, state), do: {:noreply, notify(state)}

  @impl true
  def handle_call({:append, type, payload, artifact, head_sha}, _from, state) do
    seq = state.last_seq + 1
    line = Jason.encode!(entry(seq, type, without_secrets(payload, state.secret_values.()), artifact, head_sha))
    entry = Jason.decode!(line)

    write!(state.journal_file, line)
    write!(state.reports, line)

    state = %{state | last_seq: seq, unacked: state.unacked ++ [entry], journal: state.journal ++ [entry]}
    {:reply, seq, notify(state)}
  end

  def handle_call({:ack, applied_through}, _from, state) do
    case Enum.split_with(state.unacked, &(&1["seq"] <= applied_through)) do
      {[], _kept} -> {:reply, :ok, state}
      {_applied, kept} -> {:reply, :ok, %{state | unacked: kept, reports: rewrite!(state, applied_through, kept)}}
    end
  end

  def handle_call({:remember, record}, _from, state) do
    line = record |> Map.put("received_at", DateTime.to_iso8601(DateTime.utc_now())) |> Jason.encode!()
    write!(state.remembered_file, line)
    {:reply, :ok, %{state | remembered: state.remembered ++ [Jason.decode!(line)]}}
  end

  def handle_call(:remembered, _from, state), do: {:reply, state.remembered, state}
  def handle_call(:unacked, _from, state), do: {:reply, state.unacked, state}
  def handle_call(:journal, _from, state), do: {:reply, state.journal, state}
  def handle_call(:directory, _from, state), do: {:reply, state.directory, state}
  def handle_call(:secret_values, _from, state), do: {:reply, state.secret_values, state}

  defp without_secrets(payload, []), do: payload
  defp without_secrets(payload, values), do: payload |> Jason.encode!() |> Jason.decode!() |> SecretRedaction.redact_document(values)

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

  # The kept reports go to a new file, after the line saying what Symphony applied, which then
  # takes the old one's place.
  defp rewrite!(state, applied_through, kept) do
    :ok = :file.close(state.reports)
    path = Path.join(state.directory, @reports_file)
    replace!(path, applied_through, kept)
    open!(path)
  end

  # Writes `path` anew, synced, through a file renamed over it, and syncs the directory so the
  # rename itself survives a crash.
  defp replace!(path, applied_through, entries) do
    temporary = path <> ".new"
    mark = if applied_through > 0, do: [[Jason.encode!(%{applied_through: applied_through}), ?\n]], else: []
    File.write!(temporary, [mark | Enum.map(entries, &[Jason.encode!(&1), ?\n])])
    sync!(temporary, [:read, :binary, :raw])
    File.rename!(temporary, path)
    sync!(Path.dirname(path), [:read, :raw, :directory])
  end

  defp sync!(path, modes) do
    {:ok, file} = :file.open(path, modes)
    :ok = :file.sync(file)
    :ok = :file.close(file)
  end

  # Each report is written to the journal before `reports.log`, so a crash between the two leaves
  # the journal ahead; one written by an older order (`reports.log` first) is put back in it.
  defp complete_journal(journal, reports, path) do
    known = MapSet.new(journal, & &1["seq"])

    case Enum.reject(reports, &MapSet.member?(known, &1["seq"])) do
      [] ->
        journal

      missing ->
        journal = Enum.sort_by(journal ++ missing, & &1["seq"])
        replace!(path, 0, journal)
        journal
    end
  end

  # The reports of a file and the `applied_through` its first line records (0 when none). A line a
  # crash tore, the last one most likely, is dropped from the file too, so the next report starts
  # a line of its own.
  defp read!(path) do
    case File.read(path) do
      {:ok, contents} ->
        {entries, applied_through, intact?} = parse(contents, path)
        if not intact?, do: replace!(path, applied_through, entries)
        {entries, applied_through}

      {:error, :enoent} ->
        {[], 0}
    end
  end

  # A line a crash tore is dropped; the event stays in Symphony's ledger either way.
  defp read_remembered(path) do
    case File.read(path) do
      {:ok, contents} ->
        lines = String.split(contents, "\n", trim: true)
        records = for line <- lines, {:ok, %{} = record} <- [Jason.decode(line)], do: record
        if length(records) != length(lines) or not (contents == "" or String.ends_with?(contents, "\n")), do: File.write!(path, Enum.map(records, &[Jason.encode!(&1), ?\n]))
        records

      {:error, :enoent} ->
        []
    end
  end

  defp parse(contents, path) do
    lines = String.split(contents, "\n", trim: true)
    ends_whole? = contents == "" or String.ends_with?(contents, "\n")

    {entries, applied_through, intact?} =
      Enum.reduce(lines, {[], 0, ends_whole?}, fn line, {entries, applied_through, intact?} ->
        case Jason.decode(line) do
          {:ok, %{"seq" => seq} = entry} when is_integer(seq) ->
            {[entry | entries], applied_through, intact?}

          {:ok, %{"applied_through" => applied}} when is_integer(applied) ->
            {entries, applied, intact?}

          _torn ->
            Logger.warning("Runner report buffer dropped a line it could not read in #{Path.basename(path)}")
            {entries, applied_through, false}
        end
      end)

    {Enum.reverse(entries), applied_through, intact?}
  end
end
