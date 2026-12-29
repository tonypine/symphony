defmodule SymphonyElixir.AgentRootCertificatesTest do
  # Not async: it sets the application's own config.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias SymphonyElixir.{AgentCaches, AgentEnv, AgentRootCertificates, AgentSandboxConfig}

  @first "-----BEGIN CERTIFICATE-----\nZmlyc3Q=\n-----END CERTIFICATE-----\n"
  @second "-----BEGIN CERTIFICATE-----\nc2Vjb25k\n-----END CERTIFICATE-----\n"

  setup do
    folder = Path.join(System.tmp_dir!(), "symphony-agent-root-certificates-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf(folder) end)
    {:ok, folder: folder, path: Path.join([folder, "symphony", "root-certificates.pem"])}
  end

  defp printing(text), do: {"/bin/sh", ["-c", ~s(printf '%s' "$1"), "sh", text]}

  test "names a file with every authority the system lists, and follows the list when it changes or the file goes", %{folder: folder, path: path} do
    named = %{"SSL_CERT_FILE" => path}

    assert AgentRootCertificates.env(%{}, %{list_command: printing(@first), path: path}) == named
    assert File.read!(path) == @first

    assert AgentRootCertificates.env(%{"SSL_CERT_FILE" => ""}, %{list_command: printing(@first <> @second), path: path}) == named
    assert File.read!(path) == @first <> @second

    File.rm!(path)
    assert AgentRootCertificates.env(%{}, %{list_command: printing(@first), path: path}) == named
    assert File.read!(path) == @first
    assert File.ls!(Path.join(folder, "symphony")) == ["root-certificates.pem"]
  end

  test "an agent's environment names it, unless Symphony's own names another", %{path: path} do
    before = Application.fetch_env!(:symphony_elixir, :agent_root_certificates)
    own = System.get_env("SSL_CERT_FILE")

    on_exit(fn ->
      Application.put_env(:symphony_elixir, :agent_root_certificates, before)
      if own, do: System.put_env("SSL_CERT_FILE", own), else: System.delete_env("SSL_CERT_FILE")
    end)

    Application.put_env(:symphony_elixir, :agent_root_certificates, list_command: printing(@first), path: path)

    System.delete_env("SSL_CERT_FILE")
    assert {~c"SSL_CERT_FILE", String.to_charlist(path)} in AgentEnv.build()
    assert {~c"SSL_CERT_FILE", String.to_charlist(path)} in AgentEnv.build_with(%{"STEP" => "one"})

    System.put_env("SSL_CERT_FILE", "/custom/operator.pem")
    assert {~c"SSL_CERT_FILE", ~c"/custom/operator.pem"} in AgentEnv.build()
  end

  test "a list that can't be read or kept names no file and says why", %{folder: folder, path: path} do
    refused = {"/bin/sh", ["-c", "echo 'The specified keychain could not be found.' >&2; exit 44"]}

    log = capture_log(fn -> assert AgentRootCertificates.env(%{}, %{list_command: refused, path: path}) == %{} end)
    assert log =~ "/bin/sh answered no certificate (exit 44): The specified keychain could not be found."
    refute File.exists?(path)

    File.mkdir_p!(folder)
    File.write!(Path.join(folder, "symphony"), "a file where the folder goes")
    log = capture_log(fn -> assert AgentRootCertificates.env(%{}, %{list_command: printing(@first), path: path}) == %{} end)
    assert log =~ "macOS's whole list could not be kept at #{path}: "
  end

  test "where the system's own file holds them all, no file is named", %{path: path} do
    assert AgentRootCertificates.env(%{}, %{list_command: nil, path: path}) == %{}
    refute File.exists?(path)
  end

  test "the file is where an agent's sandbox may read and never write" do
    %{path: path} = AgentRootCertificates.config([])

    denied = Enum.map(AgentSandboxConfig.deny_read_paths(), &Path.expand/1) ++ AgentSandboxConfig.state_secret_paths()
    refute Enum.any?(denied, &String.starts_with?(path, &1 <> "/"))

    %{root: writable} = AgentCaches.config([], %{})
    refute String.starts_with?(path, writable <> "/")
  end
end
