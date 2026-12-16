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

  @doc """
  The width `asked` names, for an entry a catalog draws with no window: a declared size's name, or a
  number of px. Refused as `resolve/2` refuses.
  """
  @spec resolve_width(Product.t(), term()) :: {:ok, pos_integer()} | {:error, String.t()}
  def resolve_width(%Product{}, nil), do: {:error, "`width` is missing: whoever has an entry drawn says at what width, and there is no default."}

  def resolve_width(%Product{name: name} = product, asked) when is_binary(asked) do
    case declared(product) do
      %{^asked => {width, _height}} -> {:ok, width}
      _other -> {:error, "`width` is #{Jason.encode!(asked)}, which is not a size #{name} declares."}
    end
  end

  def resolve_width(%Product{}, asked) do
    if side?(asked), do: {:ok, asked}, else: {:error, "`width` is #{Jason.encode!(asked)}, not a whole number of px from #{@least_side} to #{@most_side}."}
  end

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

  @doc "A `window` the product takes, for a call to show: a size it declares, by name (its `minimum` when it has one), or the shape of a size."
  @spec example(Product.t()) :: String.t() | map()
  def example(%Product{} = product) do
    case product |> declared() |> Map.keys() |> Enum.sort_by(&{&1 != "minimum", &1}) do
      [] -> %{"width" => "<px>", "height" => "<px>"}
      [name | _others] -> name
    end
  end

  @doc "A `width` the product's catalog takes, for a call to show (`example/1`)."
  @spec example_width(Product.t()) :: String.t()
  def example_width(%Product{} = product), do: with(%{} <- example(product), do: "<px>")

  defp describe({name, {width, height}}), do: "`#{name}` (#{width}x#{height} px)"
end
