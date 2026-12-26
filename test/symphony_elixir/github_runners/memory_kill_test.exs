defmodule SymphonyElixir.GitHubRunners.MemoryKillTest do
  # What an agent's report says the system killed of a job for memory, as it is kept and told. The rerun that follows is
  # in github_runners_test.exs.
  use ExUnit.Case, async: true

  alias SymphonyElixir.GitHubRunners.{JobFailures, MemoryKill}

  test "an agent that says none, or nothing that reads, says no kill" do
    for said <- [nil, "killed", %{}, %{"processes" => 0}, %{"processes" => "2"}], do: assert(MemoryKill.read(said) == nil)
    assert MemoryKill.read(%{"processes" => 2, "used_mb" => -1, "guaranteed_mb" => 2048, "more" => 1}) == %{"processes" => 2, "guaranteed_mb" => 2048}
  end

  test "it is said with the numbers that are known" do
    assert MemoryKill.describe(nil) == nil
    assert MemoryKill.describe(%{"processes" => 1}) == "The system killed a process of the job for memory."
    assert MemoryKill.describe(%{"processes" => 2, "used_mb" => 4096}) == "The system killed 2 processes of the job for memory: it was seen to use 4,096 MB."
  end

  test "a job short of both disk and memory failed for both" do
    disk = %{"name" => "docker", "full" => true, "peak" => nil}
    assert JobFailures.describe(%{disks: [disk], memory_kill: %{"processes" => 1}}) == "The job's Docker disk was full. The system killed a process of the job for memory."
    assert JobFailures.describe(%{disks: nil}) == nil
  end
end
