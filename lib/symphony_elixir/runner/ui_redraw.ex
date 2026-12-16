defmodule SymphonyElixir.Runner.UiRedraw do
  @moduledoc """
  Whether an app drew itself again, from pictures of its window: what a switch to light or dark waits
  for (`SymphonyElixir.Runner.UiTools`, `ui_appearance`), instead of a time to pass.

  Two pictures differ when more than 1 % of their pixels do: an app's own motion (a pulse, a cursor,
  a clock) is under it, and light drawn as dark, or a fade still going on, is far over it.
  """

  alias SymphonyElixir.Png

  @moving_share 0.01
  # One pixel in 16 is compared: enough to tell a window's share, at a sixteenth of the time.
  @sampled_bytes 4
  @skipped_bytes 60

  @typedoc "A picture as it is compared: its bytes as the adapter wrote them, and its sampled pixels."
  @type picture :: %{bytes: binary(), size: {pos_integer(), pos_integer()}, samples: [binary()]}

  @doc "The picture a PNG's `bytes` hold, ready to compare. One of the `known` with the same bytes is not decoded again."
  @spec read(binary(), [picture()]) :: {:ok, picture()} | {:error, term()}
  def read(bytes, known \\ []) do
    with nil <- Enum.find(known, &(&1.bytes == bytes)),
         {:ok, %{width: width, height: height, rgba: rgba}} <- Png.decode(bytes) do
      {:ok, %{bytes: bytes, size: {width, height}, samples: samples(rgba)}}
    else
      %{} = same -> {:ok, same}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "Whether `one` and `other` show something else, past an app's own motion."
  @spec differ?(picture(), picture()) :: boolean()
  def differ?(%{bytes: bytes}, %{bytes: bytes}), do: false
  def differ?(%{size: size}, %{size: other}) when size != other, do: true

  def differ?(one, other) do
    changed = one.samples |> Enum.zip(other.samples) |> Enum.count(fn {left, right} -> left != right end)
    changed > length(one.samples) * @moving_share
  end

  # The last pixels, fewer than a step, are left out, unless they are all there is.
  defp samples(rgba) do
    case for(<<pixel::binary-size(@sampled_bytes), _skipped::binary-size(@skipped_bytes) <- rgba>>, do: pixel) do
      [] -> [rgba]
      samples -> samples
    end
  end
end
