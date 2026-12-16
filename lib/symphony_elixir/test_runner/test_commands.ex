defmodule SymphonyElixir.TestRunner.TestCommands do
  @moduledoc """
  The shell commands that run a repository's tests, read from its manifest: what an agent's shell
  refuses (`SymphonyElixir.Runner.TestCommandWrappers`), since an agent runs tests with `run_tests`.

  They are the `run` and `related` commands of the toolchain's `tests`, and the commands the reader of
  each entry's `tool` knows for itself (`c:SymphonyElixir.TestRunner.Adapter.test_commands/0`): a
  repository whose ExUnit entry runs `mix cover.changed` has `mix test` too. No command is listed for
  any one repository.

  A command is its `program` and the leading `arguments` that make a call of that program a test
  (`parse_template/1`):

  | The manifest's command | Program | Arguments |
  | --- | --- | --- |
  | `swift test --disable-sandbox {test_names:--filter %}` | `swift` | `test` |
  | `mix cover.changed {files}` | `mix` | `cover.changed` |
  | `npx playwright test` | `npx` | `playwright test` |
  | `python3 -m unittest discover -s Tests` | `python3` | `-m unittest` |
  | `sh scripts/ci/retry-test.sh` | `sh` | `scripts/ci/retry-test.sh` |
  | `pytest -q {files}` | `pytest` | none: every call is a test |

  The arguments are the command's words up to its first option or placeholder, or up to the word that
  already says it is a test (a test framework's program, a test module of `-m`). Variables set in
  front, `env`, and `mise exec … --` are left out.

  ## What cannot be told

  Refusing too much would stop work that is no test, so a command is left out (`:unknown`) when its
  words do not say what makes it one:

    * a program named by a path (`./gradlew test`, `scripts/release/launcher_test.sh`): a shell looks
      up no such program on PATH, so no wrapper can stand in for it. A test program it starts by name
      is still refused;
    * a general program with only files or options (`node {files}`, `uv run --frozen pytest`), or
      whose words end on a program that runs any other (`npx tsx {files}`, `npm run {files}`);
    * one whose first option may take the next word as its value (`xcodebuild -scheme App test`),
      unless it is an option known here (`skipped_options/1`).
  """

  alias SymphonyElixir.RepoManifest.Toolchain
  alias SymphonyElixir.TestRunner

  # Programs that do nothing but run tests: any call of one is a test, whatever its arguments.
  @test_programs ~w(pytest py.test vitest jest mocha rspec phpunit bats ctest tox nox)
  # Words that only start something else: a command that ends on one does not say what it runs.
  @starting_words ~w(run exec x dlx do compose workspace tool node tsx ts-node deno bun ruby php perl sh bash zsh dash)
  @python ~r/\Apython[\d.]*\z/
  @node_package_managers ~w(npm pnpm yarn)
  @shell_options %{valued: ~w(-o -O), flags: ~w(-e -u -x -eu -ex -eux)}
  @package_manager_options %{valued: ~w(-C --prefix --dir --cwd --filter -F -w --workspace), flags: ~w(-s --silent -r --recursive)}
  @python_options %{valued: ~w(-W -X), flags: ~w(-I -u -B -E -s -S -O -b)}
  # The options a program takes before the word that says what it does.
  @program_options %{
    "go" => %{valued: ~w(-C), flags: []},
    "make" => %{valued: ~w(-C -f -I -o -W), flags: ~w(-s -k -B)},
    "npm" => @package_manager_options,
    "pnpm" => @package_manager_options,
    "yarn" => @package_manager_options,
    "npx" => %{valued: ~w(-p --package), flags: ~w(-y --yes --no --no-install)},
    "node" => %{valued: ~w(-r --require --import --loader --env-file), flags: []},
    "sh" => @shell_options,
    "bash" => @shell_options
  }

  @typedoc "A command that runs tests: a call of `program` whose arguments start with `arguments`, its options before them aside."
  @type command :: %{program: String.t(), arguments: [String.t()]}

  @doc "The commands that run the tests of the repository whose manifest has `toolchain` (see the moduledoc), each once."
  @spec list(Toolchain.t()) :: [command()]
  def list(%Toolchain{tests: tests}) do
    for entry <- tests,
        template <- [entry["run"], entry["related"] | known_by_reader(entry["tool"])],
        is_binary(template),
        {:ok, command} <- [parse_template(template)],
        equivalent <- [command | package_script_twin(command)],
        uniq: true,
        do: equivalent
  end

  defp known_by_reader(tool) do
    adapter = TestRunner.adapter(tool)
    names_commands? = Code.ensure_loaded?(adapter) and function_exported?(adapter, :test_commands, 0)
    if names_commands?, do: adapter.test_commands(), else: []
  end

  # `npm test` and `npm run test` are one script.
  defp package_script_twin(%{program: program, arguments: ["test"]}) when program in @node_package_managers, do: [%{program: program, arguments: ["run", "test"]}]
  defp package_script_twin(%{program: program, arguments: ["run", "test"]}) when program in @node_package_managers, do: [%{program: program, arguments: ["test"]}]
  defp package_script_twin(_command), do: []

  @doc "The command of the manifest's command `template`, or `:unknown` when its words do not say what makes it a test (see the moduledoc)."
  @spec parse_template(String.t()) :: {:ok, command()} | :unknown
  def parse_template(template) when is_binary(template) do
    # What a placeholder stands for is only known as the tests run: the words before the first are the command's.
    [fixed | _given] = Regex.split(~r/\S*\{/, template, parts: 2)

    case fixed |> OptionParser.split() |> without_prefix() do
      [program | words] -> if String.contains?(program, "/"), do: :unknown, else: command(program, words)
      [] -> :unknown
    end
  rescue
    # A quote the placeholder's cut left open, or one the manifest never closed.
    _unbalanced in RuntimeError -> :unknown
  end

  defp without_prefix(["env" | words]), do: without_prefix(words)

  defp without_prefix(["mise", exec | words]) when exec in ["exec", "x"] do
    case Enum.split_while(words, &(&1 != "--")) do
      {_tools, ["--" | command]} -> without_prefix(command)
      _no_command -> []
    end
  end

  defp without_prefix([word | words] = all), do: if(word =~ ~r/\A[A-Za-z_]\w*=/, do: without_prefix(words), else: all)
  defp without_prefix([]), do: []

  defp command(program, _words) when program in @test_programs, do: {:ok, %{program: program, arguments: []}}

  defp command(program, words) do
    arguments = program |> leading(words, []) |> Enum.reverse()

    if Enum.any?(arguments, &names_tests?/1) or not starts_anything?(List.last(arguments)),
      do: {:ok, %{program: program, arguments: arguments}},
      else: :unknown
  end

  # The leading arguments, last first.
  defp leading(_program, [], taken), do: taken
  defp leading(_program, ["--test" | _rest], taken), do: ["--test" | taken]

  defp leading(program, ["-m", module | rest], taken) do
    taken = [module, "-m" | taken]
    if names_tests?(module), do: taken, else: leading(program, rest, taken)
  end

  defp leading(program, ["-" <> _name = option | rest], []) do
    %{valued: valued, flags: flags} = skipped_options(program)

    stands_alone? = option in flags or String.contains?(option, "=") or match?(["-" <> _next | _more], rest)

    cond do
      option in valued -> leading(program, Enum.drop(rest, 1), [])
      stands_alone? -> leading(program, rest, [])
      true -> []
    end
  end

  defp leading(_program, ["-" <> _name | _rest], taken), do: taken

  defp leading(program, [word | rest], taken) do
    cond do
      word in @test_programs -> [word | taken]
      taken != [] and String.contains?(word, "/") and names_tests?(hd(taken)) -> taken
      true -> leading(program, rest, [word | taken])
    end
  end

  defp names_tests?(word), do: word in @test_programs or word =~ ~r/(?<!la)test/i

  defp starts_anything?(nil), do: true
  defp starts_anything?(word), do: word in @starting_words or word =~ @python

  @doc "The options `program` takes before its leading arguments: the `valued` ones, with the word after each, and the `flags`."
  @spec skipped_options(String.t()) :: %{valued: [String.t()], flags: [String.t()]}
  def skipped_options(program) do
    if program =~ @python, do: @python_options, else: Map.get(@program_options, program, %{valued: [], flags: []})
  end
end
