defmodule SymphonyElixir.Png do
  @moduledoc """
  Reads a PNG in Elixir (`:zlib` ships with OTP), with no tool run for it: a stepped QA pass on a
  host compares the Gallery pictures of a change and its base by their pixels when their bytes
  differ (`SymphonyElixir.Runner.QaStepDriver`). It reads 8- and 16-bit greyscale, RGB, grey with
  alpha and RGBA pictures, and 8-bit palette ones, not interlaced.

  A picture's scale (pixels per point) comes from its `pHYs` chunk (144 dpi is 2), else nil.
  """

  import Bitwise

  @signature <<137, 80, 78, 71, 13, 10, 26, 10>>
  # A metre in inches, for the `pHYs` chunk's pixels per metre.
  @metre_inches 39.3701
  @point_dpi 72
  @max_pixels 40_000_000
  @chunk_keys %{"IHDR" => :ihdr, "PLTE" => :plte, "tRNS" => :trns, "pHYs" => :phys}

  @type picture :: %{width: pos_integer(), height: pos_integer(), rgba: binary(), scale: pos_integer() | nil}

  @doc """
  Decodes a PNG into its size, its pixels as 8-bit RGBA rows and its scale (pixels per point,
  from `pHYs`; nil without one). Returns `{:error, why}` for anything it does not read.
  """
  @spec decode(binary()) :: {:ok, picture()} | {:error, String.t()}
  def decode(<<@signature, rest::binary>>) do
    with {:ok, chunks} <- chunks(rest, %{idat: []}),
         {:ok, header} <- header(Map.get(chunks, :ihdr)),
         {:ok, raw} <- inflate(Enum.reverse(chunks.idat), header.height * (header.stride + 1)),
         {:ok, data} <- unfilter(raw, header),
         {:ok, rgba} <- to_rgba(data, header, chunks) do
      {:ok, %{width: header.width, height: header.height, rgba: rgba, scale: scale(Map.get(chunks, :phys))}}
    end
  end

  def decode(_png), do: {:error, "it is not a PNG"}

  defp chunks(<<length::32, type::binary-size(4), data::binary-size(length), _crc::32, rest::binary>>, acc) do
    case type do
      "IEND" -> {:ok, acc}
      "IDAT" -> chunks(rest, %{acc | idat: [data | acc.idat]})
      type when is_map_key(@chunk_keys, type) -> chunks(rest, Map.put(acc, @chunk_keys[type], data))
      _other -> chunks(rest, acc)
    end
  end

  defp chunks(_rest, _acc), do: {:error, "it ends before its last chunk"}

  defp header(<<width::32, height::32, depth, color, 0, 0, interlace>>) when width > 0 and height > 0 do
    channels = Map.get(%{0 => 1, 2 => 3, 3 => 1, 4 => 2, 6 => 4}, color)

    cond do
      interlace != 0 -> {:error, "it is interlaced, which Symphony does not read"}
      channels == nil or depth not in [8, 16] or (color == 3 and depth != 8) -> {:error, "Symphony does not read colour type #{color} at #{depth} bits"}
      width * height > @max_pixels -> {:error, "it is #{width}×#{height} pixels, over #{@max_pixels}"}
      true -> {:ok, layout(width, height, depth, color, channels)}
    end
  end

  defp header(_header), do: {:error, "its header is missing or malformed"}

  defp layout(width, height, depth, color, channels) do
    bits = channels * depth
    %{width: width, height: height, depth: depth, color: color, bpp: div(bits, 8), stride: div(width * bits, 8)}
  end

  # Inflated a piece at a time, so a stream that holds more than the picture's rows is refused
  # before it fills memory.
  defp inflate(parts, expected) do
    z = :zlib.open()

    try do
      :ok = :zlib.inflateInit(z)
      collect(z, :zlib.safeInflate(z, parts), [], 0, expected)
    rescue
      ErlangError -> {:error, "its image data is not a zlib stream"}
    after
      :zlib.close(z)
    end
  end

  defp collect(z, {state, out}, acc, size, expected) do
    size = size + IO.iodata_length(out)

    cond do
      size > expected -> {:error, "its image data is longer than its rows"}
      state == :continue -> collect(z, :zlib.safeInflate(z, []), [acc | out], size, expected)
      size < expected -> {:error, "its image data is shorter than its rows"}
      true -> {:ok, IO.iodata_to_binary([acc | out])}
    end
  end

  defp unfilter(raw, header), do: unfilter_rows(raw, :binary.copy(<<0>>, header.stride), header, [])

  defp unfilter_rows(<<>>, _prev, _header, rows), do: {:ok, IO.iodata_to_binary(Enum.reverse(rows))}

  defp unfilter_rows(raw, prev, %{stride: stride, bpp: bpp} = header, rows) do
    case raw do
      <<type, line::binary-size(stride), rest::binary>> when type <= 4 ->
        row = unfilter_row(type, line, prev, bpp)
        unfilter_rows(rest, row, header, [row | rows])

      <<type, _rest::binary>> ->
        {:error, "a row has the unknown filter #{type}"}
    end
  end

  defp unfilter_row(0, line, _prev, _bpp), do: line
  defp unfilter_row(type, line, prev, bpp), do: unfilter_bytes(type, line, prev, bpp, 0, <<>>)

  defp unfilter_bytes(_type, <<>>, _prev, _bpp, _index, out), do: out

  defp unfilter_bytes(type, <<byte, rest::binary>>, prev, bpp, index, out) do
    left = if index >= bpp, do: :binary.at(out, index - bpp), else: 0
    up_left = if index >= bpp, do: :binary.at(prev, index - bpp), else: 0
    value = band(byte + predict(type, left, :binary.at(prev, index), up_left), 255)
    unfilter_bytes(type, rest, prev, bpp, index + 1, <<out::binary, value>>)
  end

  defp predict(1, left, _up, _up_left), do: left
  defp predict(2, _left, up, _up_left), do: up
  defp predict(3, left, up, _up_left), do: div(left + up, 2)

  defp predict(4, left, up, up_left) do
    estimate = left + up - up_left
    {to_left, to_up, to_up_left} = {abs(estimate - left), abs(estimate - up), abs(estimate - up_left)}

    cond do
      to_left <= to_up and to_left <= to_up_left -> left
      to_up <= to_up_left -> up
      true -> up_left
    end
  end

  defp to_rgba(data, %{depth: 16} = header, chunks), do: to_rgba(for(<<high, _low <- data>>, into: <<>>, do: <<high>>), %{header | depth: 8}, chunks)
  defp to_rgba(data, %{color: 6}, _chunks), do: {:ok, data}
  defp to_rgba(data, %{color: 2}, _chunks), do: {:ok, for(<<r, g, b <- data>>, into: <<>>, do: <<r, g, b, 255>>)}
  defp to_rgba(data, %{color: 0}, _chunks), do: {:ok, for(<<g <- data>>, into: <<>>, do: <<g, g, g, 255>>)}
  defp to_rgba(data, %{color: 4}, _chunks), do: {:ok, for(<<g, a <- data>>, into: <<>>, do: <<g, g, g, a>>)}

  defp to_rgba(data, %{color: 3}, %{plte: plte} = chunks) do
    alphas = :binary.bin_to_list(Map.get(chunks, :trns, ""))
    colours = for <<r, g, b <- plte>>, do: {r, g, b}

    # An index past the palette is invalid; it is drawn black rather than refused.
    palette =
      colours
      |> Enum.with_index()
      |> Enum.map(fn {{r, g, b}, index} -> <<r, g, b, Enum.at(alphas, index, 255)>> end)
      |> Kernel.++(List.duplicate(<<0, 0, 0, 255>>, 256 - length(colours)))
      |> List.to_tuple()

    {:ok, for(<<index <- data>>, into: <<>>, do: elem(palette, index))}
  end

  defp to_rgba(_data, %{color: 3}, _chunks), do: {:error, "it has a palette colour type and no palette"}

  # 144 dpi is 2 pixels per point; a picture that names no density, or another unit, has none.
  defp scale(<<per_metre::32, _y::32, 1>>) when per_metre > 0, do: max(round(per_metre / @metre_inches / @point_dpi), 1)
  defp scale(_phys), do: nil
end
