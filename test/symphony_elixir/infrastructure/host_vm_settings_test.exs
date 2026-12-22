defmodule SymphonyElixir.Infrastructure.HostVmSettingsTest do
  # What a machine gives its host VM (SymphonyElixir.Infrastructure.HostVmSettings): its limits keep
  # 2 cores, 4 GB and 20 GB free on the machine, and the VM's disk only grows.
  use ExUnit.Case, async: true

  alias SymphonyElixir.Infrastructure.HostVmSettings

  @machine %{cpu_cores: 16, memory_gb: 32, disk_free_gb: 400, disk_gb: 100, least_disk_gb: nil}

  defp settings(cores, memory, disk), do: %HostVmSettings{cpu_cores: cores, memory_gb: memory, disk_gb: disk}

  test "limits keep 2 cores, 4 GB and 20 GB free; the disk starts from the one the VM has" do
    assert HostVmSettings.limits(@machine) == %{cpu_cores: 1..14//1, memory_gb: 4..28//1, disk_gb: 100..480//1}

    # A VM not made yet starts from 40 GB.
    assert %{disk_gb: 40..380//1} = HostVmSettings.limits(%{@machine | disk_gb: nil})
    assert %{disk_gb: 40..380//1} = HostVmSettings.limits(Map.delete(@machine, :disk_gb))

    assert HostVmSettings.limits_json(HostVmSettings.limits(@machine)) == %{
             "cpu_cores" => %{"min" => 1, "max" => 14},
             "memory_gb" => %{"min" => 4, "max" => 28},
             "disk_gb" => %{"min" => 100, "max" => 480}
           }
  end

  test "a smaller disk is refused; settings outside the limits name the range" do
    current = settings(4, 8, 100)
    assert HostVmSettings.validate(settings(8, 16, 200), current, @machine) == :ok
    assert HostVmSettings.validate(settings(8, 16, 99), current, @machine) == {:error, ["The disk can grow but not shrink."]}

    assert HostVmSettings.validate(settings(15, 2, 481), current, @machine) ==
             {:error, ["CPU cores must be from 1 to 14.", "Memory (GB) must be from 4 to 28.", "Disk (GB) must be from 100 to 480."]}

    # The first settings, before the VM is made.
    assert HostVmSettings.validate(settings(2, 4, 40), nil, %{@machine | disk_gb: nil}) == :ok
  end

  test "a machine too small for a VM says so" do
    small = %{cpu_cores: 2, memory_gb: 4, disk_free_gb: 30, disk_gb: nil}
    assert {:error, reasons} = HostVmSettings.validate(settings(1, 4, 40), nil, small)
    assert reasons == List.duplicate("This machine has too little room for the VM.", 3)
  end

  test "the suggestion is half the cores and memory and a 100 GB disk, within the limits" do
    assert HostVmSettings.suggest(%{@machine | disk_gb: nil}) == settings(8, 16, 100)
    assert HostVmSettings.suggest(%{@machine | disk_gb: 200}) == settings(8, 16, 200)
    assert HostVmSettings.suggest(%{cpu_cores: 4, memory_gb: 8, disk_free_gb: 60, disk_gb: nil}) == settings(2, 4, 40)
    # Nothing fits: the least cores and memory a VM takes; the validation refuses it.
    assert HostVmSettings.suggest(%{cpu_cores: 2, memory_gb: 4, disk_free_gb: 10, disk_gb: nil}) == settings(1, 4, 100)
  end

  test "settings read from string or atom keys, whole numbers only" do
    assert HostVmSettings.new(%{"cpu_cores" => 4, "memory_gb" => 8, "disk_gb" => 100}) == {:ok, settings(4, 8, 100)}
    assert HostVmSettings.new(%{cpu_cores: 4, memory_gb: 8, disk_gb: 100}) == {:ok, settings(4, 8, 100)}
    assert HostVmSettings.new(%{"cpu_cores" => "4", "memory_gb" => 0, "disk_gb" => 100}) == {:error, ["CPU cores must be a whole number.", "Memory (GB) must be a whole number."]}
    assert {:error, [_reason]} = HostVmSettings.new(nil)

    assert HostVmSettings.to_map(settings(4, 8, 100)) == %{"cpu_cores" => 4, "memory_gb" => 8, "disk_gb" => 100}
    assert HostVmSettings.read(%{"cpu_cores" => 4, "memory_gb" => 8, "disk_gb" => 100}) == settings(4, 8, 100)
    assert HostVmSettings.read(nil) == nil
  end

  test "a machine's facts come from its report and its VM's settings" do
    report = %{"vcpu" => 16, "ram_gb" => 31.8, "disk_free_gb" => 400}
    assert HostVmSettings.facts(%{last_report: report}, nil, nil, []) == %{cpu_cores: 16, memory_gb: 31, disk_free_gb: 400, disk_gb: nil, least_disk_gb: nil, siblings_memory_gb: 0}

    machine = %{last_report: %{"vcpu" => 16, "ram_gb" => 32, "disk_gb" => 500, "disk_used_gb" => 100}}
    size = %{"cpu_cores" => 4, "memory_gb" => 8, "disk_gb" => 100}
    assert HostVmSettings.facts(machine, size, nil, [size, nil]) == %{cpu_cores: 16, memory_gb: 32, disk_free_gb: 400, disk_gb: 100, least_disk_gb: nil, siblings_memory_gb: 8}

    assert HostVmSettings.facts(%{last_report: %{"vcpu" => 16, "ram_gb" => 32}}, nil, nil, []) == nil
    assert HostVmSettings.facts(%{last_report: nil}, nil, nil, []) == nil
  end

  # tart clones a Mac's VM from its image and only grows a disk: the disk never goes below the
  # image's, nor below the disk the VM reports, so a Reconfigure never asks for a smaller one.
  test "a Mac's VM disk starts from its image's and the disk the VM has" do
    report = %{"vcpu" => 12, "ram_gb" => 36, "disk_free_gb" => 400}
    facts = HostVmSettings.facts(%{last_report: report}, nil, %{"image_disk_gb" => 120, "state" => "Missing"}, [])
    assert facts.least_disk_gb == 120
    assert %{disk_gb: 120..380//1} = HostVmSettings.limits(facts)
    assert HostVmSettings.suggest(facts).disk_gb == 120
    assert HostVmSettings.validate(settings(2, 4, 100), nil, facts) == {:error, ["Disk (GB) must be from 120 to 380."]}

    # Made from the image with settings of 100 GB, the VM has 120: the settings cannot ask for less.
    size = %{"cpu_cores" => 4, "memory_gb" => 8, "disk_gb" => 100}
    facts = HostVmSettings.facts(%{last_report: report}, size, %{"image_disk_gb" => 120, "disk_gb" => 130}, [])
    assert facts.least_disk_gb == 130
    assert HostVmSettings.validate(settings(4, 8, 120), settings(4, 8, 100), facts) == {:error, ["Disk (GB) must be from 130 to 480."]}
    assert HostVmSettings.validate(settings(4, 8, 130), settings(4, 8, 100), facts) == :ok
    assert HostVmSettings.facts(%{last_report: report}, nil, %{"state" => "Missing"}, []).least_disk_gb == nil
  end
end
