defmodule SymphonyElixir.Infrastructure.AgentBinaryTest do
  # Changes the app's `:host_agent` environment: not async.
  use ExUnit.Case, async: false

  alias SymphonyElixir.Infrastructure.AgentBinary

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp_dir} do
    previous = Application.get_env(:symphony_elixir, :host_agent)
    on_exit(fn -> Application.put_env(:symphony_elixir, :host_agent, previous) end)
    Application.put_env(:symphony_elixir, :host_agent, binary_dir: tmp_dir)
    :ok
  end

  test "the configured folder's binary answers for its architecture", %{tmp_dir: tmp_dir} do
    path = Path.join(tmp_dir, "symphony-agent-linux-arm64")
    File.write!(path, "binary")
    assert AgentBinary.path("arm64") == {:ok, path}
    assert AgentBinary.arches() == ["amd64", "arm64", "darwin-arm64", "windows-amd64"]
  end

  test "a Windows machine's binary answers for windows-amd64", %{tmp_dir: tmp_dir} do
    path = Path.join(tmp_dir, "symphony-agent-windows-amd64.exe")
    File.write!(path, "MZ")
    assert AgentBinary.path("windows-amd64") == {:ok, path}
  end

  test "a macOS host's binary answers for darwin-arm64, apart from Linux's arm64", %{tmp_dir: tmp_dir} do
    path = Path.join(tmp_dir, "symphony-agent-darwin-arm64")
    File.write!(path, "Mach-O")
    assert AgentBinary.path("darwin-arm64") == {:ok, path}
    assert AgentBinary.path("arm64") == {:error, :not_built}
  end

  test "a binary's SHA-256 is its own, in lowercase hex", %{tmp_dir: tmp_dir} do
    File.write!(Path.join(tmp_dir, "symphony-agent-windows-amd64.exe"), "MZ agent")
    assert AgentBinary.sha256("windows-amd64") == {:ok, Base.encode16(:crypto.hash(:sha256, "MZ agent"), case: :lower)}
    assert AgentBinary.sha256("amd64") == {:error, :not_built}
    assert AgentBinary.sha256("mips") == {:error, :unknown_arch}
  end

  test "a binary is hashed once, until another build is put in its place", %{tmp_dir: tmp_dir} do
    path = Path.join(tmp_dir, "symphony-agent-windows-amd64.exe")
    File.write!(path, "MZ agent")
    stamp = 1_765_000_000
    File.touch!(path, stamp)
    first = Base.encode16(:crypto.hash(:sha256, "MZ agent"), case: :lower)
    assert AgentBinary.sha256("windows-amd64") == {:ok, first}

    # Same size, time and file: the kept digest answers, the file is not read again.
    File.write!(path, "MZ other")
    File.touch!(path, stamp)
    assert AgentBinary.sha256("windows-amd64") == {:ok, first}

    File.write!(path, "MZ new build")
    assert AgentBinary.sha256("windows-amd64") == {:ok, Base.encode16(:crypto.hash(:sha256, "MZ new build"), case: :lower)}
  end

  test "an architecture not served, or not built anywhere, has none" do
    assert AgentBinary.path("riscv64") == {:error, :unknown_arch}
    assert AgentBinary.path("darwin-amd64") == {:error, :unknown_arch}
    assert AgentBinary.path("amd64") == {:error, :not_built}
    assert AgentBinary.path("darwin-arm64") == {:error, :not_built}
  end

  test "with no folder configured, the release's priv folder, then the checkout's build" do
    Application.put_env(:symphony_elixir, :host_agent, [])
    built = Path.join(File.cwd!(), "host_agent/dist/symphony-agent-linux-amd64")
    expected = if File.regular?(built), do: {:ok, built}, else: {:error, :not_built}
    assert AgentBinary.path("amd64") == expected
  end

  test "the Windows installer answers when built, and is served with Symphony's address after it", %{tmp_dir: tmp_dir} do
    assert AgentBinary.installer_path() == {:error, :not_built}
    path = Path.join(tmp_dir, "symphony-agent-installer-windows-amd64.exe")
    File.write!(path, "MZ")
    assert AgentBinary.installer_path() == {:ok, path}
    # Of the program alone: the address follows it.
    assert AgentBinary.installer_sha256() == {:ok, Base.encode16(:crypto.hash(:sha256, "MZ"), case: :lower)}
    assert AgentBinary.installer_with_address(path, "https://a.test/agent") == "MZhttps://a.test/agent" <> <<20::32-big>> <> "SYMPHONY-ADDRESS"

    assert AgentBinary.installer_with_address(path, "https://a.test/agent", "PEM") ==
             "MZPEM" <> <<3::32-big>> <> "SYMPHONY-CA" <> "https://a.test/agent" <> <<20::32-big>> <> "SYMPHONY-ADDRESS"
  end
end
