defmodule SymphonyElixir.Infrastructure.UsageFiles do
  @moduledoc """
  The readings behind the lines of `SymphonyElixir.Infrastructure.UsageHour`, to look into later, and the diagnostics of the
  job VMs that went, in files under Symphony's state (`SymphonyElixir.Paths.usage_dir/0`), a folder for each VM:

      <host id>/<VM's name, or "itself">/2026-12-24.jsonl.gz
      <host id>/<VM's name>/diagnostics/mds_stores_2026-12-24-091500_job.diag

  A day's file (in UTC) has a line of JSON for each minute: `at` and what the agent reported, reading by reading. `gunzip -c`
  reads it while it is written, since each minute is compressed by itself. The days are kept for 7 days and the diagnostics,
  which macOS writes of a program that passed a limit of processor or disk writes, for 30; both go as a new day's file begins.
  """

  require Logger

  alias SymphonyElixir.Infrastructure.UsageMinute
  alias SymphonyElixir.Paths

  @details_days 7
  @diagnostics_days 30
  @diagnostic_name ~r/\A[A-Za-z0-9_][A-Za-z0-9_. -]{0,199}\.diag\z/
  @max_diagnostics 40
  @max_diagnostic_bytes 32 * 1024

  @typedoc "A diagnostic a job VM had: the `vm`, the `name` of its file and its `text`."
  @type diagnostic :: %{String.t() => String.t()}

  @doc "The folder of `vm` of host `host_id`, nil for the host itself."
  @spec folder(String.t(), String.t() | nil) :: Path.t()
  def folder(host_id, vm), do: Path.join([Paths.usage_dir(), host_id, vm || "itself"])

  @doc "Adds the readings of `minute`, which began at `began`, to the file of its day."
  @spec append(String.t(), UsageMinute.t(), DateTime.t()) :: :ok | {:error, File.posix()}
  def append(host_id, minute, began) do
    path = Path.join(folder(host_id, minute["vm"]), "#{DateTime.to_date(began)}.jsonl.gz")

    said =
      minute |> Map.take(~w(cores memory_mb work_ids whole processes)) |> Map.put("at", DateTime.to_iso8601(began))

    unless File.exists?(path), do: drop_old(DateTime.to_date(began))

    with :ok <- File.mkdir_p(Path.dirname(path)),
         do: File.write(path, :zlib.gzip([Jason.encode!(said), "\n"]), [:append])
  end

  @doc "The diagnostics a host's report gave (`vm_diagnostics`). A name that is no diagnostic's is left out: it names a file here."
  @spec read_diagnostics(term()) :: [diagnostic()]
  def read_diagnostics(listed) when is_list(listed) do
    for %{"vm" => vm, "name" => name, "text" => text} <- Enum.take(listed, @max_diagnostics),
        UsageMinute.vm_name?(vm) and is_binary(name) and name =~ @diagnostic_name and is_binary(text) and
          byte_size(text) <= @max_diagnostic_bytes,
        do: %{"vm" => vm, "name" => name, "text" => text}
  end

  def read_diagnostics(_none), do: []

  @doc "Keeps `diagnostic`, and says whether it is new: one a report said again, as its answer was lost, is not."
  @spec keep_diagnostic(String.t(), diagnostic()) :: {:ok, boolean()} | {:error, File.posix()}
  def keep_diagnostic(host_id, %{"vm" => vm, "name" => name, "text" => text}) do
    path = Path.join([folder(host_id, vm), "diagnostics", name])

    with :ok <- File.mkdir_p(Path.dirname(path)) do
      case File.write(path, text, [:exclusive]) do
        :ok -> {:ok, true}
        {:error, :eexist} -> {:ok, false}
        {:error, reason} -> {:error, reason}
      end
    end
  end

  # A file that can't be removed is tried again the next day.
  defp drop_old(today) do
    first_day = today |> Date.add(1 - @details_days) |> Date.to_iso8601()
    for path <- wildcard("*/*/*.jsonl.gz"), Path.basename(path) < first_day, do: remove(path)

    first_moment = today |> Date.add(-@diagnostics_days) |> DateTime.new!(~T[00:00:00]) |> DateTime.to_unix()

    for path <- wildcard("*/*/diagnostics/*.diag"),
        {:ok, %{mtime: written}} when written < first_moment <- [File.stat(path, time: :posix)],
        do: remove(path)

    # Only an empty folder goes: a ticket's VM is gone with its ticket.
    for folders <- ~w(*/*/diagnostics */* *), path <- wildcard(folders), do: File.rmdir(path)
  end

  defp remove(path) do
    with {:error, reason} <- File.rm(path),
         do: Logger.warning("vm_usage.old_file_not_removed path=#{path} reason=#{reason}")
  end

  defp wildcard(pattern), do: Paths.usage_dir() |> Path.join(pattern) |> Path.wildcard()
end
