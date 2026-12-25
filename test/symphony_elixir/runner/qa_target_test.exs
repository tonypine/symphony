defmodule SymphonyElixir.Runner.QaTargetTest do
  # What a QA pass opens its app in, read from the plan's checks and the app's manifest.
  use ExUnit.Case, async: true

  alias SymphonyElixir.RepoManifest.Product
  alias SymphonyElixir.RepoManifest.Product.Ui
  alias SymphonyElixir.Runner.QaTarget

  @appearance %{"appearance" => %{description: "Looks", values: %{"light" => %{}, "dark" => %{}}}}
  @sizes %{"minimum" => {1440, 900}, "wide" => {2460, 1360}}

  defp product(platform, ui), do: %Product{name: "app", kind: :frontend, platform: platform, ui: struct!(Ui, ui)}
  defp mac, do: product(:macos, launch_settings: @appearance, window_sizes: @sizes)
  defp job(settings), do: %{journey: %{steps: for(setting <- settings, do: if(setting, do: %{check_id: "c", setting: setting}, else: %{check_id: "c"}))}}
  defp settings(job), do: Enum.map(job.journey.steps, &Map.get(&1, :setting))

  test "the target is the first check's, each size named as the app declares it" do
    wide = %{source: "live", window: %{width: 2460, height: 1360}, appearance: "light"}
    other = %{source: "live", window: %{width: 2000, height: 1000}, appearance: "dark"}
    read = QaTarget.read(job([nil, wide, other]), mac())

    assert read.qa_target == %{window: %{name: "wide", width: 2460, height: 1360}, appearance: "light"}
    assert settings(read) == [nil, put_in(wide.window[:name], "wide"), other]
  end

  test "a size no check names is the app's own minimum, and an appearance no check names is none" do
    minimum = %{name: "minimum", width: 1440, height: 900}
    read = QaTarget.read(job([%{source: "live"}]), mac())

    assert read.qa_target == %{window: minimum, appearance: nil}
    assert settings(read) == [%{source: "live", window: minimum}]
    # Its Gallery is drawn at the minimum alone.
    assert read.gallery_windows == [minimum]
    assert QaTarget.read(%{}, mac()) == %{qa_target: %{window: minimum, appearance: nil}, gallery_windows: [minimum]}

    # Wherever the manifest lists it.
    last = product(:macos, window_sizes: @sizes, window_sizes_order: ["wide", "minimum"])
    assert %{qa_target: %{window: ^minimum}, gallery_windows: [^minimum]} = QaTarget.read(%{}, last)
  end

  test "with no minimum declared, the app opens at the first size it lists, and its Gallery is drawn at every one" do
    phone = %{name: "phone", width: 390, height: 844}
    desktop = %{name: "desktop", width: 1440, height: 900}
    sizes = %{"desktop" => {1440, 900}, "phone" => {390, 844}}
    site = &product(:web, window_sizes: sizes, window_sizes_order: &1)

    read = QaTarget.read(job([%{source: "live"}]), site.(["phone", "desktop"]))
    assert read.qa_target.window == phone
    assert settings(read) == [%{source: "live", window: phone}]
    assert read.gallery_windows == [phone, desktop]
    assert %{qa_target: %{window: ^desktop}, gallery_windows: [^desktop, ^phone]} = QaTarget.read(%{}, site.(["desktop", "phone"]))

    # A size a check names is the only one.
    named = QaTarget.read(job([nil, %{source: "live", window: %{width: 390, height: 844}}]), site.(["desktop", "phone"]))
    assert {named.qa_target.window, named.gallery_windows} == {phone, [phone]}
  end

  test "with no size declared, nothing stands in for one no check names" do
    assert QaTarget.read(%{}, product(:web, [])) == %{qa_target: %{window: nil, appearance: nil}, gallery_windows: []}
  end

  test "each check of the plan left without a value the app has is said, with what the app declares" do
    wide_only = product(:macos, launch_settings: @appearance, window_sizes: Map.delete(@sizes, "minimum"))
    named = %{source: "live", window: %{width: 2000, height: 1000}, appearance: "dark"}

    assert QaTarget.unnamed(job([named, %{source: "live"}]), wide_only) == [
             "check c names no `setting.window`, the size its app opens at: app declares `wide` (2460x1360 px); or give {width, height} in px.",
             "check c names no `setting.appearance`: app takes one of `dark`, `light`"
           ]

    # A check with no setting opens in what another names for the pass; alone, nothing says.
    assert QaTarget.unnamed(job([nil, named]), mac()) == []
    assert ["check c names no `setting.window`" <> _, "check c names no `setting.appearance`" <> _] = QaTarget.unnamed(job([nil]), mac())

    # A step of a ticket's own walkthrough is no check: no plan can name more of it.
    assert QaTarget.unnamed(%{journey: %{steps: [%{number: 2}]}}, mac()) == []

    assert QaTarget.unnamed(%{}, mac()) == []
    assert QaTarget.unnamed(job([%{source: "live"}]), product(:android, [])) == []
    assert QaTarget.unnamed(job([nil]), nil) == []
  end

  test "a check a recorded test proves is asked for nothing, and still names what the others open in" do
    proved = %{check_id: "a", proof: %{by: :test, test: "home_test.exs"}}
    setting = %{source: "live", window: %{width: 2460, height: 1360}, appearance: "dark"}
    live = %{check_id: "b", proof: %{by: :qa}}
    steps = fn steps -> %{journey: %{steps: steps}} end

    assert QaTarget.unnamed(steps.([live, Map.put(proved, :setting, setting)]), mac()) == []
    assert QaTarget.unnamed(steps.([Map.put(proved, :setting, %{source: "live"})]), mac()) == []
    assert ["check b names no `setting.window`" <> _, "check b names no `setting.appearance`" <> _] = QaTarget.unnamed(steps.([proved, live]), mac())
  end

  test "an app with no window of its own and no appearance is opened with neither, whatever a check says" do
    setting = %{source: "live", window: %{width: 1440, height: 900}, appearance: "dark"}
    none = %{window: nil, appearance: nil}

    for product <- [product(:android, []), nil] do
      read = QaTarget.read(job([setting]), product)
      assert read.qa_target == none
      assert read.gallery_windows == []
      assert settings(read) == [%{source: "live"}]
    end
  end
end
