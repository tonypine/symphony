defmodule SymphonyElixir.TestRunner.SwiftTests do
  @moduledoc """
  Lists the tests a Swift test file declares, for `SymphonyElixir.TestRunner.SwiftPackage`: XCTest's
  `func test…()` in a class of `XCTestCase`, and Swift Testing's `@Test func` in a type or on its own.
  What it cannot be sure of it leaves out and says (`c:SymphonyElixir.TestRunner.Adapter.tests_in/2`):
  a test in an extension, in a class of another base than XCTest's or in a class inside another type,
  and the tests a class may inherit from a base the file does not declare. The types they would be in
  are among `select`, which names no test when a type has none (a helper class), so the file still runs
  whole. A test no type's name finds (`@Test` in a function, or with a name in backticks) leaves
  `select` unknown. A file that looks like one of tests and in which none is read, and one that does not
  parse, are `:unknown`.
  """

  alias SymphonyElixir.TestRunner.{Adapter, BuildCondition, SourceCode}

  @parens ~S"(?<parens>\((?:[^()]++|(?&parens))*+\))"
  @token ~r/
    (?<import>\bimport\s+(?:class|struct|enum)\s+[\w.]+)
    |(?<type>(?<![.\w])(?:class|struct|enum|actor|extension)\s+(?!func\b|var\b|let\b|subscript\b)(?<kind_name>[A-Za-z_][\w.]*)(?<head>[^{}]*)\{)
    |(?<testing>@Test\b(?:\s*#{@parens})?[^{}]*?\bfunc\s+(?<test>[A-Za-z_]\w*|`))
    |(?<suite>@Suite\b)
    |(?<xctest>(?<before>(?:\b(?:private|fileprivate|static|class)\s+)*)\bfunc\s+(?<method>test\w*)\s*\(\s*\))
    |(?<brace>[{}])
  /x
  @systems %{"darwin" => "macOS", "linux" => "Linux", "windows" => "Windows"}
  # The name of a file that may hold tests though none is read in it.
  @test_type ~r/(?:Tests?|TestCase|Spec|Suite)$/

  @doc """
  The tests of the Swift test file at `file` (`Tests/<Target>/…`, relative to the package), its
  `source` as this machine builds it: each named `<type>/<test>` (a test outside a type by its own
  name), and `select`, one anchored `swift test --filter` per type or test outside a type.
  """
  @spec read(String.t(), String.t()) :: {:ok, Adapter.tests()} | :unknown
  def read(file, source) do
    with ["Tests", _target, _name | _rest] <- Path.split(file),
         {:ok, code} <- SourceCode.blank_text(source, :swift),
         %{unread: false} = found <- scan(code, Path.basename(file, ".swift")) do
      tests = Enum.reverse(found.tests)
      select = tests |> Enum.map(&filter(&1.path)) |> Enum.concat(found.doubtful_types |> Enum.reverse() |> Enum.map(&type_filter/1)) |> Enum.uniq()
      tests = Enum.map(tests, &%{name: Enum.join(&1.path, "/"), line: SourceCode.line(code, &1.offset)})
      # Helper classes alone look the same as classes that inherit their tests: no filter is sure to name one.
      select = if found.unfiltered or (found.doubtful_types != [] and not found.found_test), do: :unknown, else: select
      {:ok, SourceCode.listed(select, tests, found.left_out |> Enum.reverse() |> Enum.uniq())}
    else
      _unread -> :unknown
    end
  end

  # Any target's: a target's name is not always its folder's (`My-Core` is the module `My_Core`).
  defp filter([test]), do: "^\\w+\\.#{test}\\("
  defp filter([type | _rest]), do: "^\\w+\\.#{type}/"

  # A type that may hold tests, inside another or not.
  defp type_filter(type), do: "^\\w+\\.(?:.+[./])?#{String.replace(type, ".", "\\.")}/"

  @doc "The anchored `swift test --filter` of the one test `name`, as `read/2` names it."
  @spec test_filter(String.t()) :: String.t()
  def test_filter(name), do: "^\\w+\\.#{name}(?:\\(|$)"

  defp scan(code, file_name) do
    matches = Regex.scan(@token, code, return: :index, capture: :first)
    none = %{scopes: [], tests: [], doubtful_types: [], left_out: []}
    start = Map.merge(none, %{doubtful: false, found_test: false, unfiltered: false})
    found = Enum.reduce(matches, start, fn [{offset, length}], state -> token(binary_part(code, offset, length), offset, state) end)
    # No test read in a file that looks like one of tests: it is not a helper's.
    none? = found.tests == [] and found.left_out == []
    Map.put(found, :unread, none? and (found.doubtful or Regex.match?(@test_type, file_name)))
  end

  defp token("{", _offset, state), do: %{state | scopes: [:other | state.scopes]}
  defp token("}", _offset, state), do: %{state | scopes: Enum.drop(state.scopes, 1)}
  defp token("import" <> _type, _offset, state), do: state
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
    scope = %{kind: if(xctest?, do: "XCTestCase", else: kind), name: name, base: base}
    state = %{state | scopes: [scope | state.scopes], doubtful: state.doubtful or xctest?}
    # Its base may be a class of tests, a class of none or a protocol: the file cannot say.
    if kind == "class" and base not in [nil, "XCTestCase", "NSObject"],
      do: leave_out_of(state, name, "any tests #{name} inherits from #{base}"),
      else: state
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

    cond do
      name == "`" or :other in types -> %{state | unfiltered: true, left_out: ["a test whose name is in backticks, or which is inside a function" | state.left_out]}
      type = Enum.find(types, &(&1.kind == "extension" or String.contains?(&1.name, "."))) -> leave_out(state, type.name, "the tests of the extension of #{type.name}")
      true -> add(Enum.map(types, & &1.name) ++ [name], offset, state)
    end
  end

  defp xctest(name, offset, %{scopes: [%{kind: "XCTestCase", name: class}]} = state), do: add([class, name], offset, state)
  defp xctest(_name, _offset, %{scopes: [%{kind: "XCTestCase", name: class} | _outer]} = state), do: leave_out(state, class, "the tests of #{class}, a class inside another type")
  defp xctest(_name, _offset, %{scopes: [%{kind: "extension", name: type} | _outer]} = state), do: leave_out(state, type, "the tests of the extension of #{type}")

  defp xctest(_name, _offset, %{scopes: [%{kind: "class", name: class, base: base} | _outer]} = state) when base != nil,
    do: leave_out(state, class, "the tests of #{class}, which may be no class of tests (its base is #{base})")

  defp xctest(_name, _offset, state), do: state

  # `found_test`: a test was read, listed or not.
  defp leave_out(state, type, what), do: leave_out_of(%{state | found_test: true}, type, what)

  defp leave_out_of(state, type, what), do: %{state | doubtful_types: [type | state.doubtful_types], left_out: [what | state.left_out]}

  defp add(path, offset, state), do: %{state | found_test: true, tests: [%{path: path, offset: offset} | state.tests]}

  @doc """
  The `source` of the test file at `file` without the parts an `#if os(…)` leaves out on `os`
  (`darwin`, `linux`), their lines left empty; nil when no more than imports are left, and
  `:unknown` when the file's tests depend on a condition Symphony cannot tell.
  """
  @spec built_source(String.t(), String.t(), String.t()) :: String.t() | nil | :unknown
  def built_source(file, source, os) do
    {lines, _open} = source |> String.split("\n") |> Enum.map_reduce([], &built_line(&1, &2, os))
    [built, sure, unsure] = Enum.map([[true, nil], [true], [nil]], &keep_lines(lines, &1))

    cond do
      built != source and not code?(built) -> nil
      built == sure or not code?(unsure) or same_tests?(file, built, sure) -> built
      true -> :unknown
    end
  end

  defp keep_lines(lines, kept), do: Enum.map_join(lines, "\n", fn {line, built?} -> if(built? in kept, do: line, else: "") end)

  # A line and whether it is built, nil when a condition it is in is not known.
  defp built_line(line, open, os) do
    case directive(line, open, os) do
      nil ->
        branches = Enum.map(open, & &1.now)
        {{line, if(false in branches, do: false, else: if(nil in branches, do: nil, else: true))}, open}

      open ->
        {{line, false}, open}
    end
  end

  defp same_tests?(file, built, sure), do: match?({{:ok, tests}, {:ok, tests}}, {read(file, built), read(file, sure)})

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
    taken = if true in [branch.before, branch.now], do: true, else: if(nil in [branch.before, branch.now], do: nil, else: false)
    now = if taken == true or condition == false, do: false, else: if(taken == nil, do: nil, else: condition)
    %{now: now, before: taken}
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
