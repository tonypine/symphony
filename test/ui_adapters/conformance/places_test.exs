defmodule SymphonyElixir.UiAdapters.PlacesTest do
  # `mix ui_places.check <adapter> --product <product>`: the product's places, opened and proved on its
  # app with the adapter run here as the conformance suite runs it.
  use ExUnit.Case, async: false

  alias SymphonyElixir.RepoManifest
  alias SymphonyElixir.RepoManifest.{Places, Product}
  alias SymphonyElixir.Runner.{AppEnvironment, UiSessions}
  alias SymphonyElixir.UiAdapterConformance
  alias SymphonyElixir.UiDriver.Session
  alias SymphonyElixir.UiToolsExercise

  @moduletag :ui_places_check
  # The app is built in it.
  @moduletag timeout: 5_400_000

  test "every place opens from another one, and its proof is its own" do
    adapter = UiAdapterConformance.context_from_environment()
    platform = String.to_existing_atom(adapter.platform)
    name = System.fetch_env!("UI_PRODUCT")
    manifest = manifest(name)
    product = manifest.products |> Enum.find(&(&1.name == name)) |> Product.get_on_platform(platform)

    open_session = fn %Product{} ->
      with {:ok, session} <- Session.open(adapter.connect), do: {:ok, %{session: session, adapter: adapter.adapter, capabilities: Session.hello(session).capabilities}}
    end

    {:ok, pass} =
      UiSessions.start_link(
        manifest: %{manifest | products: [product]},
        workspace: File.cwd!(),
        evidence_directory: adapter.evidence_directory,
        open_session: open_session,
        built: if(System.get_env("UI_BUILT") == "true", do: target_builds(product), else: []),
        # A check killed before its end (a cancelled job) leaves the app's server on its port: the next stops it.
        app_options: [records_dir: AppEnvironment.default_records_dir()]
      )

    names =
      case "UI_PLACES" |> System.get_env("") |> String.split(",", trim: true) do
        [] -> product |> Places.declared() |> Map.keys() |> Enum.sort()
        names -> names
      end

    window = if is_map_key(product.ui.window_sizes, "minimum"), do: "minimum"
    settings = if is_map_key(product.ui.launch_settings, "appearance"), do: %{"appearance" => "dark"}, else: %{}
    started = System.monotonic_time(:millisecond)
    asked = %{"product" => name, "places" => names, "window" => window, "settings" => settings}
    %{"output" => output, "success" => success} = UiSessions.check_places(pass, asked)
    GenServer.stop(pass, :normal, :infinity)

    assert success, output
    checked = Jason.decode!(output)["checked"]

    for %{"place" => place} = outcome <- checked,
        do: IO.puts("#{if outcome["problem"], do: "FAIL", else: "PASS"}  #{place} (#{outcome["opened_ms"]} ms)#{if why = outcome["problem"], do: ": " <> why}")

    IO.puts("#{length(checked)} places in #{System.monotonic_time(:millisecond) - started} ms")
    assert [] == for(%{"place" => place, "problem" => problem} <- checked, do: "#{place}: #{problem}")
  end

  defp target_builds(product), do: for(%{name: name, run: run} <- product.app.builds, name == product.ui.target[:build], do: run)

  defp manifest("fixture"), do: UiToolsExercise.fixture_manifest()
  defp manifest("android-fixture"), do: UiToolsExercise.android_fixture_manifest()

  defp manifest(_product) do
    {:ok, manifest} = ".symphony/manifest.yml" |> File.read!() |> RepoManifest.parse()
    manifest
  end
end
