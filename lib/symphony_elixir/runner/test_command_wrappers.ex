defmodule SymphonyElixir.Runner.TestCommandWrappers do
  @moduledoc """
  The programs that stand first on the PATH of a coding agent's shell so it runs no test there: each
  is named after a program the repository's tests run with (`mix`, `swift`, `python3`), refuses a
  call that is one of the repository's test commands (`SymphonyElixir.TestRunner.TestCommands`) with
  a message that names `run_tests`, and becomes the real program for any other call (`exec`: the same
  arguments, input, output, exit status and process, so a signal reaches it).

  ## Where they apply

  `place/2` writes them in a folder of the run's own before each of its agent's turns
  (`SymphonyElixir.Runner.Walk`), where they stay until the next, and `session_env/2` is what the
  harness's process starts with. The runner's own environment never has them, so what Symphony runs
  reaches the real programs:
  `run_tests`, `run_checks`, `run_e2e_tests`, the step list, the setup commands and its own git. A
  session without `run_tests` (QA's) gets none.

  Any program the agent starts inherits them: a script or a Makefile that calls a test program by
  name is refused there too, and so is a git hook the agent's own `git commit` runs.

  ## First on the PATH, whatever the shell

  A PATH set on the harness's process is not enough: a login shell's profile (macOS's `path_helper`,
  Debian's `/etc/profile`) puts the system's folders first again, and Claude Code's shell gets the
  run's runtimes in front of each command (`SymphonyElixir.Runner.Runtimes`). So the folders are put
  first once more where each shell ends its start, by `path.sh`:

    * Claude Code, the harness a run on a host has, reads `CLAUDE_ENV_FILE` before each command: here
      `claude-env.sh`, the runtimes' file, then `path.sh`;
    * `bash -lc` reads `BASH_ENV` after its profile, and `bash -c` reads it unless its input is a
      socket (bash takes that for a remote shell), when it keeps the PATH it is given;
    * zsh reads its startup files from `ZDOTDIR`: here files that read the user's own, then `path.sh`;
    * `sh -c` reads nothing and keeps the PATH it is given; `sh -lc`, which reads the profile and
      nothing after it, is started by the wrapper of `sh`, which puts `path.sh` before its command.

  A wrapper is on the PATH only while its real program is, so `command -v mix` answers as it would
  without them: each has a folder of its own, which `path.sh` adds when it finds the program.

  ## A program by its path

  No shell looks `./gradlew` up on the PATH. For one the manifest names, `paths.sh`, which bash and zsh
  read with `path.sh`, has a function of that name, and of the same file's path from the workspace's root and from
  the root of the disk, that calls its wrapper. A function is found by its name alone, so no text of a
  command is read.

  ## What goes past them

  They keep an agent from running tests by habit; they are no security boundary. These reach the real
  program:

    * a program by a path the manifest does not name (`/usr/bin/swift test`, `../gradlew test`);
    * a program by its path from a shell that has no such function: `sh -c './gradlew test'`, or after
      `exec`, `env` or `command`;
    * a login shell started by its own path, `/bin/sh -lc 'swift test'`, where the profile put the
      system's folders first;
    * a test command `TestCommands` cannot tell.

  `mise exec … -- <command>` and `xcrun <command>` are refused as the command is.

  ## The record

  A refusal leaves a file with its command in the folder. `take_refusals/1` reads and removes them, and
  the walk records each as an `agent.event` of kind `test_command_refused`.
  """

  alias SymphonyElixir.ProjectFiles
  alias SymphonyElixir.Runner.Runtimes
  alias SymphonyElixir.TestRunner.TestCommands
  alias SymphonyElixir.ToolNames

  @zsh_files ~w(.zshenv .zprofile .zshrc .zlogin)

  @doc """
  Writes the wrappers of `commands` in `folder`, in place of whatever it held, for an agent that works in
  `workspace`. With no command there
  is nothing to refuse and nothing is written. A refusal names the tools to call as `harness`'s
  agent calls them (`SymphonyElixir.ToolNames`).
  """

  @spec place(Path.t(), [TestCommands.command()], Path.t(), ToolNames.harness()) :: :ok | {:error, String.t()}
  def place(_folder, [], _workspace, _harness), do: :ok

  def place(folder, commands, workspace, harness) do
    {by_path, by_name} = Enum.split_with(commands, &TestCommands.by_path?(&1.program))
    # `mise exec -- mix test` and `xcrun swift test` start the command past the wrappers, so their own
    # refuse that call. `sh` has one for its login shell.
    programs = (["mise", "xcrun", "sh"] ++ Enum.map(by_name, & &1.program)) |> Enum.uniq()
    scripts = by_path |> Enum.group_by(&{&1.dir, &1.program}) |> Enum.sort() |> Enum.with_index()

    wrappers =
      for(program <- programs, do: {Path.join([folder, program, program]), wrapper(folder, program, by_name, harness)}) ++
        for({{_script, own}, index} <- scripts, do: {path_wrapper(folder, index), script_wrapper(folder, own, harness)})

    functions =
      for {{{dir, program}, _own}, index} <- scripts,
          name <- spellings(program, dir, workspace),
          do: {name, path_wrapper(folder, index)}

    startup = [
      {path_file(folder), path_script(folder, programs)},
      {paths_file(folder), paths_script(functions)},
      {claude_env_file(folder), claude_env_script(folder)}
    ]

    zsh = for name <- @zsh_files, do: {Path.join(zsh_folder(folder), name), zsh_script(folder, name)}

    _removed = File.rm_rf(folder)

    with :ok <- File.mkdir_p(refusals_folder(folder)),
         :ok <- write(startup ++ zsh, 0o600),
         :ok <- write(wrappers, 0o700) do
      :ok
    else
      {:error, reason} -> {:error, "#{:file.format_error(reason)}"}
    end
  end

  defp write(files, mode) do
    Enum.reduce_while(files, :ok, fn {path, contents}, :ok ->
      with :ok <- File.mkdir_p(Path.dirname(path)), :ok <- File.write(path, contents), :ok <- File.chmod(path, mode), do: {:cont, :ok}, else: (error -> {:halt, error})
    end)
  end

  @doc """
  What the harness's process starts with so the wrappers in `folder` come first in its agent's shell,
  over `path`, the PATH it would have had (see the moduledoc).
  """
  @spec session_env(Path.t(), String.t()) :: %{String.t() => String.t()}
  def session_env(folder, path) do
    wrapped = for program <- placed_programs(folder), System.find_executable(program), do: Path.join(folder, program)

    %{
      "PATH" => Enum.join(wrapped ++ [path], ":"),
      "CLAUDE_ENV_FILE" => claude_env_file(folder),
      "BASH_ENV" => path_file(folder),
      "ZDOTDIR" => zsh_folder(folder)
    }
  end

  defp placed_programs(folder), do: for(path <- Path.wildcard(Path.join([folder, "*", "*"])), Path.basename(path) == Path.basename(Path.dirname(path)), do: Path.basename(path))

  @doc "The commands the wrappers in `folder` refused since the last call, oldest first, each as a shell line."
  @spec take_refusals(Path.t()) :: [String.t()]
  def take_refusals(folder) do
    # A refusal still being written ends with `.part` and is taken once it has its name.
    paths = folder |> refusals_folder() |> Path.join("*.refused") |> Path.wildcard()

    for {_written_at, path, words} <- paths |> Enum.map(&read_refusal/1) |> Enum.sort(), words != [] do
      _removed = File.rm(path)
      ProjectFiles.command_line(words)
    end
  end

  defp read_refusal(path) do
    with {:ok, %{mtime: mtime}} <- File.stat(path, time: :posix), {:ok, contents} <- File.read(path) do
      {mtime, path, contents |> String.replace_invalid() |> String.split(<<0>>) |> Enum.drop(-1)}
    else
      _gone -> {0, path, []}
    end
  end

  defp refusals_folder(folder), do: Path.join(folder, "refusals")
  defp path_file(folder), do: Path.join(folder, "path.sh")
  defp paths_file(folder), do: Path.join(folder, "paths.sh")
  defp path_wrapper(folder, index), do: Path.join([folder, "paths", "#{index}"])
  defp claude_env_file(folder), do: Path.join(folder, "claude-env.sh")
  defp zsh_folder(folder), do: Path.join(folder, "zsh")

  # --- What the agent reads ---

  defp refusal_message(harness) do
    "Symphony did not run this: tests never run in your shell. " <>
      "Call the #{ToolNames.call_name(harness, "run_tests")} tool with the test files, or with single tests by the names #{ToolNames.call_name(harness, "list_tests")} gives. " <>
      "It runs them here, again whenever something changed, and records the result on the ticket. " <>
      "To prove a flaky test fixed, give it `repeat`. The step list and CI run the full suite."
  end

  # --- The scripts: POSIX sh, on macOS and Debian alike ---

  defp wrapper(folder, program, commands, harness) do
    """
    #!/bin/sh
    # Symphony's stand-in for `#{program}` in a coding agent's shell: refuses the repository's test
    # commands, and becomes the real program for any other call. Its variables are prefixed: one of the
    # agent's own, exported, reaches the real program as the agent set it.
    symphony_program=#{quoted(program)}
    #{shared_functions()}
    runs_tests() {
    #{started_command(program, commands)}  runs_tests_of_#{function_name(program)} "$@"
    }
    #{Enum.map_join(wrapped_by(program, commands), "\n", &tests_function(&1, commands))}
    #{refuse(folder, harness)}
    #{login_shell(folder, program)}#{become(folder)}
    """
  end

  # A program by its path is called with that path as its first argument, and is at that path.
  defp script_wrapper(folder, [%{program: program} | _more] = commands, harness) do
    """
    #!/bin/sh
    # Symphony's stand-in for `#{program}` in a coding agent's shell, as the wrappers of the programs on PATH.
    symphony_program=$1
    shift
    #{shared_functions()}
    runs_tests() { runs_tests_of_#{function_name(program)} "$@"; }
    #{tests_function(program, commands)}
    #{refuse(folder, harness)}
    exec "$symphony_program" "$@"
    """
  end

  defp shared_functions do
    """
    is_script() { case "$1" in "$2" | */"$2") ;; *) false ;; esac; }
    asks_about() { case "$1" in --help | -h | --version) ;; *) false ;; esac; }
    """
  end

  # The programs whose test commands the wrapper of `program` knows: its own, and those it may start.
  defp wrapped_by(program, commands) when program in ["mise", "xcrun"], do: Enum.uniq([program | Enum.map(commands, & &1.program)])
  defp wrapped_by(program, _commands), do: [program]

  defp function_name(program), do: String.replace(program, ~r/\W/, "_")

  # Holds when the arguments of a call of `program` are one of its test commands.
  defp tests_function(program, commands) do
    """
    runs_tests_of_#{function_name(program)}() {
    #{runs_nothing(TestCommands.options_that_run_nothing(program))}  while :; do
    #{for(%{program: ^program} = command <- commands, do: match_arguments(command.arguments) <> "\n")}    [ $# -gt 0 ] && ! asks_about "$1" || return 1
        case "$1" in
    #{checks_only(program)}#{skip_valued(TestCommands.skipped_options(program).valued)}      -*) shift ;;
          *) return 1 ;;
        esac
      done
    }
    """
  end

  defp runs_nothing([]), do: ""

  # Each option is looked for alone and after the word before it (`test list`). What follows `--` or `-args` is
  # the tests' own.
  defp runs_nothing(options) do
    {pairs, alone} = Enum.split_with(options, &String.contains?(&1, " "))

    pair = if pairs != [], do: "    case \"$symphony_before $symphony_word\" in #{patterns(pairs)}) return 1 ;; esac\n", else: ""

    """
      symphony_before=
      for symphony_word in "$@"; do
        case "$symphony_word" in -- | -args | --args) break ;; #{patterns(alone)}) return 1 ;; esac
    #{pair}    symphony_before=$symphony_word
      done
    """
  end

  # The shell's pattern of each: its words quoted, its `*` not.
  defp patterns(options), do: Enum.map_join(options, " | ", fn option -> option |> String.split("*") |> Enum.map_join("*", &if(&1 == "", do: "", else: quoted(&1))) end)

  # `sh -n script` reads the script and runs none of it. Its own options stand before the script's.
  defp checks_only(shell) when shell in ["sh", "bash"], do: "      --*) shift; continue ;;\n      -*n*) return 1 ;;\n"
  defp checks_only(_program), do: ""

  # The command `mise exec … -- <command>` or `xcrun … <command>` starts.
  defp started_command("mise", commands) do
    """
      if case "${1-}" in exec | x) ;; *) false ;; esac; then
        while [ $# -gt 0 ] && [ "$1" != -- ]; do shift; done
        [ $# -gt 1 ] || return 1
        shift
    #{started_program(commands)}
      fi
    """
  end

  defp started_command("xcrun", commands) do
    """
      while [ $# -gt 0 ]; do
        case "$1" in
          --sdk | -sdk | --toolchain | -toolchain) shift; [ $# -eq 0 ] || shift ;;
          -f | --find | -find | -h | --help | --version | --show-*) return 1 ;;
          -*) shift ;;
          *) break ;;
        esac
      done
      [ $# -gt 0 ] || return 1
    #{started_program(commands)}
    """
  end

  defp started_command(_program, _commands), do: ""

  defp started_program(commands) do
    programs = commands |> Enum.map(& &1.program) |> Enum.uniq()
    cases = Enum.map_join(programs, "\n", &"      #{quoted(&1)}) shift; runs_tests_of_#{function_name(&1)} \"$@\"; return ;;")
    "    case \"$1\" in\n#{cases}\n    esac\n    return 1"
  end

  # Holds when the call's arguments start with `arguments`, and the next asks no question.
  defp match_arguments(arguments) do
    count = length(arguments)
    words = arguments |> Enum.with_index(1) |> Enum.map_join(fn {word, index} -> " && #{match_word("\"$#{index}\"", word)}" end)
    "    if [ $# -ge #{count} ]#{words} && ! asks_about \"${#{count + 1}-}\"; then return 0; fi"
  end

  # A script is the same one by its path from any folder: `Tests/a.sh`, `./Tests/a.sh`, `macos/Tests/a.sh`.
  defp match_word(argument, word) do
    if String.contains?(word, "/"), do: "is_script #{argument} #{quoted(String.trim_leading(word, "./"))}", else: "[ #{argument} = #{quoted(word)} ]"
  end

  defp skip_valued([]), do: ""
  defp skip_valued(options), do: "      #{Enum.map_join(options, " | ", &quoted/1)}) shift; [ $# -eq 0 ] || shift ;;\n"

  defp refuse(folder, harness) do
    """
    if runs_tests "$@"; then
      symphony_refusal=#{quoted(refusals_folder(folder))}/$$
      { printf '%s\\0' "$symphony_program" "$@" >"$symphony_refusal.part" && /bin/mv "$symphony_refusal.part" "$symphony_refusal.refused"; } 2>/dev/null
      printf '%s\\n' #{quoted(refusal_message(harness))} >&2
      exit 1
    fi\
    """
  end

  # `sh -lc <command>` reads the system's profile, which puts the system's programs first, and nothing
  # after it: `path.sh` goes before its command, which stays as it is. The command is the first word
  # after the shell's options; the words after it are its own.
  defp login_shell(folder, "sh") do
    """
    symphony_login= symphony_takes= symphony_skip= symphony_at=0 symphony_found=
    for symphony_word in "$@"; do
      symphony_at=$((symphony_at + 1))
      if [ -n "$symphony_skip" ]; then symphony_skip=; continue; fi
      case "$symphony_word" in
        --login) symphony_login=1 ;;
        --?*) ;;
        [-+]?*)
          case "$symphony_word" in -*l*) symphony_login=1 ;; esac
          case "$symphony_word" in -*c*) symphony_takes=1 ;; esac
          case "$symphony_word" in *[oO]) symphony_skip=1 ;; esac ;;
        *) symphony_found=$symphony_at; break ;;
      esac
    done
    if [ -n "$symphony_login" ] && [ -n "$symphony_takes" ] && [ -n "$symphony_found" ]; then
      symphony_at=0
      for symphony_word in "$@"; do
        symphony_at=$((symphony_at + 1))
        if [ $symphony_at -eq 1 ]; then set --; fi
        if [ $symphony_at -eq "$symphony_found" ]; then symphony_word=#{quoted(". " <> quoted(path_file(folder)) <> "; ")}$symphony_word; fi
        set -- "$@" "$symphony_word"
      done
    fi
    """
  end

  defp login_shell(_folder, _program), do: ""

  defp become(folder) do
    """
    symphony_rest=$PATH:
    while [ -n "$symphony_rest" ]; do
      symphony_folder=${symphony_rest%%:*}
      symphony_rest=${symphony_rest#*:}
      case "$symphony_folder" in #{quoted(folder)}/*) continue ;; '') symphony_folder=. ;; esac
      if [ -f "$symphony_folder/$symphony_program" ] && [ -x "$symphony_folder/$symphony_program" ]; then exec "$symphony_folder/$symphony_program" "$@"; fi
    done
    printf '%s\\n' "$symphony_program: command not found" >&2
    exit 127\
    """
  end

  # Takes each wrapper's folder off the PATH wherever it stands, then puts it first if the real program
  # is there. Read by bash, zsh and sh: builtins only, and no word splitting, which zsh has none of.
  defp path_script(folder, programs) do
    moves =
      Enum.map_join(programs, fn program ->
        """
        symphony_wrapper=#{quoted(Path.join(folder, program))}
        PATH=":$PATH:"
        while case "$PATH" in *:"$symphony_wrapper":*) true ;; *) false ;; esac; do PATH="${PATH%%:"$symphony_wrapper":*}:${PATH#*:"$symphony_wrapper":}"; done
        PATH="${PATH#:}"
        PATH="${PATH%:}"
        if command -v #{quoted(program)} >/dev/null 2>&1; then PATH="$symphony_wrapper:$PATH"; fi
        """
      end)

    # A function named by a path is bash's and zsh's alone, and bash's only outside its POSIX mode (`sh`).
    paths = quoted(paths_file(folder))

    restore_agent_path() <>
      moves <>
      "unset symphony_wrapper\nexport PATH\nif [ -n \"${ZSH_VERSION-}\" ]; then . #{paths}; elif [ -n \"${BASH_VERSION-}\" ]; then case \":${SHELLOPTS-}:\" in *:posix:*) ;; *) . #{paths} ;; esac; fi\n"
  end

  # A login shell's profile set the PATH anew: the agent's is put back in front (`Runtimes`). `shopt`
  # is bash's, which macOS's `sh` is too, and `[[ -o login ]]` zsh's.
  defp restore_agent_path do
    """
    if [ -n "${SYMPHONY_AGENT_PATH-}" ]; then
      if [ -n "${ZSH_VERSION-}" ]; then
        if [[ -o login ]]; then PATH="$SYMPHONY_AGENT_PATH:$PATH"; fi
      elif [ -n "${BASH_VERSION-}" ] && shopt -q login_shell; then PATH="$SYMPHONY_AGENT_PATH:$PATH"; fi
    fi
    """
  end

  defp paths_script(functions) do
    Enum.map_join(functions, fn {name, wrapper} -> "function #{name} { #{quoted(wrapper)} #{name} \"$@\"; }\n" end)
  end

  # How an agent writes the path of the manifest's `program`, called from `dir`: as the manifest does, from
  # the workspace's root, and from the disk's. One with a character a shell would read is left out.
  defp spellings(program, dir, workspace) do
    inside = if dir, do: dir |> Path.join(program) |> Path.expand("/") |> Path.relative_to("/")
    own = Path.relative_to(Path.expand(program, "/"), "/")
    written = if Path.type(program) == :absolute, do: [program], else: [program, own, "./" <> own]
    from_root = if inside && Path.type(program) != :absolute, do: [inside, "./" <> inside, Path.join(workspace, inside)], else: []
    (written ++ from_root) |> Enum.uniq() |> Enum.filter(&(&1 =~ ~r{\A[\w.+@-]*/[\w./+@-]*\z}))
  end

  defp claude_env_script(folder) do
    runtimes = quoted(Runtimes.env_file())
    "if [ -r #{runtimes} ]; then . #{runtimes}; fi\n. #{quoted(path_file(folder))}\n"
  end

  # The user's own file first, as zsh would have read it, and the next startup file from here again.
  defp zsh_script(folder, name) do
    "if [ -r \"$HOME/#{name}\" ]; then . \"$HOME/#{name}\"; fi\nZDOTDIR=#{quoted(zsh_folder(folder))}\n. #{quoted(path_file(folder))}\n"
  end

  defp quoted(text), do: "'" <> String.replace(text, "'", "'\\''") <> "'"
end
