# Checks that Symphony picks every test of a Swift package: each test `swift test list` names is run
# by a filter of `SymphonyElixir.TestRunner.SwiftTests`, and named by it unless it says that it left
# tests of the file out. The tests of a file that reader has no filter for are not checked: such a file
# runs with its whole target. With `--strict`, for a package whose files
# must all be read, every test is checked, no file may be unknown, and each test the reader names is
# one Swift has.
#
#     swift test list > tests.txt
#     elixir scripts/ci/swift-tests-check.exs [--strict] <package dir> tests.txt

{options, [package, listed]} = Enum.split_with(System.argv(), &(&1 == "--strict"))
strict? = options != []
root = Path.expand("../..", __DIR__)
for file <- ~w(build_condition source_code swift_tests), do: Code.require_file("lib/symphony_elixir/test_runner/#{file}.ex", root)

alias SymphonyElixir.TestRunner.SwiftTests

os = if match?({:unix, :darwin}, :os.type()), do: "darwin", else: "linux"
target = fn path -> path |> Path.split() |> Enum.at(1) end

read =
  for file <- Path.wildcard(Path.join(package, "Tests/**/*.swift")),
      path = Path.relative_to(file, package),
      source = File.read!(file),
      built = SwiftTests.built_source(path, source, os),
      do: {path, source, if(built == :unknown, do: :unknown, else: SwiftTests.read(path, built))}

unread = for {path, _source, found} <- read, found == :unknown or match?({:ok, %{select: :unknown}}, found), do: path
partly = for {path, _source, {:ok, %{left_out: _some}}} <- read, do: path

declared_in = fn paths ->
  for {path, source, _found} <- read,
      path in paths,
      [_declaration, name] <- Regex.scan(~r/\b(?:class|struct|enum|actor|extension|func)\s+(\w+)/, source),
      into: MapSet.new(),
      do: "#{target.(path)}.#{name}"
end

declared_unread = declared_in.(unread)
declared_partly = declared_in.(partly)
type = fn test -> hd(Regex.run(~r/^\w+\.\w+/, test)) end

listed = listed |> File.read!() |> String.split("\n", trim: true) |> Enum.filter(&Regex.match?(~r/^\w+\.\S+$/, &1))
tests = if strict?, do: listed, else: Enum.reject(listed, &(type.(&1) in declared_unread))

selects = for {_path, _source, {:ok, %{select: select}}} <- read, is_list(select), do: select
filters = selects |> Enum.concat() |> Enum.map(&Regex.compile!/1)
named = MapSet.new(for {path, _source, {:ok, found}} <- read, test <- found.tests, do: "#{target.(path)}.#{test.name}")
name = &String.replace(&1, ~r/\(.*$/, "")

unpicked = for test <- tests, not Enum.any?(filters, &Regex.match?(&1, test)), do: "no filter picks #{test}"
unnamed = for test <- tests, name.(test) not in named and (strict? or type.(test) not in declared_partly), do: "the reader does not name #{test}"

invented = if strict?, do: for(test <- named, test not in Enum.map(listed, name), do: "Swift has no test #{test}"), else: []
refused = if strict?, do: Enum.map(unread, &"the reader cannot read #{&1}"), else: []

IO.puts("#{length(listed)} tests in #{length(read)} files of #{package}")
if unread != [], do: IO.puts("Run whole, not checked: #{Enum.join(unread, ", ")}")

case unpicked ++ unnamed ++ invented ++ refused ++ if(listed == [], do: ["swift test list names no test"], else: []) do
  [] -> IO.puts("Symphony picks every one")
  faults -> IO.puts(Enum.join(faults, "\n")) && System.halt(1)
end
