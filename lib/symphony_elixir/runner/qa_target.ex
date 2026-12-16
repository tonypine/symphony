defmodule SymphonyElixir.Runner.QaTarget do
  @moduledoc """
  The window's size and the appearance a QA pass opens its app in, read once, when the pass's job
  is: each check's own, and the pass's (its target), which Symphony opens the app in wherever no
  check says (the first start, the Gallery's pictures, a step with no setting).

  The target is the first check's. With none, it is the app's `minimum` size and the first
  appearance it declares. A stored check that names no size or no appearance (a plan written before
  they were asked for) reads the same way. An app with no window of its own, or that declares no
  appearance, is opened with none.
  """

  alias SymphonyElixir.RepoManifest.{LaunchSettings, Product, WindowSizes}

  @typedoc "A size, with the name the app declares it by when it does."
  @type window :: %{
          required(:width) => pos_integer(),
          required(:height) => pos_integer(),
          optional(:name) => String.t()
        }
  @type t :: %{window: window() | nil, appearance: String.t() | nil}

  # The size Symphony opens an app at when neither a check nor the app's manifest names one.
  @undeclared_size {1440, 900}

  @doc "`job` with each check's setting opened as `product` can be, and the pass's target as `:qa_target`."
  @spec read(map(), Product.t() | nil) :: map()
  def read(job, product) do
    own = %{window: own_window(product), appearance: own_appearance(product)}
    steps = job |> Map.get(:journey, %{}) |> Map.get(:steps, []) |> Enum.map(&opened(&1, product, own))
    first = Enum.find_value(steps, own, &Map.get(&1, :setting))

    job = Map.put(job, :qa_target, %{window: Map.get(first, :window), appearance: Map.get(first, :appearance)})
    if steps == [], do: job, else: put_in(job.journey.steps, steps)
  end

  defp opened(%{setting: %{} = setting} = step, product, own) do
    window = own.window && named(Map.get(setting, :window) || own.window, product)
    appearance = own.appearance && (Map.get(setting, :appearance) || own.appearance)
    opened = setting |> Map.merge(%{window: window, appearance: appearance}) |> Map.reject(fn {_key, value} -> is_nil(value) end)
    %{step | setting: opened}
  end

  defp opened(step, _product, _own), do: step

  defp own_window(nil), do: nil

  defp own_window(product) do
    if WindowSizes.window?(product), do: sized(WindowSizes.declared(product)["minimum"] || WindowSizes.smallest(product) || @undeclared_size, product)
  end

  defp sized({width, height}, product), do: named(%{width: width, height: height}, product)

  defp named(%{width: width, height: height} = window, product) do
    case WindowSizes.name(product, {width, height}) do
      nil -> window
      name -> Map.put(window, :name, name)
    end
  end

  defp own_appearance(nil), do: nil

  defp own_appearance(product) do
    if Map.has_key?(LaunchSettings.settings(product), "appearance"), do: product |> LaunchSettings.values("appearance") |> List.first()
  end
end
