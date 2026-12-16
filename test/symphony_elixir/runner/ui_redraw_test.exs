defmodule SymphonyElixir.Runner.UiRedrawTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.PngFixture
  alias SymphonyElixir.Runner.UiRedraw

  # A `size` x `size` picture whose first `changed` pixels are black, the others white.
  defp picture(size, changed, known \\ []) do
    pixels = :binary.copy(<<0, 0, 0, 255>>, changed) <> :binary.copy(<<255, 255, 255, 255>>, size * size - changed)
    {:ok, picture} = size |> PngFixture.encode(size, pixels, 1) |> UiRedraw.read(known)
    picture
  end

  test "an app's own motion, under 1 % of its window, is no redraw; more than that is" do
    white = picture(160, 0)
    refute UiRedraw.differ?(white, picture(160, 0))
    refute UiRedraw.differ?(white, picture(160, 200))
    assert UiRedraw.differ?(white, picture(160, 400))
    assert UiRedraw.differ?(white, picture(160, 160 * 160))
    assert UiRedraw.differ?(white, picture(80, 0)), "another size is another picture"
  end

  test "a picture smaller than a sample is compared whole, and one known is not read again" do
    one = picture(2, 0)
    assert UiRedraw.differ?(one, picture(2, 1))
    assert picture(2, 0, [one]) == one
    assert {:error, _reason} = UiRedraw.read("no picture")
  end
end
