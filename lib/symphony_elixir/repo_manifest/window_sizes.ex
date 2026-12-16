defmodule SymphonyElixir.RepoManifest.WindowSizes do
  @moduledoc """
  The sizes a product's window is made for (its part's `ui.<platform>.window_sizes`): each a name and
  a width and height in the px the app is laid out in, as every QA tool takes them, whatever the
  screen's density. They are the app's own, never a default of a tool: whoever opens the app names one,
  or gives a size (`ui_start_app`'s `window`, a plan check's `setting.window`). Only a macOS app and a
  web app have a window of their own to size; a phone's is its device's.
  """

  alias SymphonyElixir.RepoManifest.Product

  @windowed_platforms [:macos, :web]
  # What an adapter's resize takes (priv/ui_driver/protocol.schema.json, resize_params).
  @least_side 100
  @most_side 16_384

  @typedoc "A window's width and height, in px."
  @type size :: {pos_integer(), pos_integer()}

  @doc "The platforms whose apps have a window of their own to size."
  @spec platforms() :: [atom()]
  def platforms, do: @windowed_platforms

  @doc "Whether the product has a window of its own to size."
  @spec window?(Product.t()) :: boolean()
  def window?(%Product{platform: platform}), do: platform in @windowed_platforms

  @doc "The sizes the product declares, by name; none for one that declares none."
  @spec declared(Product.t()) :: %{optional(String.t()) => size()}
  def declared(%Product{ui: %Product.Ui{window_sizes: sizes}}), do: sizes
  def declared(%Product{}), do: %{}

  @doc "The name the product declares `size` by; nil when it declares no such size."
  @spec name(Product.t(), size()) :: String.t() | nil
  def name(%Product{} = product, size), do: Enum.find_value(Enum.sort(declared(product)), fn {name, declared} -> declared == size && name end)

  @doc "The least size the product declares; nil for one that declares none."
  @spec smallest(Product.t()) :: size() | nil
  def smallest(%Product{} = product), do: product |> declared() |> Map.values() |> Enum.min(fn -> nil end)

  @doc """
  The size `asked` names: a declared size's name, or `{width, height}` in px. Refused with what is
  wrong, in words an agent can act on (`choices/1` says what it may give).
  """
  @spec resolve(Product.t(), term()) :: {:ok, size()} | {:error, String.t()}
  def resolve(%Product{}, nil), do: {:error, "`window` is missing: whoever opens the app says at what size, and there is no default."}

  def resolve(%Product{name: name} = product, asked) when is_binary(asked) do
    case declared(product) do
      %{^asked => size} -> {:ok, size}
      _other -> {:error, "`window` is #{Jason.encode!(asked)}, which is not a size #{name} declares."}
    end
  end

  def resolve(%Product{}, %{"width" => width, "height" => height} = asked) when map_size(asked) == 2 do
    if side?(width) and side?(height), do: {:ok, {width, height}}, else: {:error, not_a_size(asked)}
  end

  def resolve(%Product{}, asked), do: {:error, not_a_size(asked)}

  defp side?(side), do: is_integer(side) and side in @least_side..@most_side

  defp not_a_size(asked), do: "`window` is #{Jason.encode!(asked)}, not a size: {width, height}, two whole numbers of px from #{@least_side} to #{@most_side}."

  @doc "What `window` may be for the product: its declared sizes, or any size."
  @spec choices(Product.t()) :: String.t()
  def choices(%Product{name: name} = product) do
    case product |> declared() |> Enum.sort() do
      [] -> "#{name} declares no sizes (ui.window_sizes in .symphony/manifest.yml): give {width, height} in px."
      sizes -> "#{name} declares #{Enum.map_join(sizes, ", ", &describe/1)}; or give {width, height} in px."
    end
  end

  @doc "A `window` the product takes, for a call to show: its smallest declared size's name, or a size."
  @spec example(Product.t()) :: String.t() | map()
  def example(%Product{} = product) do
    case smallest(product) do
      nil -> %{"width" => 1440, "height" => 900}
      size -> name(product, size)
    end
  end

  defp describe({name, {width, height}}), do: "`#{name}` (#{width}x#{height} px)"
end
