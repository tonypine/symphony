defmodule SymphonyElixir.GitHubRunners.DisksTest do
  # What an agent's report says of a job's own disks, as it is kept and told. The rerun and the fix ticket that follow a
  # full one are in github_runners_test.exs and main_workflows_test.exs.
  use ExUnit.Case, async: true

  alias SymphonyElixir.GitHubRunners.Disks

  @gigabyte 1_073_741_824

  defp use_of(used_gb, size_gb, used_inodes \\ 5, inodes \\ 100),
    do: %{"used_bytes" => used_gb * @gigabyte, "size_bytes" => size_gb * @gigabyte, "used_inodes" => used_inodes, "inodes" => inodes}

  test "an agent from before the disks were measured says nothing of them, and what does not read is left out" do
    assert Disks.read(nil) == []
    assert Disks.read([%{"size_bytes" => 1}, "docker"]) == []

    assert [disk] = Disks.read([%{"name" => "docker", "size_bytes" => -1, "peak" => %{"used_bytes" => 1}, "end" => use_of(1, 2), "problem" => "x", "made_why" => 7, "more" => 1}])
    assert disk == %{"name" => "docker", "size_bytes" => nil, "reused" => false, "full" => false, "end" => use_of(1, 2), "problem" => "x"}
  end

  test "a full disk is said by what ran out, its bytes or its files" do
    full = fn name, peak -> %{"name" => name, "full" => true, "peak" => peak} end
    assert Disks.describe_full(nil) == nil
    assert Disks.describe_full([%{"name" => "docker", "full" => false, "peak" => use_of(17, 17)}]) == nil
    assert Disks.describe_full([full.("docker", use_of(17, 17))]) == "The job's Docker disk was full: 17.0 of 17.0 GB."
    assert Disks.describe_full([full.("docker", use_of(3, 17, 100, 100))]) == "The job's Docker disk was full: 100 of the 100 files it can hold."
    assert Disks.describe_full([full.("cache", use_of(4, 4, 0, 0)), full.("work", nil)]) == "The job's cache disk was full: 4.0 of 4.0 GB. The job's work disk was full."
  end

  test "the log has each disk's size, use and what is not known, and nothing for none" do
    assert Disks.format_log_fields(nil) == ""

    disk = %{"name" => "docker", "size_bytes" => 17 * @gigabyte, "reused" => false, "full" => false, "end" => use_of(3, 17), "made_why" => "none was kept"}

    assert Disks.format_log_fields([disk, %{"name" => "cache", "size_bytes" => nil, "reused" => true, "full" => false, "problem" => "no dumpe2fs"}]) ==
             ~s( docker_disk_size_gb=17.0 docker_disk_reused=false docker_disk_full=false docker_disk_end_gb=3.0 docker_disk_end_files=5 docker_disk_made_why="none was kept") <>
               ~s( cache_disk_reused=true cache_disk_full=false cache_disk_problem="no dumpe2fs")
  end
end
