defmodule SymphonyElixir.PngTest do
  use ExUnit.Case, async: true

  import Bitwise

  alias SymphonyElixir.Png

  @signature <<137, 80, 78, 71, 13, 10, 26, 10>>
  @white <<255, 255, 255, 255>>
  @black <<0, 0, 0, 255>>

  # A picture `width` by `height`, white with the black `boxes` (`{x, y, width, height}`) on it.
  defp drawing(width, height, boxes) do
    for y <- 0..(height - 1), x <- 0..(width - 1), into: <<>>, do: if(Enum.any?(boxes, &inside?(&1, x, y)), do: @black, else: @white)
  end

  defp inside?({bx, by, bw, bh}, x, y), do: x >= bx and x < bx + bw and y >= by and y < by + bh

  # -- pictures the tests write ---------------------------------------------------------

  defp png(width, height, color, depth, data, opts \\ []) do
    channels = Map.get(%{0 => 1, 2 => 3, 3 => 1, 4 => 2, 6 => 4}, color, 1)
    bpp = max(div(channels * depth, 8), 1)
    stride = div(width * channels * depth, 8)
    filters = Keyword.get(opts, :filters, [0])
    rows = if stride == 0, do: [], else: for(<<row::binary-size(stride) <- data>>, do: row)

    {raw, _prev} =
      rows
      |> Enum.with_index()
      |> Enum.reduce({[], :binary.copy(<<0>>, stride)}, fn {row, index}, {acc, prev} ->
        type = Enum.at(filters, rem(index, length(filters)))
        {[acc, <<type>>, filter(type, row, prev, bpp)], row}
      end)

    ihdr = <<width::32, height::32, depth, color, 0, 0, Keyword.get(opts, :interlace, 0)>>
    chunks = [{"IHDR", ihdr} | Keyword.get(opts, :before, [])] ++ [{"IDAT", Keyword.get(opts, :idat, :zlib.compress(IO.iodata_to_binary(raw)))}, {"IEND", ""}]
    IO.iodata_to_binary([@signature | Enum.map(chunks, fn {type, body} -> chunk(type, body) end)])
  end

  defp chunk(type, body), do: [<<byte_size(body)::32>>, type, body, <<:erlang.crc32([type, body])::32>>]

  defp filter(0, row, _prev, _bpp), do: row

  defp filter(type, row, prev, bpp) do
    for index <- 0..(byte_size(row) - 1), into: <<>> do
      left = if index >= bpp, do: :binary.at(row, index - bpp), else: 0
      up_left = if index >= bpp, do: :binary.at(prev, index - bpp), else: 0
      <<band(:binary.at(row, index) - predict(type, left, :binary.at(prev, index), up_left), 255)>>
    end
  end

  defp predict(1, left, _up, _up_left), do: left
  defp predict(2, _left, up, _up_left), do: up
  defp predict(3, left, up, _up_left), do: div(left + up, 2)

  defp predict(4, left, up, up_left) do
    estimate = left + up - up_left
    {a, b, c} = {abs(estimate - left), abs(estimate - up), abs(estimate - up_left)}

    cond do
      a <= b and a <= c -> left
      b <= c -> up
      true -> up_left
    end
  end

  defp noise(bytes, seed) do
    :rand.seed(:exsss, {seed, seed, seed})
    for _byte <- 1..bytes, into: <<>>, do: <<:rand.uniform(256) - 1>>
  end

  # -- decoding -----------------------------------------------------------------------

  describe "decode/1" do
    test "reads RGBA rows under every row filter and the scale in pHYs" do
      rgba = noise(9 * 8 * 4, 7)
      phys = {"pHYs", <<5669::32, 5669::32, 1>>}
      text = {"tEXt", "Software\0another encoder"}

      assert {:ok, %{width: 9, height: 8, rgba: ^rgba, scale: 2}} = Png.decode(png(9, 8, 6, 8, rgba, filters: [0, 1, 2, 3, 4, 4, 4, 4], before: [phys, text]))

      # The same picture written by Symphony reads back the same.
    end

    test "reads RGB, grey, grey with alpha, 16-bit and palette pictures as RGBA" do
      assert {:ok, %{rgba: <<1, 2, 3, 255, 4, 5, 6, 255>>, scale: nil}} = Png.decode(png(2, 1, 2, 8, <<1, 2, 3, 4, 5, 6>>, filters: [1]))
      assert {:ok, %{rgba: <<9, 9, 9, 255>>}} = Png.decode(png(1, 1, 0, 8, <<9>>))
      assert {:ok, %{rgba: <<9, 9, 9, 128>>}} = Png.decode(png(1, 1, 4, 8, <<9, 128>>))
      assert {:ok, %{rgba: <<1, 2, 3, 4>>}} = Png.decode(png(1, 1, 6, 16, <<1, 99, 2, 99, 3, 99, 4, 99>>, filters: [3]))

      palette = [before: [{"PLTE", <<10, 20, 30, 40, 50, 60>>}, {"tRNS", <<0>>}]]
      assert {:ok, %{rgba: <<10, 20, 30, 0, 40, 50, 60, 255, 0, 0, 0, 255>>}} = Png.decode(png(3, 1, 3, 8, <<0, 1, 7>>, palette))

      # A density in another unit than the metre names no scale.
      assert {:ok, %{scale: nil}} = Png.decode(png(1, 1, 0, 8, <<9>>, before: [{"pHYs", <<1::32, 1::32, 0>>}]))
    end

    test "reads a picture larger than one piece of its zlib stream" do
      rgba = drawing(300, 200, [{10, 10, 5, 5}])
      assert {:ok, %{width: 300, height: 200, rgba: ^rgba}} = Png.decode(png(300, 200, 6, 8, rgba))
    end

    test "says why it cannot read a picture" do
      ok = png(1, 1, 0, 8, <<9>>)
      assert Png.decode("GIF89a") == {:error, "it is not a PNG"}
      assert Png.decode(binary_part(ok, 0, byte_size(ok) - 6)) == {:error, "it ends before its last chunk"}
      assert Png.decode(@signature <> IO.iodata_to_binary(chunk("IEND", ""))) == {:error, "its header is missing or malformed"}
      assert Png.decode(png(0, 1, 0, 8, "")) == {:error, "its header is missing or malformed"}
      assert Png.decode(png(1, 1, 0, 8, <<9>>, interlace: 1)) == {:error, "it is interlaced, which Symphony does not read"}
      assert Png.decode(png(8, 1, 0, 1, <<0>>)) == {:error, "Symphony does not read colour type 0 at 1 bits"}
      assert Png.decode(png(1, 1, 3, 16, <<0, 0>>)) == {:error, "Symphony does not read colour type 3 at 16 bits"}
      assert Png.decode(png(1, 1, 5, 8, <<0>>)) == {:error, "Symphony does not read colour type 5 at 8 bits"}

      huge = @signature <> IO.iodata_to_binary([chunk("IHDR", <<10_000::32, 5_000::32, 8, 6, 0, 0, 0>>), chunk("IEND", "")])
      assert Png.decode(huge) == {:error, "it is 10000×5000 pixels, over 40000000"}

      assert Png.decode(png(1, 1, 0, 8, <<9>>, idat: "not zlib")) == {:error, "its image data is not a zlib stream"}
      assert Png.decode(png(1, 1, 0, 8, <<9>>, idat: :zlib.compress(<<0, 9, 9, 9>>))) == {:error, "its image data is longer than its rows"}
      assert Png.decode(png(2, 2, 0, 8, <<9, 9, 9, 9>>, idat: :zlib.compress(<<0, 9>>))) == {:error, "its image data is shorter than its rows"}
      assert Png.decode(png(1, 1, 0, 8, <<9>>, idat: :zlib.compress(<<7, 9>>))) == {:error, "a row has the unknown filter 7"}
      assert Png.decode(png(1, 1, 3, 8, <<0>>)) == {:error, "it has a palette colour type and no palette"}
    end
  end

  # -- reading an evidence picture ---------------------------------------------------------
end
