defmodule SymphonyElixir.RepoManifest.Upgrade do
  @moduledoc """
  Makes a v5 repo manifest a v6 one, in memory: nothing is written to the repository, whose file
  stays v5 until a person moves it.

  - The top-level `qa` (the whole app running) moves under the product it starts, as its `app`: the
    first `backend` product, else the first `frontend` one. Its `host` stays the app's (`app.host`).
    A `qa` with no such product has nowhere to go, and the manifest is invalid.
  - The v5 end-to-end tests (`macos/Tests/window-tests.json` at the same commit, which v6 drops) become one
    end-to-end suite, `e2e: {tool: xcuitest, run, needs: [desktop]}`, on the first `macos` frontend
    product: `run` is the first test's `xcodebuild test` line with every test's `-only-testing`
    target, so the suite runs them all. A test marked `off` is left out, and each test's `covers`
    is dropped: the suite runs whole when a change touches the product.

  The result is checked against the v6 schema by the caller (`SymphonyElixir.RepoManifest`).
  """

  @v5_e2e_tests_path "macos/Tests/window-tests.json"
  @only_testing "-only-testing"

  @doc "Where a v5 repository declares its end-to-end tests, which the upgrade reads at the manifest's commit."
  @spec v5_e2e_tests_path() :: String.t()
  def v5_e2e_tests_path, do: @v5_e2e_tests_path

  @doc """
  The v6 manifest a v5 one (`raw`, as YAML decodes it) is, with its end-to-end tests (`e2e_tests`,
  `macos/Tests/window-tests.json` as JSON decodes it, nil when the commit has none) as a product's
  end-to-end suite (see the moduledoc).
  """
  @spec v5_to_v6(map(), map() | nil) :: {:ok, map()} | {:error, {:invalid, [String.t()]}}
  def v5_to_v6(%{} = raw, e2e_tests) do
    with {:ok, document} <- move_qa(Map.put(raw, "version", 6)),
         {:ok, suite} <- suite(e2e_tests) do
      put_suite(document, suite)
    end
  end

  defp move_qa(%{"qa" => qa} = document) do
    {_qa, document} = Map.pop(document, "qa")
    products = Map.get(document, "products", [])

    case index_of(products, "backend") || index_of(products, "frontend") do
      nil ->
        invalid("#/qa: a v6 manifest keeps the app running under the product it starts (products[].app), and this manifest has no backend or frontend product to move it to")

      index ->
        {:ok, Map.put(document, "products", List.update_at(products, index, &Map.put(&1, "app", qa)))}
    end
  end

  defp move_qa(document), do: {:ok, document}

  defp index_of(products, kind), do: Enum.find_index(products, &(is_map(&1) and &1["kind"] == kind))

  # The one `xcodebuild test` line that runs every test that is on; nil when none is.
  defp suite(nil), do: {:ok, nil}

  defp suite(%{"tests" => tests}) when is_list(tests) do
    if Enum.all?(tests, &(is_map(&1) and is_binary(&1["run"]))) do
      case Enum.reject(tests, &is_binary(&1["off"])) do
        [] -> {:ok, nil}
        [first | _rest] = on -> {:ok, run_line(first["run"], on)}
      end
    else
      invalid("#{@v5_e2e_tests_path}: every test needs a `run` line")
    end
  end

  defp suite(_e2e_tests), do: invalid("#{@v5_e2e_tests_path} has no `tests` list")

  defp run_line(first_run, tests) do
    targets = tests |> Enum.flat_map(&only_testing(OptionParser.split(&1["run"]))) |> Enum.uniq()
    Enum.join(without_only_testing(OptionParser.split(first_run)) ++ targets, " ")
  end

  # Every `-only-testing` of a line, as one word each (`-only-testing:Target/Class`).
  defp only_testing([@only_testing, target | rest]), do: ["#{@only_testing}:#{target}" | only_testing(rest)]
  defp only_testing([@only_testing <> ":" <> _target = word | rest]), do: [word | only_testing(rest)]
  defp only_testing([_word | rest]), do: only_testing(rest)
  defp only_testing([]), do: []

  defp without_only_testing([@only_testing, _target | rest]), do: without_only_testing(rest)
  defp without_only_testing([@only_testing <> ":" <> _target | rest]), do: without_only_testing(rest)
  defp without_only_testing([word | rest]), do: [word | without_only_testing(rest)]
  defp without_only_testing([]), do: []

  defp put_suite(document, nil), do: {:ok, document}

  defp put_suite(document, run) do
    products = Map.get(document, "products", [])

    case Enum.find_index(products, &(is_map(&1) and &1["kind"] == "frontend" and &1["platform"] == "macos")) do
      nil ->
        invalid("#{@v5_e2e_tests_path}: a v6 manifest keeps the end-to-end tests as a macOS app's end-to-end suite (products[].e2e), and this manifest has no macos frontend product")

      index ->
        suite = %{"tool" => "xcuitest", "run" => run, "needs" => ["desktop"], "source" => @v5_e2e_tests_path}
        {:ok, Map.put(document, "products", List.update_at(products, index, &Map.put(&1, "e2e", suite)))}
    end
  end

  defp invalid(problem), do: {:error, {:invalid, [problem]}}
end
