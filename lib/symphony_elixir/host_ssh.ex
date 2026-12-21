defmodule SymphonyElixir.HostSsh do
  @moduledoc """
  What `symphony host ssh` and `symphony host screenshot` run: the system's `ssh`, with Symphony's key and no other
  (`IdentitiesOnly`), the host key the VM reported and no other (`StrictHostKeyChecking`, a known
  hosts file of its own), and none of the person's own ssh configuration.

  `ssh` needs the person's terminal as it is: Ctrl-C, the window's size, the standard streams. The
  BEAM can't hand those over, so it does not run `ssh`. The release's launcher
  (`rel/overlays/bin/symphony-app`) does, from the folder it makes for the session and names in
  `SYMPHONY_HOST_SSH_HANDOFF`: this module writes there the known hosts file, the `ssh` command
  (`ssh.sh`) and, last, the session's id (`session`), whose presence tells the launcher to run it. The
  launcher then has the session's end recorded (`symphony host ssh-ended`) and exits with `ssh`'s
  status.
  """

  alias SymphonyElixir.Infrastructure.{AgentBinary, Cloudflared}
  alias SymphonyElixir.Paths

  @handoff_env "SYMPHONY_HOST_SSH_HANDOFF"
  @ssh "/usr/bin/ssh"
  @connect_seconds 15

  @doc "The launcher's folder for the session, or nil outside the packaged build."
  @spec handoff_folder() :: Path.t() | nil
  def handoff_folder do
    case System.get_env(@handoff_env) do
      folder when folder in [nil, ""] -> nil
      folder -> folder
    end
  end

  @doc """
  Writes in `folder` what the launcher runs: `ssh` to `connection`
  (`t:SymphonyElixir.Infrastructure.OperatorSession.connection/0`), running `command` there, or a
  shell when it is nil. With an `output_file`, what the command prints is kept there, once it has
  succeeded, and the file's path is printed. `{:error, sentence}` when the key is not on this machine or a file can't be
  written.
  """
  @spec hand_off(Path.t(), map(), String.t() | nil, Path.t() | nil) :: :ok | {:error, String.t()}
  def hand_off(folder, connection, command, output_file \\ nil) do
    known_hosts = Path.join(folder, "known_hosts")

    files = [
      {known_hosts, "#{connection.address} #{connection.host_key}\n"},
      {Path.join(folder, "ssh.sh"), ssh_script(Enum.map_join([@ssh | arguments(connection, known_hosts, command)], " ", &shell_quote/1), output_file)},
      {Path.join(folder, "session"), connection.session_id <> "\n"}
    ]

    if File.regular?(connection.key_file),
      do: Enum.reduce_while(files, :ok, &write/2),
      else: {:error, "Symphony's SSH key is not at #{connection.key_file} on this machine: run this on the machine Symphony runs on, as its user"}
  end

  # `symphony-agent screenshot` on the host, whose standard output is the picture. A VM provisioned before
  # it has neither the command (its agent would start a second agent) nor the approval that keeps macOS's
  # prompt off the desktop, and is left alone.
  @screenshot_command "test -e /opt/symphony/screenshots-approved || { echo 'This VM is not set up for screenshots. One made before Symphony took them needs a recreate; a desktop user Symphony did not make is left as it is.' >&2; exit 1; }; " <>
                        "exec sudo -n /opt/symphony/symphony-agent screenshot"

  @doc "The command that prints a picture of the host's desktop."
  @spec screenshot_command() :: String.t()
  def screenshot_command, do: @screenshot_command

  defp ssh_script(ssh, nil), do: "exec #{ssh}\n"

  # A command that fails leaves the file there was, and its own status.
  defp ssh_script(ssh, output_file) do
    [partial, file] = Enum.map([output_file <> ".partial", output_file], &shell_quote/1)

    """
    trap 'rm -f -- "$partial"' EXIT
    partial=#{partial}
    #{ssh} > "$partial" || exit $?
    mv -f -- "$partial" #{file} && printf '%s\\n' #{file}
    """
  end

  defp write({path, content}, :ok) do
    case File.write(path, content) do
      :ok -> {:cont, :ok}
      {:error, reason} -> {:halt, {:error, "Could not write #{path}: #{:file.format_error(reason)}"}}
    end
  end

  @doc """
  Writes in `folder` what the launcher runs for the command of session `session_id`, which Symphony at
  `control_url` carries to a Linux host: the host agent's `carry-host-command`, this machine's build of
  it, with the person's own streams. The BEAM can't give it those: it reads a pipe only whole and recodes
  a terminal's bytes. `session.json` names the file the control token is in, never the token: the folder
  is not one agents are kept from (`SymphonyElixir.StateSecrets`).
  """
  @spec hand_off_carried(Path.t(), String.t(), String.t()) :: :ok | {:error, String.t()}
  def hand_off_carried(folder, session_id, control_url) do
    platform = Cloudflared.platform()

    case AgentBinary.path(String.replace_prefix(platform, "linux-", "")) do
      {:ok, agent} ->
        session = Path.join(folder, "session.json")
        command = Enum.map_join([agent, "carry-host-command", session], " ", &shell_quote/1)

        files = [
          {session, Jason.encode!(%{control_url: control_url, token_file: Paths.control_token_file(), session_id: session_id})},
          {Path.join(folder, "ssh.sh"), "exec #{command}\n"},
          {Path.join(folder, "session"), session_id <> "\n"}
        ]

        Enum.reduce_while(files, :ok, &write/2)

      {:error, _none} ->
        {:error, "This build of Symphony holds no host agent for #{platform}, which carries the command's streams: make host-agent builds it"}
    end
  end

  @doc "`ssh`'s arguments for `connection`, with `known_hosts` the file that pins its host key."
  @spec arguments(map(), Path.t(), String.t() | nil) :: [String.t()]
  def arguments(connection, known_hosts, command) do
    # `-i` would do, but for a path with a percent: it checks the path as given and opens it expanded.
    options = [
      "IdentityFile=" <> config_path(connection.key_file),
      "IdentitiesOnly=yes",
      "IdentityAgent=none",
      "PreferredAuthentications=publickey",
      "StrictHostKeyChecking=yes",
      "HostKeyAlgorithms=ssh-ed25519",
      "UserKnownHostsFile=" <> config_path(known_hosts),
      "GlobalKnownHostsFile=/dev/null",
      "ConnectTimeout=#{@connect_seconds}",
      "ServerAliveInterval=30"
    ]

    # After `--`, ssh reads no option: a command may start with a dash.
    ["-F", "/dev/null"] ++
      Enum.flat_map(options, &["-o", &1]) ++ ["--", "#{connection.user}@#{connection.address}"] ++ List.wrap(command)
  end

  # ssh splits these options at spaces and expands their percents.
  defp config_path(path), do: ~s("#{String.replace(path, "%", "%%")}")

  defp shell_quote(text), do: "'" <> String.replace(text, "'", "'\\''") <> "'"

  @doc """
  Writes in `folder` what the launcher runs for `symphony vm shell`: the host agent's `carry-vm-session`, this
  machine's build of it, which opens a shell session on `vm` for `person` at Symphony's `control_url` with the
  terminal's own size and carries it with the person's own streams. `session.json` names the file the control
  token is in, never the token. Symphony records the session's start and its end itself.
  """
  @spec hand_off_vm_shell(Path.t(), String.t(), String.t(), String.t()) :: :ok | {:error, String.t()}
  def hand_off_vm_shell(folder, vm, person, control_url) do
    platform = Cloudflared.platform()

    case AgentBinary.path(String.replace_prefix(platform, "linux-", "")) do
      {:ok, agent} ->
        session = Path.join(folder, "session.json")
        command = Enum.map_join([agent, "carry-vm-session", session], " ", &shell_quote/1)

        files = [
          {session, Jason.encode!(%{control_url: control_url, token_file: Paths.control_token_file(), vm: vm, person: person})},
          {Path.join(folder, "ssh.sh"), "exec #{command}\n"},
          {Path.join(folder, "vm-session"), vm <> "\n"}
        ]

        Enum.reduce_while(files, :ok, &write/2)

      {:error, _none} ->
        {:error, "This build of Symphony holds no host agent for #{platform}, which carries the shell's streams: make host-agent builds it"}
    end
  end
end
