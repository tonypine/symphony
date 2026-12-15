defmodule SymphonyElixir.HostSshTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.HostSsh

  @moduletag :tmp_dir

  defp connection(root) do
    folder = Path.join(root, "Application Support 100%")
    File.mkdir_p!(folder)
    key_file = Path.join(folder, "id_ed25519")
    File.write!(key_file, "the private key")
    %{session_id: "ssh_1", address: "192.168.64.5", user: "symphony-operator", host_key: "ssh-ed25519 AAAAhost", key_file: key_file}
  end

  # The script with its ssh replaced by one that prints each argument on a line.
  defp arguments_run(folder) do
    script = folder |> Path.join("ssh.sh") |> File.read!()
    assert String.starts_with?(script, "exec '/usr/bin/ssh' ")
    printing = Path.join(folder, "printing.sh")
    File.write!(printing, String.replace(script, "exec '/usr/bin/ssh'", ~S(printf '%s\n')))
    {output, 0} = System.cmd("/bin/sh", [printing])
    output
  end

  test "the launcher gets the pinned host key, the command word for word and the session's id, never the key", %{tmp_dir: root} do
    connection = connection(root)
    command = ~S(echo "it's $HOME"; ls '*')
    assert HostSsh.hand_off(root, connection, command) == :ok

    assert File.read!(Path.join(root, "known_hosts")) == "192.168.64.5 ssh-ed25519 AAAAhost\n"
    assert File.read!(Path.join(root, "session")) == "ssh_1\n"
    assert String.ends_with?(arguments_run(root), "\n--\nsymphony-operator@192.168.64.5\n#{command}\n")
    for file <- ~w(known_hosts ssh.sh session), do: refute(File.read!(Path.join(root, file)) =~ "the private key")

    assert HostSsh.hand_off(root, connection, nil) == :ok
    assert String.ends_with?(arguments_run(root), "\n--\nsymphony-operator@192.168.64.5\n")
  end

  # ssh itself says how it reads the arguments (`-G` connects to nothing): the paths hold a space and
  # a percent, as a Mac's Application Support does the first.
  test "ssh takes Symphony's key, the pinned host key and nothing of the person's configuration", %{tmp_dir: root} do
    connection = connection(root)
    known_hosts = Path.join(Path.dirname(connection.key_file), "known_hosts")
    {output, 0} = System.cmd("/usr/bin/ssh", ["-G" | HostSsh.arguments(connection, known_hosts, "-v")])
    settings = output |> String.split("\n") |> Enum.map(&String.downcase/1)

    for setting <- [
          "user symphony-operator",
          "hostname 192.168.64.5",
          "identitiesonly yes",
          "identityagent none",
          "stricthostkeychecking true",
          "preferredauthentications publickey",
          "globalknownhostsfile /dev/null"
        ],
        do: assert(setting in settings, "#{setting} in\n#{output}")

    assert Enum.any?(settings, &(String.starts_with?(&1, "userknownhostsfile ") and &1 =~ "known_hosts"))
    assert ["identityfile " <> _path] = Enum.filter(settings, &String.starts_with?(&1, "identityfile "))
  end

  # ssh replaced by a command that prints, or fails.
  defp run_screenshot(folder, file, instead) do
    connection = connection(folder)
    assert HostSsh.hand_off(folder, connection, HostSsh.screenshot_command(), file) == :ok
    script = folder |> Path.join("ssh.sh") |> File.read!()
    assert script =~ "exec sudo -n /opt/symphony/symphony-agent screenshot' > "
    File.write!(Path.join(folder, "fake.sh"), Regex.replace(~r{^'/usr/bin/ssh' .* > }m, script, "#{instead} > "))
    System.cmd("/bin/sh", [Path.join(folder, "fake.sh")])
  end

  test "a screenshot is kept in its file, and one that fails leaves the file there was", %{tmp_dir: root} do
    file = Path.join(root, "Tony's desktop.png")
    assert run_screenshot(root, file, "printf picture") == {file <> "\n", 0}
    assert File.read!(file) == "picture"

    assert run_screenshot(root, file, "sh -c 'printf half; exit 7'") == {"", 7}
    assert File.read!(file) == "picture"
    refute File.exists?(file <> ".partial")
  end

  test "a VM made before screenshots is told apart before its agent is run" do
    command = String.replace(HostSsh.screenshot_command(), "/opt/symphony/screenshots-approved", "/no/such/file")
    {output, 1} = System.cmd("/bin/sh", ["-c", command], stderr_to_stdout: true)
    assert output == "This VM was made before Symphony took screenshots: recreate it.\n"
  end

  test "a key that is not on this machine and a folder that can't be written are sentences", %{tmp_dir: root} do
    connection = connection(root)
    assert {:error, "Symphony's SSH key is not at /no/key on this machine: " <> _where} = HostSsh.hand_off(root, %{connection | key_file: "/no/key"}, nil)
    refute File.exists?(Path.join(root, "session"))
    assert HostSsh.hand_off(root <> "/gone", connection, nil) == {:error, "Could not write #{root}/gone/known_hosts: no such file or directory"}
  end

  test "the launcher's folder comes from its environment" do
    assert HostSsh.handoff_folder() == nil
    System.put_env("SYMPHONY_HOST_SSH_HANDOFF", "/tmp/handoff")
    on_exit(fn -> System.delete_env("SYMPHONY_HOST_SSH_HANDOFF") end)
    assert HostSsh.handoff_folder() == "/tmp/handoff"
  end
end
