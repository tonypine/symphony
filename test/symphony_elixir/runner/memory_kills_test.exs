defmodule SymphonyElixir.Runner.MemoryKillsTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.Runner.MemoryKills

  @moduletag :tmp_dir

  defp count!(cgroup, kills), do: File.write!(Path.join(cgroup, "memory.events"), "low 0\nmax 3\noom 1\noom_kill #{kills}\noom_group_kill 0\n")

  # A command that fails having had the system kill `kills` processes in all.
  defp failing(cgroup, kills) do
    fn ->
      count!(cgroup, kills)
      {:ok, {"Compiling 40 files\nKilled", 137}}
    end
  end

  # A host agent on a unix socket that answers one request with `body`.
  defp agent!(body) do
    socket = Path.join("/tmp", "run-memory-#{System.unique_integer([:positive])}.sock")
    {:ok, listener} = :gen_tcp.listen(0, [:binary, ifaddr: {:local, socket}, active: false])
    on_exit(fn -> File.rm(socket) end)

    spawn_link(fn ->
      {:ok, connection} = :gen_tcp.accept(listener)
      {:ok, "GET /run/memory " <> _head} = :gen_tcp.recv(connection, 0)
      :ok = :gen_tcp.send(connection, "HTTP/1.1 200 OK\r\nContent-Length: #{byte_size(body)}\r\n\r\n#{body}")
    end)

    socket
  end

  test "a failed command says a process of it was stopped for memory, and what the run may use", %{tmp_dir: cgroup} do
    count!(cgroup, 1)
    File.write!(Path.join(cgroup, "memory.max"), "3059744768\n")

    assert {:ok, {output, 137}} = MemoryKills.run(failing(cgroup, 2), cgroup: cgroup)
    assert output == "Compiling 40 files\nKilled\n\nThe system stopped a process of this command for memory: this run may use 2,918 MB.\n"
    assert MemoryKills.split(output) == {"Compiling 40 files\nKilled", "this run may use 2,918 MB"}
    assert output |> String.split("\n") |> Enum.filter(&MemoryKills.memory_line?/1) |> length() == 1

    for {body, memory} <- [
          {~s({"going_runs":1,"guaranteed_mb":2048}), "this host ran out of memory for its runs: this one, alone there, used 2,918 MB and is guaranteed 2,048 MB"},
          {~s({"going_runs":2,"guaranteed_mb":2048}), "this host ran out of memory for its runs: this one, with 2 tickets or GitHub jobs there, used 2,918 MB and is guaranteed 2,048 MB"},
          {~s({"going_runs":0,"guaranteed_mb":0}), "this run may use 2,918 MB"},
          {"not found", "this run may use 2,918 MB"}
        ] do
      count!(cgroup, 1)
      assert {:ok, {output, 137}} = MemoryKills.run(failing(cgroup, 2), cgroup: cgroup, agent_socket: agent!(body))
      assert {_printed, ^memory} = MemoryKills.split(output)
    end

    File.write!(Path.join(cgroup, "memory.max"), "max\n")
    assert {:ok, {output, 137}} = MemoryKills.run(failing(cgroup, 3), cgroup: cgroup)
    assert {_printed, "this run used all the memory it has"} = MemoryKills.split(output)
  end

  test "one that failed for another reason, passed, or ran where nothing is counted is answered as it ended", %{tmp_dir: cgroup} do
    assert MemoryKills.run(fn -> {:ok, {"no", 1}} end, cgroup: cgroup) == {:ok, {"no", 1}}
    count!(cgroup, 2)
    # A status of 137 alone proves nothing.
    assert {:ok, {"Compiling 40 files\nKilled" = output, 137}} = MemoryKills.run(failing(cgroup, 2), cgroup: cgroup)
    assert MemoryKills.split(output) == {output, nil}
    assert MemoryKills.run(fn -> {:ok, {"fine", 0}} end, cgroup: cgroup) == {:ok, {"fine", 0}}
    assert MemoryKills.run(fn -> {:timeout, "slow"} end, cgroup: cgroup) == {:timeout, "slow"}
    assert MemoryKills.run(fn -> {:error, :enoent} end) == {:error, :enoent}
  end
end
