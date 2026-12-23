defmodule SymphonyElixir.Infrastructure.JobVmSettingsTest do
  # What a Mac's job VM is made with (SymphonyElixir.Infrastructure.JobVmSettings), and a change of it.
  use ExUnit.Case, async: true

  alias SymphonyElixir.Infrastructure.JobVmSettings

  test "a Mac nobody set them on makes its job VM with 8 cores, 6 GB and one job at a time" do
    assert JobVmSettings.default() == %JobVmSettings{cpu: 8, memory_mb: 6144, slots: 1}
    assert JobVmSettings.of(%{kind: "machine"}) == JobVmSettings.default()
    assert JobVmSettings.of(%{kind: "machine", job_vm: nil}) == JobVmSettings.default()
    assert JobVmSettings.fields() == [:cpu, :memory_mb, :slots]
    assert JobVmSettings.most_slots() == 4
  end

  test "the ones set on a Mac are read from its row, and stored and sent with string keys" do
    stored = %{"cpu" => 4, "memory_mb" => 8192, "slots" => 2}
    assert JobVmSettings.of(%{job_vm: stored}) == %JobVmSettings{cpu: 4, memory_mb: 8192, slots: 2}
    assert JobVmSettings.to_map(JobVmSettings.of(%{job_vm: stored})) == stored
    assert JobVmSettings.to_map(JobVmSettings.default()) == %{"cpu" => 8, "memory_mb" => 6144, "slots" => 1}
  end

  test "a change takes the ones it names and keeps the rest" do
    assert JobVmSettings.change(JobVmSettings.default(), %{"slots" => 4}) == {:ok, %JobVmSettings{cpu: 8, memory_mb: 6144, slots: 4}}
    assert JobVmSettings.change(JobVmSettings.default(), %{"memory_mb" => 4096, "cpu" => 2}) == {:ok, %JobVmSettings{cpu: 2, memory_mb: 4096, slots: 1}}
    assert JobVmSettings.change(JobVmSettings.default(), %{"disk_gb" => 100}) == {:ok, JobVmSettings.default()}
  end

  test "a change that is no whole number above zero is refused, each in words" do
    for {field, words} <- [{"cpu", "Cores"}, {"memory_mb", "Memory"}, {"slots", "Jobs at once"}], value <- [0, -1, "2", 2.5] do
      assert JobVmSettings.change(JobVmSettings.default(), %{field => value}) == {:error, ["#{words} must be a whole number above zero."]}
    end

    assert JobVmSettings.change(JobVmSettings.default(), %{"cpu" => 0, "slots" => 0}) ==
             {:error, ["Cores must be a whole number above zero.", "Jobs at once must be a whole number above zero."]}
  end

  test "a job VM runs 4 jobs at once at most, with 4 GB of memory at least" do
    assert JobVmSettings.change(JobVmSettings.default(), %{"slots" => 5}) == {:error, ["A job VM runs 4 jobs at once at most."]}
    assert JobVmSettings.change(JobVmSettings.default(), %{"memory_mb" => 4095}) == {:error, ["A job VM needs 4 GB of memory at least."]}

    assert JobVmSettings.change(JobVmSettings.default(), %{"slots" => 5, "memory_mb" => 2048}) ==
             {:error, ["A job VM runs 4 jobs at once at most.", "A job VM needs 4 GB of memory at least."]}
  end
end
