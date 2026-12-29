defmodule SymphonyElixir.RemoteRuns.ArtifactCompression do
  @moduledoc """
  The large artifacts of a runner's reports, compressed from the runner (`compress/1`) to Symphony (`decompress/2`): a run
  ends only once Symphony has its agent sessions, and a session's file holds each picture its agent saw several times, far
  apart. A QA step's, 46 MB, took 50 s to send, and is 8.5 MB compressed (2026-12-28).

  Zstandard is told to look for what repeats across the whole file, which its default window of 2 MB does not reach. An
  artifact it makes no smaller, as a picture, goes as it is. What the store keeps is the artifact itself.
  """

  # What is smaller is sent in no time either way.
  @least_bytes 100_000
  # 2^27 bytes, over the largest artifact (`SymphonyElixir.RemoteRuns.TransferLimits.artifact_max_bytes/0`).
  @window_log 27
  @whole_file %{windowLog: @window_log, enableLongDistanceMatching: true}

  @doc "The report with its artifact compressed, and `artifact_compression` naming how, when that makes a large one smaller."
  @spec compress(map()) :: map()
  def compress(%{"artifact" => encoded} = report) when is_binary(encoded) and byte_size(encoded) > @least_bytes do
    bytes = Base.decode64!(encoded)
    compressed = bytes |> :zstd.compress(@whole_file) |> IO.iodata_to_binary()

    if byte_size(compressed) < byte_size(bytes),
      do: Map.merge(report, %{"artifact" => Base.encode64(compressed), "artifact_compression" => "zstd"}),
      else: report
  end

  def compress(report), do: report

  @doc """
  The artifact `compress/1` made `bytes` of, or why it is refused. The sender runs untrusted code, so it is
  read piece by piece, and no further than `most_bytes`.
  """
  @spec decompress(binary(), pos_integer()) :: {:ok, binary()} | {:error, String.t()}
  def decompress(bytes, most_bytes) do
    {:ok, context} = :zstd.context(:decompress, %{windowLogMax: @window_log})

    with {:ok, %{frameContentSize: size}} <- :zstd.get_frame_header(bytes),
         {:ok, artifact} when byte_size(artifact) == size <- read(context, bytes, [], most_bytes) do
      {:ok, artifact}
    else
      :too_large -> {:error, "artifact is over #{most_bytes} bytes once decompressed"}
      _damaged -> {:error, "artifact is not valid zstd"}
    end
  rescue
    ErlangError -> {:error, "artifact is not valid zstd"}
  end

  defp read(context, bytes, read, left) do
    {rest, piece} =
      case :zstd.stream(context, bytes) do
        {:continue, rest, piece} -> {rest, piece}
        {:continue, last} -> {nil, last}
      end

    left = left - IO.iodata_length(piece)

    cond do
      left < 0 -> :too_large
      rest -> read(context, rest, [read, piece], left)
      true -> {:ok, IO.iodata_to_binary([read, piece])}
    end
  end
end
