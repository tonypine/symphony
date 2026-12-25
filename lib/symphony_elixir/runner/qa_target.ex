defmodule SymphonyElixir.Runner.QaTarget do
  @moduledoc """
  The window's size and the appearance a QA pass opens its app in: each check's own, and the pass's
  (its target), which Symphony opens the app in wherever no check says (the first start, the
  Gallery's pictures, a check with no setting).

  The target is what the plan's checks name first. A size none names is the one the app itself opens at
  (`SymphonyElixir.RepoManifest.WindowSizes.get_opening_size/1`: its `minimum`, else the first it declares);
  nothing else is ever put in. The Gallery is drawn at the target's size when a check names one, else at the
  app's own (`WindowSizes.get_gallery_sizes/1`: its `minimum`, else every size it declares). The plan's checks left without a value the app has
  are said by `unnamed/2`, and Symphony sends them back to the Conductor before any host is taken
  (`SymphonyElixir.QaVerification`). A pass with no check of a plan has no one to ask: Symphony's own
  start leaves the value to the app (`SymphonyElixir.TicketPlan.Opening.left_to_app/2`), and the
  catalog is drawn in every appearance it declares. An app with no window of its own, or that declares no appearance, is opened with none.
  """

  alias SymphonyElixir.RepoManifest.{LaunchSettings, Product, WindowSizes}
  alias SymphonyElixir.TicketPlan.Opening
  alias SymphonyElixir.Walkthrough

  @typedoc "A size, with the name the app declares it by when it does."
  @type window :: %{
          required(:width) => pos_integer(),
          required(:height) => pos_integer(),
          optional(:name) => String.t()
        }
  @type t :: %{window: window() | nil, appearance: String.t() | nil}

  @doc """
  `job` with each check's setting opened as `product` can be, the pass's target as `:qa_target`, and the
  windows its Gallery is drawn at as `:gallery_windows`.
  """
  @spec read(map(), Product.t() | nil) :: map()
  def read(job, product) do
    named? = job |> steps() |> named_first(:window) |> is_map()
    steps = job |> steps() |> Enum.map(&opened(&1, product))
    window = named_first(steps, :window) || opening_window(product)
    gallery_windows = if named?, do: List.wrap(window), else: gallery_windows(product)
    target = %{window: window, appearance: named_first(steps, :appearance)}
    job = Map.merge(job, %{qa_target: target, gallery_windows: gallery_windows})
    if steps == [], do: job, else: put_in(job.journey.steps, steps)
  end

  @doc """
  What the plan's checks among the steps of `job` leave unnamed that `product` has, by the rule the
  plan is written by (`SymphonyElixir.TicketPlan.Opening.unnamed/3`). A step of a ticket's own
  walkthrough is no check: no plan can name more of it, so the session names both as it starts the app.
  A step a recorded test proves is walked by no session, so it is asked for nothing; what it names
  still counts for the others, as it does in `read/2`.
  """
  @spec unnamed(map(), Product.t() | nil) :: [String.t()]
  def unnamed(job, product) do
    steps = for %{check_id: _id} = step <- steps(job), do: step
    checks = for step <- steps, do: %{id: step.check_id, setting: Map.get(step, :setting)}
    proved_ids = for step <- steps, Walkthrough.named_test?(step), do: step.check_id
    Opening.unnamed(checks, proved_ids, fn _check -> [product] end)
  end

  defp steps(job), do: job |> Map.get(:journey, %{}) |> Map.get(:steps, [])

  defp named_first(steps, key), do: Enum.find_value(steps, &get_in(&1, [:setting, key]))

  defp opened(%{setting: %{} = setting} = step, product) do
    window = if window?(product), do: named(Map.get(setting, :window), product) || opening_window(product)
    appearance = if appearance?(product), do: Map.get(setting, :appearance)
    opened = setting |> Map.merge(%{window: window, appearance: appearance}) |> Map.reject(fn {_key, value} -> is_nil(value) end)
    %{step | setting: opened}
  end

  defp opened(step, _product), do: step

  defp window?(nil), do: false
  defp window?(product), do: WindowSizes.window?(product)

  defp appearance?(nil), do: false
  defp appearance?(product), do: LaunchSettings.appearance?(product)

  defp opening_window(product), do: if(window?(product), do: declared_window(WindowSizes.get_opening_size(product)))
  defp gallery_windows(product), do: if(window?(product), do: Enum.map(WindowSizes.get_gallery_sizes(product), &declared_window/1), else: [])

  defp declared_window(nil), do: nil
  defp declared_window({name, {width, height}}), do: %{name: name, width: width, height: height}

  defp named(nil, _product), do: nil

  defp named(%{width: width, height: height} = window, product) do
    case WindowSizes.name(product, {width, height}) do
      nil -> window
      name -> Map.put(window, :name, name)
    end
  end
end
