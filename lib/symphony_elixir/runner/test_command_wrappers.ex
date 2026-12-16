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

    * Claude Code reads `CLAUDE_ENV_FILE` before each command: here `claude-env.sh`, the runtimes'
      file, then `path.sh`;
    * `bash -lc` reads `BASH_ENV` after its profile, and `bash -c` reads it unless its input is a
      socket (bash takes that for a remote shell), when it keeps the PATH it is given;
    * zsh reads its startup files from `ZDOTDIR`: here files that read the user's own, then `path.sh`;
    * `sh -c` reads nothing and keeps the PATH it is given.

  A wrapper is on the PATH only while its real program is, so `command -v mix` answers as it would
  without them: each has a folder of its own, which `path.sh` adds when it finds the program.

  ## What goes past them

  They keep an agent from running tests by habit; they are no security boundary. A program called by
  its path (`/usr/bin/swift test`, `./gradlew test`), through `xcrun`, or from a `sh -lc` of the
  agent's own reaches the real one, as does a test command `TestCommands` cannot tell.
  `mise exec … -- <command>` is refused.

  ## The record

  A refusal leaves a file with its command in the folder. `take_refusals/1` reads and removes them, and
  the walk records each as an `agent.event` of kind `test_command_refused`.
  """

  alias SymphonyElixir.ProjectFiles
  alias SymphonyElixir.Runner.Runtimes
  alias SymphonyElixir.TestRunner.TestCommands

  @zsh_files ~w(.zshenv .zprofile .zshrc .zlogin)

  @doc """
  Writes the wrappers of `commands` in `folder`, in place of whatever it held. With no command there
  is nothing to refuse and nothing is written.
  """
  @spec place(Path.t(), [TestCommands.command()]) :: :ok | {:error, String.t()}
  def place(_folder, []), do: :ok

  def place(folder, commands) do
    # `mise exec -- mix test`: mise puts the runtimes it starts the command with before the wrappers,
    # so its own wrapper refuses that call.
    programs = ["mise" | Enum.map(commands, & &1.program)] |> Enum.uniq()
    wrappers = for program <- programs, do: {Path.join([folder, program, program]), wrapper(folder, program, commands)}
    startup = [{path_file(folder), path_script(folder, programs)}, {claude_env_file(folder), claude_env_script(folder)}]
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
  over `path`, the PATH it would have had (see the moduledoc). It is the same for every harness.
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
  defp claude_env_file(folder), do: Path.join(folder, "claude-env.sh")
  defp zsh_folder(folder), do: Path.join(folder, "zsh")

  # --- What the agent reads ---

  # DRAFT: the Director approves this wording before it ships.
  defp refusal_message do
    "Symphony did not run this: it is a test command, and tests never run in your shell. " <>
      "Call the run_tests tool with the test files instead: it runs them here, returns the failures and records the result on the ticket. " <>
      "To prove a flaky test fixed, give it `repeat`. " <>
      "The step list and CI run the full suite."
  end

  # --- The scripts: POSIX sh, on macOS and Debian alike ---

  defp wrapper(folder, program, commands) do
    """
    #!/bin/sh
    # Symphony's stand-in for `#{program}` in a coding agent's shell: refuses the repository's test
    # commands, and becomes the real program for any other call. Its variables are prefixed: one of the
    # agent's own, exported, reaches the real program as the agent set it.
    symphony_program=#{quoted(program)}
    is_script() { case "$1" in "$2" | */"$2") ;; *) false ;; esac; }
    asks_about() { case "$1" in --help | -h | --version) ;; *) false ;; esac; }
    runs_tests() {
    #{started_command(program, commands)}  while :; do
    #{for(%{program: ^program} = command <- commands, do: match_arguments(command.arguments) <> "\n")}    [ $# -gt 0 ] && ! asks_about "$1" || return 1
        case "$1" in
    #{skip_valued(TestCommands.skipped_options(program).valued)}      -*) shift ;;
          *) return 1 ;;
        esac
      done
    }
    #{refuse_or_become(folder)}
    """
  end

  # The command `mise exec … -- <command>` starts, matched with its program as its first word.
  defp started_command("mise", commands) do
    """
      if case "${1-}" in exec | x) ;; *) false ;; esac; then
        while [ $# -gt 0 ] && [ "$1" != -- ]; do shift; done
        [ $# -gt 1 ] || return 1
        shift
    #{Enum.map_join(commands, "\n", &match_arguments([&1.program | &1.arguments]))}
        return 1
      fi
    """
  end

  defp started_command(_program, _commands), do: ""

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

  defp refuse_or_become(folder) do
    """
    if runs_tests "$@"; then
      symphony_refusal=#{quoted(refusals_folder(folder))}/$$
      { printf '%s\\0' "$symphony_program" "$@" >"$symphony_refusal.part" && /bin/mv "$symphony_refusal.part" "$symphony_refusal.refused"; } 2>/dev/null
      printf '%s\\n' #{quoted(refusal_message())} >&2
      exit 1
    fi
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

    moves <> "unset symphony_wrapper\nexport PATH\n"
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
