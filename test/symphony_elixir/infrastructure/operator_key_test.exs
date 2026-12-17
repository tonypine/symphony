defmodule SymphonyElixir.Infrastructure.OperatorKeyTest do
  use ExUnit.Case, async: true

  import Bitwise

  alias SymphonyElixir.Infrastructure
  alias SymphonyElixir.Infrastructure.OperatorKey

  @moduletag :tmp_dir

  defp mode(path), do: File.stat!(path).mode &&& 0o777

  test "the pair is made once, for Symphony's user only, and only its public half is answered", %{tmp_dir: root} do
    directory = Path.join(root, "state/operator-ssh")
    file = OperatorKey.private_key_file(directory)
    assert OperatorKey.public_key(directory) == {:ok, nil}

    assert {:ok, "ssh-ed25519 " <> _rest = public_key} = OperatorKey.ensure_public_key(directory)
    assert public_key =~ ~r/\Assh-ed25519 [A-Za-z0-9+\/]+=* symphony-operator\z/
    assert File.read!(file) =~ "OPENSSH PRIVATE KEY"
    assert mode(directory) == 0o700
    assert mode(file) == 0o600
    # Nothing else is left beside it.
    assert File.ls!(directory) == ["id_ed25519"]

    private_key = File.read!(file)
    File.chmod!(directory, 0o755)
    assert OperatorKey.ensure_public_key(directory) == {:ok, public_key}
    assert OperatorKey.public_key(directory) == {:ok, public_key}
    assert File.read!(file) == private_key
    assert mode(directory) == 0o700
  end

  test "two provisionings at once end with one key", %{tmp_dir: directory} do
    keys = 1..6 |> Task.async_stream(fn _ -> OperatorKey.ensure_public_key(directory) end, max_concurrency: 6) |> Enum.uniq()
    assert [{:ok, {:ok, _public_key}}] = keys
    assert File.ls!(directory) == ["id_ed25519"]
  end

  # The other provisioning put its key there while this one made its own: the program does both here, so the order
  # is not left to chance.
  test "a key another provisioning put there meanwhile is the key", %{tmp_dir: root} do
    directory = Path.join(root, "keys")
    program = Path.join(root, "ssh-keygen")
    key = OperatorKey.private_key_file(directory)

    File.write!(program, """
    #!/bin/sh
    /usr/bin/ssh-keygen "$@" || exit 1
    [ "$1" = -q ] && /usr/bin/ssh-keygen -q -t ed25519 -N "" -C symphony-operator -f '#{key}'
    exit 0
    """)

    File.chmod!(program, 0o755)
    assert {:ok, public_key} = OperatorKey.ensure_public_key(directory, ssh_keygen: program)
    assert String.trim(File.read!(key <> ".pub")) == public_key
    assert Enum.sort(File.ls!(directory)) == ["id_ed25519", "id_ed25519.pub"]
  end

  test "a key that can't be made or read says which command failed and what it said", %{tmp_dir: root} do
    assert {:error, {:operator_key_failed, why} = reason} = OperatorKey.ensure_public_key(Path.join(root, "a"), ssh_keygen: "/no/ssh-keygen")
    assert why =~ ~r{\A/no/ssh-keygen exited with status 12[67]: .*/no/ssh-keygen}
    assert Infrastructure.refusal_message(reason) == "Symphony has no usable SSH key for its host VMs: " <> why

    File.write!(Path.join(root, "file"), "")
    assert {:error, {:operator_key_failed, why}} = OperatorKey.ensure_public_key(Path.join(root, "file"))
    assert why =~ "could not make the folder #{root}/file: "

    broken = Path.join(root, "broken")
    File.mkdir_p!(broken)
    File.write!(Path.join(broken, "id_ed25519"), "not a key")
    File.chmod!(Path.join(broken, "id_ed25519"), 0o600)
    assert {:error, {:operator_key_failed, why}} = OperatorKey.public_key(broken)
    assert why =~ "/usr/bin/ssh-keygen exited with status 255: "
    refute why =~ "not a key"
  end
end
