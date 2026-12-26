defmodule SymphonyElixir.UsageReadingFiles do
  @moduledoc """
  The history of usage readings (`SymphonyElixir.UsageReadings`) in files, a day (in UTC) each, under Symphony's
  state (`SymphonyElixir.Paths.usage_readings_dir/0`):

      2026-12-26.jsonl

  A line is one reading in JSON, in the shape the read API answers. Nothing of it is held in memory: a reading is
  appended as it is received, and a read opens the files of the days it asks for. The days are kept for 90 days;
  the older ones go as a new day's file begins. A line that is no reading (one a crash cut short) is left out.
  """

  require Logger

  alias SymphonyElixir.{Paths, UsageReadings}

  @kept_days 90

  @doc "Adds `reading` to the file of the day it was received. It never replaces another, an identical one included."
  @spec append(UsageReadings.reading()) :: :ok | {:error, File.posix()}
  def append(%{received_at: %DateTime{} = received_at} = reading) do
    path = path(DateTime.to_date(received_at))
    unless File.exists?(path), do: drop_old(DateTime.to_date(received_at))

    with :ok <- File.mkdir_p(Path.dirname(path)), do: File.write(path, line(reading), [:append])
  end

  @doc """
  The readings kept, oldest first. Options, each optional: `provider`, `window`, and `since` and `until`
  (`DateTime`s, inclusive bounds on the received time).
  """
  @spec list(keyword()) :: [UsageReadings.reading()]
  def list(opts \\ []) do
    since = Keyword.get(opts, :since)
    until = Keyword.get(opts, :until)

    for path <- paths(),
        in_days?(day(path), since, until),
        reading <- read(path),
        Keyword.get(opts, :provider) in [nil, reading.provider],
        Keyword.get(opts, :window) in [nil, reading.window],
        is_nil(since) or DateTime.compare(reading.received_at, since) != :lt,
        is_nil(until) or DateTime.compare(reading.received_at, until) != :gt do
      reading
    end
    |> Enum.sort_by(& &1.received_at, DateTime)
  end

  @doc """
  Puts `readings` beside the ones the files have, each day's file written whole: what the move off the run store
  gives (`SymphonyElixir.RunStore`). A reading a file has already is not put twice, so a move that was cut short
  runs again.
  """
  @spec put_all([UsageReadings.reading()]) :: :ok | {:error, File.posix()}
  def put_all(readings) do
    readings
    |> Enum.group_by(&DateTime.to_date(&1.received_at))
    |> Enum.reduce_while(:ok, fn {day, of_day}, :ok ->
      case put_day(path(day), of_day) do
        :ok -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp put_day(path, readings) do
    had = if File.exists?(path), do: read(path), else: []
    lines = (had ++ readings) |> Enum.sort_by(& &1.received_at, DateTime) |> Enum.map(&line/1) |> Enum.uniq()
    unfinished = path <> ".unfinished"

    with :ok <- File.mkdir_p(Path.dirname(path)),
         :ok <- File.write(unfinished, lines),
         do: File.rename(unfinished, path)
  end

  defp line(reading), do: Jason.encode!(UsageReadings.json(reading)) <> "\n"

  defp read(path) do
    path
    |> File.stream!()
    |> Enum.flat_map(fn line ->
      with {:ok, said} <- Jason.decode(line), %{} = reading <- UsageReadings.from_json(said) do
        [reading]
      else
        _no_reading -> []
      end
    end)
  end

  defp path(day), do: Path.join(Paths.usage_readings_dir(), "#{day}.jsonl")
  defp paths, do: Paths.usage_readings_dir() |> Path.join("*.jsonl") |> Path.wildcard()
  defp day(path), do: Path.basename(path, ".jsonl")

  defp in_days?(day, since, until), do: (is_nil(since) or day >= day_of(since)) and (is_nil(until) or day <= day_of(until))
  defp day_of(at), do: at |> DateTime.to_date() |> Date.to_iso8601()

  # A file that can't be removed is tried again the next day.
  defp drop_old(today) do
    first_day = today |> Date.add(-@kept_days) |> Date.to_iso8601()

    for path <- paths(), day(path) < first_day, {:error, reason} <- [File.rm(path)] do
      Logger.warning("usage_readings.old_file_not_removed path=#{path} reason=#{reason}")
    end
  end
end
