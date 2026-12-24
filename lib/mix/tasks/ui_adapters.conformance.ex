defmodule Mix.Tasks.UiAdapters.Conformance do
  use Mix.Task

  alias SymphonyElixir.UiDriver.{Adapter, Capabilities}

  @shortdoc "Runs the UI driver conformance suite against one adapter"

  @moduledoc """
  Runs the UI driver conformance suite (`test/ui_adapters/conformance`) against one adapter in
  `adapters/<adapter>/`, through `SymphonyElixir.UiDriver.Session`, the client the QA tools use.

      mix ui_adapters.conformance <adapter> [--fixture <name>] [--adapters-directory <path>]

  The adapter's name is `<platform>-<tool>`. Its `capabilities.json` is checked first, then the
  suite runs, in order: the core verbs, each group (a group the adapter declares `unsupported`
  must answer `gap`), then the error semantics (a stale handle after a view change, a bounded
  timeout, the declared gaps). `--fixture` picks a fixture of the adapter's `conformance.json`
  (`main` by default); `--adapters-directory` is where the adapters' folders are (`adapters`).

      mix ui_adapters.conformance <adapter> --product <product> [--skip <tool>,...]

  With `--product`, the app is a product of this repository's manifest (`.symphony/manifest.yml`,
  such as `mac-app`; `fixture` and `android-fixture`: the web and Android conformance fixtures, which
  that manifest does not have), built and started as a QA pass does, and what runs is every QA tool as an
  agent calls it, with right and wrong arguments, through the run's MCP session
  (`test/support/ui_tools_exercise.exs`), each call printed with its time, its answer and its
  pictures. `--skip` leaves tools or variants out (`ui_install,ui_update_feed`).
  """

  @switches [fixture: :string, adapters_directory: :string, product: :string, skip: :string]
  @suite "test/ui_adapters/conformance"

  @impl Mix.Task
  def run(args) do
    {opts, arguments} = OptionParser.parse!(args, strict: @switches)
    tag = if opts[:product], do: "ui_tools_exercise", else: "ui_adapter_conformance"
    run_suite(adapter_argument(arguments), opts, tag)
  end

  @doc "Runs the tests of the suite tagged `tag` on `adapter` (`adapters_directory`, `fixture`, `product` and `skip` as the switches), once its folder is sound."
  @spec run_suite(String.t(), keyword(), String.t()) :: term()
  def run_suite(adapter, opts, tag) do
    folder = opts |> Keyword.get(:adapters_directory, "adapters") |> Path.join(adapter) |> Path.expand()
    fixture = Keyword.get(opts, :fixture, Adapter.default_fixture())

    with :ok <- folder_exists(folder),
         {:ok, _capabilities} <- capabilities(folder, adapter),
         {:ok, _fixture} <- Adapter.fixture(folder, fixture) do
      System.put_env(%{"UI_ADAPTER" => adapter, "UI_ADAPTER_DIRECTORY" => folder, "UI_ADAPTER_FIXTURE" => fixture})
      System.put_env(%{"UI_PRODUCT" => Keyword.get(opts, :product, ""), "UI_SKIPPED_TOOLS" => Keyword.get(opts, :skip, "")})
      # Tests swap the runner; `mix test` runs the suite, which the test helper otherwise excludes.
      runner = Application.get_env(:symphony_elixir, :ui_adapters_conformance_runner, &Mix.Task.run("test", &1))
      runner.([@suite, "--include", tag, "--seed", "0", "--max-cases", "1", "--slowest", "25"])
    else
      {:error, message} -> Mix.raise("ui_adapters.conformance: " <> message)
    end
  end

  defp adapter_argument([adapter]) do
    if Adapter.valid_name?(adapter),
      do: adapter,
      else: Mix.raise("ui_adapters.conformance: #{inspect(adapter)} is not an adapter name: <platform>-<tool>, such as web-playwright")
  end

  defp adapter_argument(_arguments), do: Mix.raise("usage: mix ui_adapters.conformance <adapter> [--fixture <name>]")

  defp folder_exists(folder) do
    if File.dir?(folder), do: :ok, else: {:error, "#{folder} does not exist"}
  end

  defp capabilities(folder, adapter) do
    case Capabilities.load(Adapter.capabilities_path(folder)) do
      {:ok, %Capabilities{adapter: ^adapter}} = loaded -> loaded
      {:ok, %Capabilities{adapter: other}} -> {:error, "#{Adapter.capabilities_path(folder)} names the adapter #{other}, not #{adapter}"}
      {:error, {:invalid, problems}} -> {:error, "#{Adapter.capabilities_path(folder)} is invalid: #{Enum.join(problems, "; ")}"}
    end
  end
end
