defmodule SymphonyElixir.TestRunner.SwiftTests do
  @moduledoc """
  Lists the tests a Swift test file declares, for `SymphonyElixir.TestRunner.SwiftPackage`: XCTest's
  `func test…()` in a class of `XCTestCase`, and Swift Testing's `@Test func` in a type or on its own.
  A file it cannot be sure to list whole is `:unknown` (`c:SymphonyElixir.TestRunner.Adapter.tests_in/2`):
  a test in an extension, in a class of another base than XCTest's or in a class inside another
  type, a suite with no test of its own, and a file that does not parse.
  """

  alias SymphonyElixir.TestRunner.{Adapter, BuildCondition, SourceCode}

  @parens ~S"(?<parens>\((?:[^()]++|(?&parens))*+\))"
  @token ~r/
    (?<type>(?<![.\w])(?:class|struct|enum|actor|extension)\s+(?!func\b|var\b|let\b|subscript\b)(?<kind_name>[A-Za-z_][\w.]*)(?<head>[^{}]*)\{)
    |(?<testing>@Test\b(?:\s*#{@parens})?[^{}]*?\bfunc\s+(?<test>[A-Za-z_]\w*|`))
    |(?<suite>@Suite\b)
    |(?<xctest>(?<before>(?:\b(?:private|fileprivate|static|class)\s+)*)\bfunc\s+(?<method>test\w*)\s*\(\s*\))
    |(?<brace>[{}])
  /x
  @systems %{"darwin" => "macOS", "linux" => "Linux", "windows" => "Windows"}
  # A type of its own file's that may hold tests though none is read in it.
  @test_type ~r/(?:Tests?|TestCase|Spec|Suite)$/

  @doc """
  The tests of the Swift test file at `file` (`Tests/<Target>/…`, relative to the package), its
  `source` as this machine builds it: each named `<type>/<test>` (a test outside a type by its own
  name), and `select`, one anchored `swift test --filter` per type or test outside a type.
  """
  @spec read(String.t(), String.t()) :: {:ok, Adapter.tests()} | :unknown
  def read(file, source) do
    with ["Tests", target, _name | _rest] <- Path.split(file),
         {:ok, code} <- SourceCode.blank_text(source, :swift),
         %{tests: tests, unsure: false} <- scan(code, Path.basename(file, ".swift")) do
      tests = Enum.reverse(tests)
      select = tests |> Enum.map(&filter(target, &1.path)) |> Enum.uniq()
      {:ok, %{select: select, tests: Enum.map(tests, &%{name: Enum.join(&1.path, "/"), line: SourceCode.line(code, &1.offset)})}}
    else
      _unread -> :unknown
    end
  end

  defp filter(target, [test]), do: "^#{target}\\.#{test}\\("
  defp filter(target, [type | _rest]), do: "^#{target}\\.#{type}/"

  defp scan(code, file_name) do
    matches = Regex.scan(@token, code, return: :index, capture: :first)
    start = %{scopes: [], tests: [], doubtful: false, unsure: false}
    found = Enum.reduce(matches, start, fn [{offset, length}], state -> token(binary_part(code, offset, length), offset, state) end)
    # No test read in a file that looks like one of tests: it is not a helper's.
    unsure = found.unsure or (found.tests == [] and (found.doubtful or Regex.match?(@test_type, file_name)))
    %{found | unsure: unsure}
  end

  defp token("{", _offset, state), do: %{state | scopes: [:other | state.scopes]}
  defp token("}", _offset, state), do: %{state | scopes: Enum.drop(state.scopes, 1)}
  defp token("@Suite", _offset, state), do: %{state | doubtful: true}

  defp token(text, offset, state) do
    found = Regex.named_captures(@token, text)

    cond do
      found["type"] != "" -> type(found, state)
      found["testing"] != "" -> testing(found["test"], offset, state)
      found["before"] != "" -> state
      true -> xctest(found["method"], offset, state)
    end
  end

  defp type(%{"type" => text, "kind_name" => name, "head" => head}, state) do
    [kind | _rest] = String.split(text)
    base = base(head)
    xctest? = kind == "class" and base == "XCTestCase"
    # Its tests may be its base's.
    inherits? = kind == "class" and base != nil and not xctest? and Enum.any?([name, base], &Regex.match?(@test_type, &1))
    scope = %{kind: if(xctest?, do: "XCTestCase", else: kind), name: name, base: base}
    %{state | scopes: [scope | state.scopes], doubtful: state.doubtful or xctest?, unsure: state.unsure or inherits?}
  end

  # The first type a declaration's head names after its colon: a class's base, if it has one.
  defp base(head) do
    case Regex.run(~r/^[^:]*:\s*([\w.]+)/, Regex.replace(~r/<[^<>]*>/, head, ""), capture: :all_but_first) do
      [base] -> base
      nil -> nil
    end
  end

  # A test of Swift Testing is in types only, each inside the one before, or outside any.
  defp testing(name, offset, state) do
    types = Enum.reverse(state.scopes)

    if name == "`" or Enum.any?(types, &(&1 == :other or &1.kind == "extension" or String.contains?(&1.name, "."))),
      do: %{state | unsure: true},
      else: add(Enum.map(types, & &1.name) ++ [name], offset, state)
  end

  defp xctest(name, offset, %{scopes: [%{kind: "XCTestCase", name: class}]} = state), do: add([class, name], offset, state)
  defp xctest(_name, _offset, %{scopes: [%{kind: "XCTestCase"} | _outer]} = state), do: %{state | unsure: true}
  defp xctest(_name, _offset, %{scopes: [%{kind: "extension"} | _outer]} = state), do: %{state | unsure: true}
  defp xctest(_name, _offset, %{scopes: [%{kind: "class", base: base} | _outer]} = state) when base != nil, do: %{state | unsure: true}
  defp xctest(_name, _offset, state), do: state

  defp add(path, offset, state), do: %{state | tests: [%{path: path, offset: offset} | state.tests]}

  @doc "`source` without the parts an `#if os(…)` leaves out on `os` (`darwin`, `linux`), their lines left empty; nil when no more than imports are left."
  @spec built_source(String.t(), String.t()) :: String.t() | nil
  def built_source(source, os) do
    {lines, _open} =
      source
      |> String.split("\n")
      |> Enum.map_reduce([], fn line, open ->
        case directive(line, open, os) do
          nil -> {if(Enum.any?(open, &(&1.now == false)), do: "", else: line), open}
          open -> {"", open}
        end
      end)

    built = Enum.join(lines, "\n")
    if built == source or code?(built), do: built
  end

  defp code?(source) do
    case SourceCode.blank_text(source, :swift) do
      {:ok, code} -> code |> String.split("\n") |> Enum.any?(&(not Regex.match?(~r/^\s*(?:@\w+\s+)?(?:import\b.*)?$/, &1)))
      :error -> true
    end
  end

  # The `#if`s open after `line`, when it is one of their lines: whether the branch is built (`now`)
  # and whether one before it was (`before`).
  defp directive(line, open, os) do
    case {Regex.run(~r/^\s*#(if|elseif|else|endif)\b(.*)$/, line, capture: :all_but_first), open} do
      {nil, _open} -> nil
      {["if", condition], open} -> [%{now: condition(condition, os), before: false} | open]
      {["elseif", condition], [branch | outer]} -> [next(branch, condition(condition, os)) | outer]
      {["else", _none], [branch | outer]} -> [next(branch, true) | outer]
      {["endif", _none], [_branch | outer]} -> outer
      {_unopened, []} -> nil
    end
  end

  defp next(branch, condition) do
    taken = branch.before or branch.now == true
    %{now: if(taken, do: false, else: condition), before: taken}
  end

  defp condition(condition, os) do
    condition
    |> String.replace(~r{//.*$}, "")
    |> BuildCondition.evaluate(fn name ->
      case Regex.run(~r/^os\(\s*(\w+)\s*\)$/, name, capture: :all_but_first) do
        [named] -> named == Map.get(@systems, os)
        nil -> nil
      end
    end)
  end
end
