defmodule SymphonyElixir.Infrastructure.Secrets.Keychain do
  @moduledoc """
  The secret store's key in the macOS Keychain, as a generic password (service
  `Symphony infrastructure secrets`, account `symphony`) holding the key in hex. The first
  read finds none (`security` exits 44) and adds a new random key, unless told not to make one
  (`create: false`), when it answers `:key_missing`.

  The new key never goes on a command line, where any process of the Mac could read it: the
  `add-generic-password` command is written to `security -i` on its standard input, through a pipe
  (`/bin/sh -c 'head -n 1 | "$0" "$@"'`, whose `head` ends the input after the one line, so
  `security` exits with that command's status). It is in no argument, no environment variable and
  no file.

  `security` runs through `runner:` (`fn command, args, input -> {output, status} end`, `input` nil
  or the line written to its standard input; default `run/3`), so a test drives it without the
  Keychain. A failure names the step and `security`'s exit status, never its output.
  """

  @behaviour SymphonyElixir.Infrastructure.Secrets.KeySource

  @service "Symphony infrastructure secrets"
  @account "symphony"
  @item_not_found 44
  @timeout_ms 60_000
  # `head` ends `security`'s input after the one line written to it; the script holds no key.
  @stdin_script ~s(head -n 1 | "$0" "$@")

  @impl true
  def fetch_key(opts) do
    runner = Keyword.get(opts, :runner, &run/3)
    service = Keyword.get(opts, :service, @service)

    case runner.("security", ["find-generic-password", "-s", service, "-a", @account, "-w"], nil) do
      {output, 0} -> decode(output)
      {_output, @item_not_found} -> if Keyword.get(opts, :create, true), do: add(runner, service), else: {:error, :key_missing}
      {_output, status} -> {:error, {:keychain_read_failed, status}}
    end
  end

  @doc """
  Runs `command` with `args` and answers its output and exit status (`:timeout` when it runs longer
  than `timeout_ms`). With `input`, `input` (one line, its newline added) is written to the
  command's standard input and never appears in a process's arguments.
  """
  @spec run(String.t(), [String.t()], String.t() | nil) :: {String.t(), non_neg_integer() | :timeout}
  def run(command, args, input), do: run(command, args, input, @timeout_ms)

  @doc "`run/3` with its own time limit."
  @spec run(String.t(), [String.t()], String.t() | nil, timeout()) :: {String.t(), non_neg_integer() | :timeout}
  def run(command, args, nil, _timeout_ms), do: System.cmd(command, args)

  def run(command, args, input, timeout_ms) when is_binary(input) do
    port =
      Port.open({:spawn_executable, "/bin/sh"}, [
        :binary,
        :exit_status,
        :stderr_to_stdout,
        args: ["-c", @stdin_script, command | args]
      ])

    true = Port.command(port, [input, ?\n])
    collect(port, [], timeout_ms)
  end

  defp collect(port, output, timeout_ms) do
    receive do
      {^port, {:data, data}} -> collect(port, [output, data], timeout_ms)
      {^port, {:exit_status, status}} -> {IO.iodata_to_binary(output), status}
    after
      timeout_ms ->
        Port.close(port)
        {IO.iodata_to_binary(output), :timeout}
    end
  end

  defp add(runner, service) do
    key = :crypto.strong_rand_bytes(32)
    command = Enum.join(["add-generic-password", "-s", quote_arg(service), "-a", @account, "-w", Base.encode16(key, case: :lower)], " ")

    case runner.("security", ["-i"], command) do
      {_output, 0} -> {:ok, key}
      {_output, status} -> {:error, {:keychain_write_failed, status}}
    end
  end

  # `security -i` splits its line on spaces and keeps a double-quoted word whole.
  defp quote_arg(word), do: ~s("#{String.replace(word, ~s("), "")}")

  defp decode(output) do
    case output |> String.trim() |> Base.decode16(case: :mixed) do
      {:ok, <<_::256>> = key} -> {:ok, key}
      _other -> {:error, :keychain_key_invalid}
    end
  end
end
