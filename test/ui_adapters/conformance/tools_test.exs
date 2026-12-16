defmodule SymphonyElixir.UiAdapters.ToolsTest do
  # Every QA tool as an agent calls it, on the product `mix ui_adapters.conformance <adapter>
  # --product <product>` names, with its adapter run here as the conformance suite runs it.
  use ExUnit.Case, async: false

  alias SymphonyElixir.McpServer
  alias SymphonyElixir.RepoManifest
  alias SymphonyElixir.RepoManifest.Product
  alias SymphonyElixir.UiAdapterConformance
  alias SymphonyElixir.UiDriver.Session
  alias SymphonyElixir.UiToolsExercise

  @moduletag :ui_tools_exercise
  # The app and its release pair are built in it.
  @moduletag timeout: 5_400_000

  test "every QA tool answers an agent as it must" do
    adapter = UiAdapterConformance.context_from_environment()
    workspace = File.cwd!()
    product = System.fetch_env!("UI_PRODUCT")
    manifest = manifest(product, workspace)
    server = :"ui_tools_exercise_#{System.unique_integer([:positive])}"
    start_supervised!({McpServer, name: server})

    open_session = fn %Product{} ->
      with {:ok, session} <- Session.open(adapter.connect), do: {:ok, %{session: session, adapter: adapter.adapter, capabilities: Session.hello(session).capabilities}}
    end

    platform = adapter.platform |> String.to_existing_atom()

    products =
      for product <- manifest.products do
        if is_map_key(product.ui_by_platform, platform), do: Product.get_on_platform(product, platform), else: product
      end

    result =
      product
      |> UiToolsExercise.subject()
      |> UiToolsExercise.run(%{
        server: server,
        manifest: %{manifest | products: products},
        workspace: workspace,
        evidence_directory: adapter.evidence_directory,
        open_session: open_session,
        capabilities: adapter.capabilities,
        skip: "UI_SKIPPED_TOOLS" |> System.get_env("") |> String.split(",", trim: true)
      })

    assert result == %{failed: [], uncovered: []}
  end

  defp manifest("fixture", _workspace), do: UiToolsExercise.fixture_manifest()
  defp manifest("android-fixture", _workspace), do: UiToolsExercise.android_fixture_manifest()

  defp manifest(_product, workspace) do
    {:ok, manifest} = workspace |> Path.join(".symphony/manifest.yml") |> File.read!() |> RepoManifest.parse()
    manifest
  end
end
