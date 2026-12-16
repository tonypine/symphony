defmodule SymphonyElixir.Runner.QaTarget do
  @moduledoc """
  The window's size and the appearance a QA pass opens its app in: each check's own, and the pass's
  (its target), which Symphony opens the app in wherever no check says (the first start, the
  Gallery's pictures, a check with no setting).

  The target is what the plan's checks name first. A size none names is the app's own `minimum`, when
  it declares one; nothing else is ever put in. Checks left without a value the app has are said by
  `unnamed/2`, and Symphony sends them back to the Conductor before any host is taken
  (`SymphonyElixir.QaVerification`). A pass with no check has no one to ask: Symphony's own start
  leaves the value to the app (`left_to_app/2`), and the catalog is drawn in every appearance it
  declares. An app with no window of its own, or that declares no appearance, is opened with none.
  """

  alias SymphonyElixir.RepoManifest.{LaunchSettings, Product, WindowSizes}

  @typedoc "A size, with the name the app declares it by when it does."
  @type window :: %{
          required(:width) => pos_integer(),
          required(:height) => pos_integer(),
          optional(:name) => String.t()
        }
  @type t :: %{window: window() | nil, appearance: String.t() | nil}

  @doc "`job` with each check's setting opened as `product` can be, and the pass's target as `:qa_target`."
  @spec read(map(), Product.t() | nil) :: map()
  def read(job, product) do
    steps = job |> steps() |> Enum.map(&opened(&1, product))
    target = %{window: named_first(steps, :window) || minimum(product), appearance: named_first(steps, :appearance)}
    job = Map.put(job, :qa_target, target)
    if steps == [], do: job, else: put_in(job.journey.steps, steps)
  end

  @doc """
  What the checks of a `job` read for `product` (`read/2`) leave unnamed that the app needs, one line
  a check, with what the app declares.
  """
  @spec unnamed(map(), Product.t() | nil) :: [String.t()]
  def unnamed(%{qa_target: target} = job, product) do
    for step <- steps(job), lacking = step |> Map.get(:setting, target) |> left_to_app(product), lacking != [] do
      "#{step_name(step)} names no #{Enum.map_join(lacking, " and no ", &"`setting.#{&1}` (#{choices(&1, product)})")}"
    end
  end

  @doc """
  What `opening` (a pass's target, a check's setting) names no value for that `product` has: where
  Symphony itself opens the app with none named, the app decides it, as when a person opens it.
  """
  @spec left_to_app(map(), Product.t() | nil) :: [:window | :appearance]
  def left_to_app(opening, product) do
    for {key, true} <- [window: window?(product), appearance: appearance?(product)], is_nil(opening[key]), do: key
  end

  defp choices(:window, product), do: WindowSizes.choices(product)
  defp choices(:appearance, product), do: LaunchSettings.appearance_choices(product)

  defp step_name(%{check_id: id}) when is_binary(id), do: "check #{id}"
  defp step_name(%{number: number}), do: "walkthrough step #{number}"

  defp steps(job), do: job |> Map.get(:journey, %{}) |> Map.get(:steps, [])

  defp named_first(steps, key), do: Enum.find_value(steps, &get_in(&1, [:setting, key]))

  defp opened(%{setting: %{} = setting} = step, product) do
    window = if window?(product), do: named(Map.get(setting, :window), product) || minimum(product)
    appearance = if appearance?(product), do: Map.get(setting, :appearance)
    opened = setting |> Map.merge(%{window: window, appearance: appearance}) |> Map.reject(fn {_key, value} -> is_nil(value) end)
    %{step | setting: opened}
  end

  defp opened(step, _product), do: step

  defp window?(nil), do: false
  defp window?(product), do: WindowSizes.window?(product)

  defp appearance?(nil), do: false
  defp appearance?(product), do: LaunchSettings.appearance?(product)

  defp minimum(product) do
    with true <- window?(product), {width, height} <- WindowSizes.declared(product)["minimum"] do
      %{name: "minimum", width: width, height: height}
    else
      _none -> nil
    end
  end

  defp named(nil, _product), do: nil

  defp named(%{width: width, height: height} = window, product) do
    case WindowSizes.name(product, {width, height}) do
      nil -> window
      name -> Map.put(window, :name, name)
    end
  end
end
