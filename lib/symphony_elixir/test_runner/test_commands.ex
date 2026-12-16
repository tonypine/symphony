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
  | `./gradlew :app:test` | `./gradlew`, in the entry's `dir` | `:app:test` |
  | `scripts/release/launcher_test.sh` | that script, in the entry's `dir` | none: its name says so |

  The arguments are the command's words up to its first option or placeholder, or up to the word that
  already says it is a test (a test framework's program, a test module of `-m`). Variables set in
  front, `env`, and `mise exec … --` are left out.

  ## What cannot be told

  Refusing too much would stop work that is no test, so a command is left out (`:unknown`) when its
  words do not say what makes it one:

    * a program named by a path with no word that names a test (`./gradlew check`, `scripts/run.sh {files}`);
    * a general program with only files or options (`node {files}`, `uv run --frozen pytest`), or
      whose words end on a program that runs any other (`npx tsx {files}`, `npm run {files}`);
    * one whose first option may take the next word as its value (`xcodebuild -scheme App test`),
      unless it is an option known here (`skipped_options/1`).
  """

  alias SymphonyElixir.ProjectFiles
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

  # The options with which a program runs nothing of what its other words name, anywhere among its arguments,
  # as patterns of the shell; two words are a word right after another.
  @runs_nothing %{
    "make" => ~w(-n --dry-run --just-print --recon -q --question -sn -ns -kn -nk),
    "go" => ~w(-n -list -list=* --list --list=*),
    "pytest" => ~w(--collect-only --co),
    "swift" => ["test list", "--list-tests", "-l"]
  }

  @typedoc """
  A command that runs tests: a call of `program` whose arguments start with `arguments`, its options
  before them aside. A program named by a path has the `dir` it is called from, relative to the
  workspace; nil when only the running command knows it (a placeholder).
  """
  @type command :: %{
          required(:program) => String.t(),
          required(:arguments) => [String.t()],
          optional(:dir) => String.t() | nil
        }

  @doc "The commands that run the tests of the repository whose manifest has `toolchain` (see the moduledoc), each once."
  @spec list(Toolchain.t()) :: [command()]
  def list(%Toolchain{tests: tests}) do
    for entry <- tests,
        template <- [entry["run"], entry["related"] | known_by_reader(entry["tool"])],
        is_binary(template),
        {:ok, command} <- [parse_template(template)],
        equivalent <- [command | package_script_twin(command) ++ shell_twins(command)],
        uniq: true,
        do: if(by_path?(equivalent.program), do: Map.put(equivalent, :dir, dir(entry)), else: equivalent)
  end

  @doc "Whether a command's `program` is named by its path, so no shell looks it up on PATH."
  @spec by_path?(String.t()) :: boolean()
  def by_path?(program), do: String.contains?(program, "/")

  defp dir(entry) do
    case ProjectFiles.command_dir(entry) do
      {:ok, dir} -> dir
      {:error, _only_known_as_it_runs} -> nil
    end
  end

  # `sh ./gradlew test` is the same script.
  defp shell_twins(%{program: program, arguments: arguments}),
    do: if(by_path?(program), do: for(shell <- ~w(sh bash), do: %{program: shell, arguments: [program | arguments]}), else: [])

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
      [program | words] -> if by_path?(program), do: command_by_path(program, words), else: command(program, words)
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

  defp command_by_path(program, words) do
    arguments = program |> leading(words, []) |> Enum.reverse()

    cond do
      Enum.any?(arguments, &names_tests?/1) -> {:ok, %{program: program, arguments: arguments}}
      names_tests?(Path.basename(program)) -> {:ok, %{program: program, arguments: []}}
      true -> :unknown
    end
  end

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

  @doc "The options with which a call of `program` runs no test, wherever they stand: it prints or lists what it would run."
  @spec options_that_run_nothing(String.t()) :: [String.t()]
  def options_that_run_nothing(program), do: Map.get(@runs_nothing, program, [])
end
