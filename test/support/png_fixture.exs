defmodule SymphonyElixir.PngFixture do
  @moduledoc """
  PNG pictures for tests: `encode/4` writes 8-bit RGBA rows as a PNG whose `pHYs` names its scale,
  as a QA tool's screenshot is written, for `SymphonyElixir.Png.decode/1` to read back.
  """

  @signature <<137, 80, 78, 71, 13, 10, 26, 10>>
  # A metre in inches, for the `pHYs` chunk's pixels per metre.
  @metre_inches 39.3701
  @point_dpi 72

  @doc "Encodes 8-bit RGBA rows as a PNG whose `pHYs` says `scale` pixels per point."
  @spec encode(pos_integer(), pos_integer(), binary(), pos_integer()) :: binary()
  def encode(width, height, rgba, scale) do
    stride = width * 4
    raw = for <<row::binary-size(stride) <- rgba>>, into: <<>>, do: <<0, row::binary>>
    ppm = round(scale * @point_dpi * @metre_inches)

    IO.iodata_to_binary([
      @signature,
      chunk("IHDR", <<width::32, height::32, 8, 6, 0, 0, 0>>),
      chunk("pHYs", <<ppm::32, ppm::32, 1>>),
      chunk("IDAT", :zlib.compress(raw)),
      chunk("IEND", "")
    ])
  end

  defp chunk(type, body), do: [<<byte_size(body)::32>>, type, body, <<:erlang.crc32([type, body])::32>>]
end
