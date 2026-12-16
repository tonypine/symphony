defmodule SymphonyElixir.Runner.QaTarget do
  @moduledoc """
  The window's size and the appearance a QA pass opens its app in: each check's own, and the pass's
  (its target), which Symphony opens the app in wherever no check says (the first start, the
  Gallery's pictures, a check with no setting).

  The target is what the plan's checks name first. A size none names is the app's own `minimum`, when
  it declares one; nothing else is ever put in. The plan's checks left without a value the app has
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

  @doc "`job` with each check's setting opened as `product` can be, and the pass's target as `:qa_target`."
  @spec read(map(), Product.t() | nil) :: map()
  def read(job, product) do
    steps = job |> steps() |> Enum.map(&opened(&1, product))
    target = %{window: named_first(steps, :window) || minimum(product), appearance: named_first(steps, :appearance)}
    job = Map.put(job, :qa_target, target)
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
