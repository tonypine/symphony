defmodule SymphonyElixir.TestRunner.GoTests do
  @moduledoc """
  Lists the tests a Go test file declares, for `SymphonyElixir.TestRunner.GoTest`: its `Test`, `Fuzz`,
  `Example` and `Benchmark` functions. A suite's test methods, which a function of another file may
  run, are left out and said; a file that does not parse is `:unknown`
  (`c:SymphonyElixir.TestRunner.Adapter.tests_in/2`).
  """

  alias SymphonyElixir.TestRunner.{Adapter, BuildCondition, SourceCode}

  @function ~r/^func\s+((Test|Fuzz|Example|Benchmark)(?![a-z])\w*)\s*\(([^)]*)\)/m
  @suite_method ~r/^func\s+\([^)]*\)\s+Test(?![a-z])\w*\s*\(\s*\)/m
  @example_output ~r{^\s*//\s*(?:unordered )?output:}im
  @systems ~w(aix android darwin dragonfly freebsd illumos ios js linux netbsd openbsd plan9 solaris wasip1 windows)
  @unixes ~w(aix android darwin dragonfly freebsd illumos ios linux netbsd openbsd solaris)
  @architectures ~w(386 amd64 arm arm64 loong64 mips mips64 mips64le mipsle ppc64 ppc64le riscv64 s390x wasm)

  @doc """
  The tests of the Go test file `source`. `select` is the ones `go test -run` runs: a benchmark it
  never does, nor an example of a file with no expected output.
  """
  @spec read(String.t()) :: {:ok, Adapter.tests()} | :unknown
  def read(source) do
    case SourceCode.blank_text(source, :go) do
      {:ok, code} ->
        functions = functions(code)
        runs = if Regex.match?(@example_output, source), do: ~w(Test Fuzz Example), else: ~w(Test Fuzz)
        select = for %{kind: kind, name: name} <- functions, kind in runs, do: name
        tests = Enum.map(functions, &Map.take(&1, [:name, :line]))

        if Regex.match?(@suite_method, code),
          do: {:ok, SourceCode.listed(:unknown, tests, ["the test methods of its suite, which a test function, maybe another file's, runs"])},
          else: {:ok, SourceCode.listed(select, tests, [])}

      :error ->
        :unknown
    end
  end

  defp functions(code) do
    for [{start, _length} | groups] <- Regex.scan(@function, code, return: :index),
        [name, kind, parameters] = Enum.map(groups, &binary_part(code, elem(&1, 0), elem(&1, 1))),
        not String.contains?(parameters, "testing.M"),
        do: %{name: name, kind: kind, line: SourceCode.line(code, start)}
  end

  @doc "Whether Go builds the file `file`, its `source`, on a machine: by the file's name and its `//go:build` line; nil when a tag of that line is not known."
  @spec built_on?(String.t(), String.t(), Adapter.machine()) :: boolean() | nil
  def built_on?(file, source, %{os: os, architecture: architecture}) do
    named_for?(file, os, architecture) and constraint(source, os, architecture)
  end

  # `x_windows_test.go`, `x_arm64_test.go`, `x_linux_amd64_test.go`; a name's first part is never one.
  defp named_for?(file, os, architecture) do
    parts = file |> Path.basename(".go") |> String.replace_suffix("_test", "") |> String.split("_") |> Enum.drop(1) |> Enum.reverse()

    case parts do
      [last, before | _rest] when last in @architectures and before in @systems -> last == architecture and before == os
      [last | _rest] when last in @architectures -> last == architecture
      [last | _rest] when last in @systems -> last == os
      _any -> true
    end
  end

  defp constraint(source, os, architecture) do
    case Regex.run(~r{\A(?:(?!package\b)[^\n]*+\n)*?//go:build ([^\n]+)}, source, capture: :all_but_first) do
      [condition] -> BuildCondition.evaluate(condition, &built_for?(&1, os, architecture))
      nil -> true
    end
  end

  defp built_for?("unix", os, _architecture), do: os in @unixes
  defp built_for?("ignore", _os, _architecture), do: false
  defp built_for?(name, os, _architecture) when name in @systems, do: name == os
  defp built_for?(name, _os, architecture) when name in @architectures, do: name == architecture
  # A tag the command may set, or a Go version.
  defp built_for?(_name, _os, _architecture), do: nil
end
