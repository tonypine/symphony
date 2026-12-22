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

  test "a failed command says the system killed a process of it for its memory", %{tmp_dir: cgroup} do
    count!(cgroup, 1)
    File.write!(Path.join(cgroup, "memory.max"), "4294967296\n")

    assert {:ok, {output, 137}} = MemoryKills.run(failing(cgroup, 2), cgroup)
    assert output == "Compiling 40 files\nKilled\n\nThe system killed a process of this command: the sandbox had used all of its 4096 MB of memory.\n"

    File.write!(Path.join(cgroup, "memory.max"), "max\n")
    assert {:ok, {output, 137}} = MemoryKills.run(failing(cgroup, 3), cgroup)
    assert output =~ "the sandbox had used all of its memory."
  end

  test "one that failed for another reason, passed, or ran where nothing is counted is answered as it ended", %{tmp_dir: cgroup} do
    assert MemoryKills.run(fn -> {:ok, {"no", 1}} end, cgroup) == {:ok, {"no", 1}}
    count!(cgroup, 2)
    assert {:ok, {"Compiling 40 files\nKilled", 137}} = MemoryKills.run(failing(cgroup, 2), cgroup)
    assert MemoryKills.run(fn -> {:ok, {"fine", 0}} end, cgroup) == {:ok, {"fine", 0}}
    assert MemoryKills.run(fn -> {:timeout, "slow"} end, cgroup) == {:timeout, "slow"}
    assert MemoryKills.run(fn -> {:error, :enoent} end) == {:error, :enoent}
  end
end
