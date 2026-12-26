defmodule SymphonyElixir.Infrastructure.VmLimitsTest do
  # How much work one VM takes at once (SymphonyElixir.Infrastructure.VmLimits), and a person's change of it.
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.{DirectorMoves, Infrastructure}
  alias SymphonyElixir.Infrastructure.{Entity, Host, Store, VmLimits}

  @eleven %{"memory_gb" => 11}

  describe "the limits of a new VM" do
    test "are its system's" do
      # A Mac VM takes tickets only: the Mac runs GitHub's macOS jobs in a job VM of their own.
      macos = VmLimits.default(:macos, %{"memory_gb" => 12})
      assert %VmLimits{places: 2, tickets: 2, github_jobs: 0, kept_for_github: 0, heavy_steps: 2} = macos
      assert VmLimits.check(macos, %{"memory_gb" => 12}, :macos) == :ok

      linux = VmLimits.default(:linux, @eleven)
      assert %VmLimits{places: 5, tickets: 4, github_jobs: 2, kept_for_github: 1} = linux
      assert %VmLimits{heavy_steps: 2, place_reserve_mb: 2048, place_max_mb: 4096} = linux
      assert VmLimits.check(linux, @eleven, :linux) == :ok
    end

    test "are fewer on a smaller VM, and fit it" do
      for memory_gb <- 1..12, host_kind <- [:linux, :macos], size = %{"memory_gb" => memory_gb} do
        assert VmLimits.check(VmLimits.default(host_kind, size), size, host_kind) == :ok
      end

      small = VmLimits.default(:linux, %{"memory_gb" => 4})
      assert %VmLimits{places: 1, tickets: 1, github_jobs: 1, kept_for_github: 0, heavy_steps: 1} = small
      assert %VmLimits{places: 0, tickets: 0, github_jobs: 0, heavy_steps: 0} = VmLimits.default(:linux, %{"memory_gb" => 2})
    end
  end

  test "limits that contradict each other or the VM's memory are refused, each in words" do
    limits = VmLimits.default(:linux, @eleven)

    for {changes, sentence} <- [
          {%{places: 6}, "6 at once and the memory left free take 13 GB, and the VM has 11."},
          {%{tickets: 6}, "Tickets can't be more than what runs at once."},
          {%{github_jobs: 6}, "GitHub jobs can't be more than what runs at once."},
          {%{kept_for_github: 3}, "Can't keep more for GitHub jobs than it takes."},
          {%{heavy_steps: 0}, "At least one build or test step must run at a time."},
          {%{place_reserve_mb: 0}, "Each ticket or job needs memory."},
          {%{place_max_mb: 1024}, "The most one may use while the VM's memory is not known can't be less than what is guaranteed to each."}
        ] do
      assert VmLimits.check(struct!(limits, changes), @eleven, :linux) == {:error, [sentence]}
    end

    assert VmLimits.check(%{limits | places: 6}, nil, :linux) == :ok
    assert VmLimits.check(%{limits | places: 0, tickets: 0, github_jobs: 0, kept_for_github: 0, heavy_steps: 0}, %{"memory_gb" => 4}, :linux) == :ok

    assert VmLimits.change(limits, %{"tickets" => 2}) == {:ok, %{limits | tickets: 2}}

    for field <- VmLimits.fields() do
      assert {:error, [sentence]} = VmLimits.change(limits, %{Atom.to_string(field) => -1})
      assert sentence =~ "must be a whole number."
    end
  end

  test "a Mac VM takes no GitHub job, beside tickets or alone; a Linux VM takes both" do
    both = VmLimits.default(:linux, @eleven)
    assert %VmLimits{tickets: 4, github_jobs: 2} = both
    assert VmLimits.check(both, @eleven, :linux) == :ok

    sentence = "A Mac VM takes no GitHub jobs: the Mac runs them in a job VM of their own."
    assert VmLimits.no_github_jobs_on_mac_vm() == sentence
    assert VmLimits.check(both, @eleven, :macos) == {:error, [sentence]}
    assert VmLimits.check(%{both | tickets: 0}, @eleven, :macos) == {:error, [sentence]}
    assert VmLimits.check(%{both | github_jobs: 0, kept_for_github: 0}, @eleven, :macos) == :ok
  end

  test "megabytes read as gigabytes" do
    assert Enum.map([0, 1024, 1843, 2048, 11_264], &VmLimits.gigabytes/1) == ["0", "1", "1.8", "2", "11"]
  end

  describe "a person's change" do
    setup do
      :ok = RunStore.clear()
      on_exit(fn -> RunStore.clear() end)
      :ok
    end

    defp host!(fields) do
      report = %{"ram_gb" => 10.8, "capacity" => %{"host_kind" => "linux", "slots_total" => 2, "slots_used" => 0}}
      host = Entity.new(Host, Map.merge(%{name: "linux-1", kind: "host", provider_account_id: "pac_owned", last_report: report}, fields), DateTime.utc_now())
      {:ok, :ok, []} = Store.write(fn -> {:ok, Store.insert(Host, host), []} end)
      host
    end

    @tag :tmp_dir
    test "holds at once, the limits it leaves out as the VM's agent said", %{tmp_dir: tmp_dir} do
      host = host!(%{})
      assert %VmLimits{places: 2, tickets: 2, github_jobs: 0, kept_for_github: 0, heavy_steps: 2, free_memory_floor_mb: 0} = VmLimits.of(host)
      assert VmLimits.read(host) == nil

      asked = %{"places" => 3, "github_jobs" => 1, "kept_for_github" => 1, "place_reserve_mb" => 2048}
      assert {:ok, changed} = DirectorMoves.change_host_limits(host.id, asked, audit_log: [dir: tmp_dir])
      assert %VmLimits{places: 3, tickets: 2, github_jobs: 1, kept_for_github: 1, place_reserve_mb: 2048, place_max_mb: 4096} = VmLimits.of(changed)
      assert changed.vm_limits == VmLimits.to_map(VmLimits.read(changed))

      host_id = host.id
      assert %{payload: %{host_id: ^host_id, places: 3, tickets: 2}} = Enum.find(Infrastructure.events(), &(&1.type == "infrastructure.host_limits_changed"))
      assert %{payload: %{action: "change_host_limits", host_id: ^host_id}} = Enum.find(Infrastructure.events(), &(&1.type == "person.action"))
    end

    test "that the host cannot take is refused" do
      assert {:error, {:unknown_host, "hst_none"}} = Infrastructure.change_host_limits("hst_none", %{"places" => 1})

      silent = host!(%{last_report: nil})
      assert {:error, :takes_no_runs} = Infrastructure.change_host_limits(silent.id, %{"places" => 1})
      assert Infrastructure.refusal_message(:takes_no_runs) == "This host takes no runs, or its agent has not said so yet."

      # What the VM was given stands before what its agent measures of it.
      small = host!(%{vm_size: %{"cpu_cores" => 4, "memory_gb" => 8, "disk_gb" => 100}})
      assert {:error, {:invalid_settings, ["3 at once and the memory left free take 12 GB, and the VM has 8."]}} = Infrastructure.change_host_limits(small.id, %{"places" => 3})
      assert {:error, {:invalid_settings, ["Tickets and GitHub jobs at once must be a whole number."]}} = Infrastructure.change_host_limits(small.id, %{"places" => "3"})
    end
  end
end
