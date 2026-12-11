# Checks that Symphony picks every test of a Swift package: each test `swift test list` names is run
# by a filter of `SymphonyElixir.TestRunner.SwiftTests`, and each test the reader names is one Swift has.
#
#     swift test list > tests.txt
#     elixir scripts/ci/swift-tests-check.exs <package dir> tests.txt

[package, listed] = System.argv()
root = Path.expand("../..", __DIR__)
for file <- ~w(build_condition source_code swift_tests), do: Code.require_file("lib/symphony_elixir/test_runner/#{file}.ex", root)

alias SymphonyElixir.TestRunner.SwiftTests

os = if match?({:unix, :darwin}, :os.type()), do: "darwin", else: "linux"
tests = listed |> File.read!() |> String.split("\n", trim: true) |> Enum.filter(&Regex.match?(~r/^\w+\.\S+$/, &1))

read =
  for file <- Path.wildcard(Path.join(package, "Tests/**/*.swift")) do
    path = Path.relative_to(file, package)
    {path, SwiftTests.read(path, SwiftTests.built_source(File.read!(file), os) || "")}
  end

filters = for {_path, {:ok, %{select: select}}} <- read, filter <- select, do: Regex.compile!(filter)
named = MapSet.new(for {path, {:ok, found}} <- read, test <- found.tests, do: "#{path |> Path.split() |> Enum.at(1)}.#{test.name}")

unpicked = for test <- tests, not Enum.any?(filters, &Regex.match?(&1, test)), do: "no filter picks #{test}"
unnamed = for test <- tests, name = String.replace(test, ~r/\(.*$/, ""), name not in named, do: "the reader does not name #{test}"
invented = for name <- named, name not in Enum.map(tests, &String.replace(&1, ~r/\(.*$/, "")), do: "Swift has no test #{name}"
unread = for {path, :unknown} <- read, do: "the reader cannot read #{path}"

IO.puts("#{length(tests)} tests in #{length(read)} files of #{package}")

case unpicked ++ unnamed ++ invented ++ unread ++ if(tests == [], do: ["swift test list names no test"], else: []) do
  [] -> IO.puts("Symphony picks every one")
  faults -> IO.puts(Enum.join(faults, "\n")) && System.halt(1)
end
