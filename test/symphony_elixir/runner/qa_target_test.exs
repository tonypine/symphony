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

  test "a stored check that names neither, and a pass with no check, read as the app's minimum and its first appearance" do
    minimum = %{window: %{name: "minimum", width: 1440, height: 900}, appearance: "dark"}
    read = QaTarget.read(job([%{source: "live"}]), mac())

    assert read.qa_target == minimum
    assert settings(read) == [Map.put(minimum, :source, "live")]
    assert QaTarget.read(%{}, mac()) == %{qa_target: minimum}
  end

  test "an app that declares no minimum opens at its smallest, and one that declares no size at the one Symphony names" do
    assert %{qa_target: %{window: %{name: "wide"}}} = QaTarget.read(%{}, product(:web, window_sizes: Map.delete(@sizes, "minimum")))
    assert QaTarget.read(%{}, product(:web, [])).qa_target == %{window: %{width: 1440, height: 900}, appearance: nil}
  end

  test "an app with no window of its own and no appearance is opened with neither, whatever a check says" do
    setting = %{source: "live", window: %{width: 1440, height: 900}, appearance: "dark"}
    none = %{window: nil, appearance: nil}

    for product <- [product(:android, []), nil] do
      read = QaTarget.read(job([setting]), product)
      assert read.qa_target == none
      assert settings(read) == [%{source: "live"}]
    end
  end
end
