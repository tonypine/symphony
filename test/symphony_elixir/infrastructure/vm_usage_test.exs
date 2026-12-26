defmodule SymphonyElixir.Infrastructure.VmUsageTest do
  # What each VM and machine used, from its host's report to what a person reads:
  # SymphonyElixir.Infrastructure.VmUsage with UsageMinute, UsageWorkItem, UsageHour, UsageWarning and UsageFiles.
  use SymphonyElixir.TestSupport

  import ExUnit.CaptureLog

  alias SymphonyElixir.{Infrastructure, Paths}
  alias SymphonyElixir.Infrastructure.{Entity, Host, Store, VmUsage}
  alias SymphonyElixir.Infrastructure.{UsageFiles, UsageHour, UsageMinute, UsageWarning, UsageWorkItem}
  alias SymphonyElixir.TicketEvents.Summary

  @nine ~U[2026-12-24 09:00:00Z]
  @job_vm %{"vm" => "symphony-job-web", "kind" => "job"}

  setup do
    :ok = RunStore.clear()
    on_exit(fn -> RunStore.clear() end)
    %{mac: host!("machine"), vm: host!("host")}
  end

  defp host!(kind) do
    host = Entity.new(Host, %{name: "example-#{kind}", kind: kind, provider_account_id: "pac_owned"}, @nine)
    {:ok, :ok, []} = Store.write(fn -> {:ok, Store.insert(Host, host), []} end)
    host
  end

  defp after_nine(minutes), do: DateTime.add(@nine, minutes, :minute)

  # The minute that began `at` minutes after nine, as an agent reports it at its end: `said` takes the place of what
  # it says.
  defp minute(at, said \\ %{}) do
    cores = Map.get(said, :cpu, 0.5)
    other = Map.get(said, :other, 0.1)

    Map.merge(
      %{
        "minute" => DateTime.to_iso8601(after_nine(at)),
        "seconds_ago" => 60,
        "cores" => 4,
        "memory_mb" => 8192,
        "work_ids" => Map.get(said, :work_ids, []),
        "whole" => [
          %{
            "second" => 0,
            "cpu_cores" => cores,
            "memory_mb" => Map.get(said, :memory, 3000),
            "swap_mb" => 0,
            "swapped_out_mb" => Map.get(said, :swapped, 0),
            "disk_free_gb" => 40.5
          },
          %{
            "second" => 1,
            "cpu_cores" => cores,
            "memory_mb" => 1000,
            "swap_mb" => 10,
            "swapped_out_mb" => 0,
            "disk_free_gb" => 40
          }
        ],
        "processes" => [
          %{
            "second" => 5,
            "work" => %{"cpu_cores" => Map.get(said, :work, 0), "memory_mb" => 100},
            "serving" => %{"cpu_cores" => 0.1, "memory_mb" => 50},
            "other" => %{"cpu_cores" => other, "memory_mb" => 60},
            "other_most" => [
              %{"name" => "mds_stores", "cpu_cores" => other, "memory_mb" => 40},
              %{"name" => "logd", "cpu_cores" => 0, "memory_mb" => 20}
            ]
          }
        ]
      },
      for({key, value} when is_binary(key) <- said, into: %{}, do: {key, value})
    )
  end

  # Each minute reported at its end.
  defp told!(host, minutes, said \\ %{}),
    do:
      Enum.each(minutes, fn at ->
        :ok = VmUsage.after_report(host, UsageMinute.read_report([minute(at, said)]), [], after_nine(at + 1))
      end)

  defp page!(host, vm, hours, now) do
    {:ok, page} = VmUsage.page(host.id, vm, hours, now)
    page
  end

  defp warnings(host), do: for(warning <- VmUsage.warnings(host.id), do: warning.warning)
  defp events, do: Enum.filter(Infrastructure.events(), &(&1.type == "infrastructure.usage_warning"))

  describe "a report's minutes" do
    test "are read, what does not read left out" do
      good = Map.merge(minute(1), @job_vm)

      said = [
        good,
        minute(0),
        Map.put(good, "vm", "../etc"),
        Map.put(good, "kind", "desktop"),
        Map.delete(good, "kind"),
        Map.put(good, "minute", "nine"),
        Map.put(good, "minute", 9),
        Map.put(good, "seconds_ago", -1),
        "no minute"
      ]

      assert [%{"vm" => nil, "kind" => nil}, %{"vm" => "symphony-job-web", "kind" => "job"}] =
               UsageMinute.read_report(said)

      assert UsageMinute.read_report(nil) == []

      odd = %{
        "whole" => [%{"second" => 1, "cpu_cores" => "full", "memory_mb" => -1}, "x"],
        "processes" => [%{"second" => 5, "other_most" => "none"}, 3],
        "work_ids" => ["run-1", 7]
      }

      assert [%{"whole" => [%{"second" => 1}], "processes" => [processes], "work_ids" => ["run-1"]} = read] =
               UsageMinute.read_report([Map.merge(good, odd)])

      assert processes["work"] == %{"cpu_cores" => 0, "memory_mb" => 0} and processes["other_most"] == []
      # Of what was not read, the line says nothing.
      assert UsageMinute.line(%{read | "processes" => []}, @nine) == %{
               "at" => "2026-12-24T09:00:00Z",
               "minutes" => 1,
               "work_ids" => ["run-1"]
             }
    end

    test "are dated by the agent's clock, or by how far it is behind Symphony's when it is wrong" do
      [read] = UsageMinute.read_report([minute(0)])
      # The minute is said 60 seconds after it began: a report 95 seconds after nine is 35 seconds apart.
      assert UsageMinute.clock_offset([read], DateTime.add(@nine, 95), 0) == 0
      assert UsageMinute.clock_offset([], @nine, 180) == 180
      assert UsageMinute.clock_offset([read], ~U[2026-12-24 15:31:10Z], 0) == 23_400
      assert UsageMinute.began(read, 23_400) == ~U[2026-12-24 15:30:00Z]
      # A clock two and a half minutes behind is not rounded one way in a report and the other way in the next.
      assert UsageMinute.clock_offset([read], DateTime.add(@nine, 60 + 151), 0) == 180
      assert UsageMinute.clock_offset([read], DateTime.add(@nine, 60 + 149), 180) == 180
      # Set right again, it is the agent's own.
      assert UsageMinute.clock_offset([read], DateTime.add(@nine, 62), 180) == 0
    end

    test "of a host whose clock is wrong are dated by one offset, kept on the host", %{vm: vm} do
      for {at, behind} <- [{0, 151}, {1, 149}] do
        host = Store.read(fn -> Store.get(Host, vm.id) end)
        came = DateTime.add(after_nine(at + 1), behind)
        :ok = VmUsage.after_report(host, UsageMinute.read_report([minute(at)]), [], came)
      end

      assert %{usage_clock_offset: 180} = Store.read(fn -> Store.get(Host, vm.id) end)

      assert [%{"at" => "2026-12-24T09:03:00Z"}, %{"at" => "2026-12-24T09:04:00Z"}] =
               page!(vm, nil, 1, after_nine(6)).points
    end

    test "hold no figure a guest made up, and come oldest first", %{vm: vm} do
      wild = update_in(minute(0)["whole"], fn whole -> Enum.map(whole, &Map.put(&1, "cpu_cores", 1.0e308)) end)
      [read] = UsageMinute.read_report([wild])
      refute Enum.any?(read["whole"], &Map.has_key?(&1, "cpu_cores"))
      assert UsageMinute.read_report([Map.put(minute(0), "seconds_ago", 10 ** 30)]) == []
      assert UsageMinute.read_report([Map.put(minute(0), "cores", 5000)]) == []
      :ok = VmUsage.after_report(vm, [read], [], after_nine(1))
      assert [_line] = page!(vm, nil, 1, after_nine(1)).points

      [january, february] = for at <- ~w(2027-01-31T23:59:00Z 2027-02-01T00:00:00Z), do: Map.put(minute(0), "minute", at)

      assert [%{"minute" => ~U[2027-01-31 23:59:00Z]}, %{"minute" => ~U[2027-02-01 00:00:00Z]}] =
               UsageMinute.read_report([february, january])
    end

    test "that can't be kept are logged, and the report is taken" do
      gone = %{id: "hst_gone", kind: "host"}
      late = UsageMinute.read_report([minute(0)])
      log = capture_log(fn -> assert VmUsage.after_report(gone, late, [], after_nine(30)) == :ok end)
      assert log =~ "vm_usage.not_kept host_id=hst_gone what=minutes count=1 reason="
    end

    test "make a line each: the average and the highest, whose use it was, and the others by name" do
      [read] = UsageMinute.read_report([minute(0, %{cpu: 2, other: 1.5, work_ids: ["run-1"], swapped: 3})])
      line = UsageMinute.line(read, @nine)
      assert line["memory_mb"] == %{"average" => 2000.0, "highest" => 3000}
      assert %{"swap_mb" => 10, "swapped_out_mb" => 3.0, "disk_free_gb" => 40} = line
      assert line["other"]["cpu_cores"] == %{"average" => 1.5, "highest" => 1.5}

      assert [%{"name" => "mds_stores", "cpu_cores" => 1.5, "memory_mb" => 40}, %{"name" => "logd"}] =
               line["other_most"]

      # A line of two minutes, one of which nothing of the processes is known.
      [idle] = UsageMinute.read_report([minute(1, %{"processes" => [], "whole" => []})])
      both = UsageMinute.merge([line, UsageMinute.line(idle, after_nine(1))])

      assert %{
               "minutes" => 2,
               "at" => "2026-12-24T09:00:00Z",
               "cpu_cores" => %{"average" => 2.0},
               "other" => %{"cpu_cores" => %{"average" => 1.5}}
             } = both

      assert UsageMinute.merge([UsageMinute.line(idle, @nine), UsageMinute.line(idle, after_nine(1))]) == %{
               "at" => "2026-12-24T09:00:00Z",
               "minutes" => 2,
               "work_ids" => []
             }

      assert UsageMinute.highest([UsageMinute.line(idle, @nine)], "cpu_cores") == nil
    end
  end

  describe "each run and GitHub job at work" do
    @run "01MAQA1E60728N4PVK0SDNG4JH-1798286654136119-114506"

    defp item(id, cpu_cores, memory_mb) do
      kind = if String.starts_with?(id, "rnr_"), do: "github_job", else: "run"
      %{"id" => id, "kind" => kind, "cpu_cores" => cpu_cores, "memory_mb" => memory_mb}
    end

    # The processes of a minute, a reading of items each five seconds.
    defp readings(readings) do
      processes =
        for {items, index} <- Enum.with_index(readings) do
          use = for key <- ~w(cpu_cores memory_mb), into: %{}, do: {key, items |> Enum.map(& &1[key]) |> Enum.sum()}
          idle = %{"cpu_cores" => 0, "memory_mb" => 0}
          %{"second" => index * 5, "work" => use, "serving" => idle, "other" => idle, "other_most" => [], "work_items" => items}
        end

      %{"processes" => processes}
    end

    test "has its own average and highest in the readings it was in, which add up to the work" do
      both_at_work = [[item(@run, 2, 900), item("rnr_1", 4, 3000)], [item(@run, 1, 700), item("rnr_1", 2, 2000)]]
      ends = readings(both_at_work ++ [[item(@run, 3, 1100)], []])
      [read] = UsageMinute.read_report([minute(0, ends)])
      line = UsageMinute.line(read, @nine)

      assert line["work_items"] == [
               %{
                 "id" => @run,
                 "kind" => "run",
                 "readings" => 3,
                 "cpu_cores" => %{"average" => 2.0, "highest" => 3},
                 "memory_mb" => %{"average" => 900.0, "highest" => 1100}
               },
               %{
                 "id" => "rnr_1",
                 "kind" => "github_job",
                 "readings" => 2,
                 "cpu_cores" => %{"average" => 3.0, "highest" => 4},
                 "memory_mb" => %{"average" => 2500.0, "highest" => 3000}
               }
             ]

      assert line["most_at_once"] == %{"runs" => 1, "github_jobs" => 1}
      # Of the minute's four readings.
      assert line["work"]["memory_mb"]["average"] == Enum.sum(for one <- line["work_items"], do: one["memory_mb"]["average"] * one["readings"]) / 4

      # The next minute has the run in one reading more: it counts by its readings.
      [next] = UsageMinute.read_report([minute(1, readings([[item(@run, 6, 500)]]))])
      both = UsageMinute.merge([line, UsageMinute.line(next, after_nine(1))])

      assert %{"readings" => 4, "cpu_cores" => %{"average" => 3.0, "highest" => 6}, "memory_mb" => %{"average" => 800.0, "highest" => 1100}} =
               hd(both["work_items"])

      assert [_run, %{"id" => "rnr_1", "readings" => 2}] = both["work_items"]
      assert both["most_at_once"] == %{"runs" => 1, "github_jobs" => 1}
    end

    test "is left out when it does not read, and is not none when the agent tells none apart" do
      good = item("run-1", 1, 100)
      odd = [good, %{good | "kind" => "site"}, %{good | "id" => 7}, %{good | "cpu_cores" => -1}, %{good | "memory_mb" => "much"}, Map.delete(good, "memory_mb"), "x"]
      assert UsageWorkItem.read(odd) == [good]
      assert UsageWorkItem.read([]) == []
      assert UsageWorkItem.read(nil) == nil

      [old, idle] = UsageMinute.read_report([minute(0, %{work_ids: ["run-1"]}), minute(1, readings([[]]))])
      refute is_map_key(UsageMinute.line(old, @nine), "work_items")
      assert %{"work_items" => [], "most_at_once" => %{"runs" => 0, "github_jobs" => 0}} = UsageMinute.line(idle, after_nine(1))
    end

    test "is in each point and its minute's file, a run with its ticket and kind, also in the minutes said once it finished", %{vm: vm} do
      ticket = %{repo_key: "web", issue_id: "issue-1", identifier: "SY-1"}
      :ok = RunStore.put_run_spec(@run, %{run_id: @run, host_id: vm.id, kind: "ci_fix", ticket: ticket})
      :ok = RunStore.put_run_spec("run-bare", %{run_id: "run-bare", ticket: %{repo_key: "web"}})
      said = readings([[item(@run, 2, 900), item("rnr_1", 4, 3000), item("run-bare", 0, 1)]])
      told!(vm, [0], said)
      :ok = RunStore.delete_run_spec(@run)
      told!(vm, [1], said)

      page = page!(vm, nil, 1, after_nine(2))

      for point <- page.points do
        assert [%{"id" => @run, "repo_key" => "web", "issue_identifier" => "SY-1", "run_kind" => "ci_fix"}, github_job, _bare] = point["work_items"]
        refute is_map_key(github_job, "run_kind")
      end

      assert %{"repo_key" => "web"} = bare = page.points |> hd() |> Map.fetch!("work_items") |> List.last()
      refute is_map_key(bare, "run_kind")
      assert {lines, 0} = System.cmd("gunzip", ["-c", Path.join(page.readings_folder, "2026-12-24.jsonl.gz")])
      assert %{"processes" => [%{"work_items" => [_run, _job, _bare]}]} = lines |> String.split("\n") |> hd() |> Jason.decode!()

      # A point of several minutes has each item once.
      assert [%{"minutes" => 2, "work_items" => [%{"readings" => 2, "run_kind" => "ci_fix"}, _job, _bare]}] = page!(vm, nil, 24, after_nine(2)).points
    end

    test "is summed up by its kind, and what the VM used by how many went at once", %{vm: vm} do
      # Twenty jobs, one a minute, holding 100 to 2000 MB at most; two runs beside the last two of them; then nothing.
      for at <- 0..19 do
        runs = if at < 18, do: [], else: [item("run-1", 1, 500 + at), item("run-2", 2, 900)]
        job = "rnr_#{at}"
        said = Map.merge(readings([[item(job, 4, 50) | runs], [item(job, 2, 100 * (at + 1))]]), %{memory: 3000 + at, cpu: 3})
        told!(vm, [at], said)
      end

      told!(vm, [20], Map.merge(readings([[]]), %{memory: 1500, cpu: 0.2}))
      # An agent from before them says who was at work and no more.
      told!(vm, [21], %{work_ids: ["run-9"], memory: 8000})

      assert %{
               minutes: 21,
               runs: %{
                 count: 2,
                 peak_memory_mb: %{median: 519, percentile_95: 900, highest: 900},
                 average_cpu_cores: %{median: 1.0, percentile_95: 2.0, highest: 2.0}
               },
               github_jobs: %{
                 count: 20,
                 peak_memory_mb: %{median: 1000, percentile_95: 1900, highest: 2000},
                 average_cpu_cores: %{median: 3.0, percentile_95: 3.0, highest: 3.0}
               },
               at_once: [idle, job_alone, with_runs]
             } = page!(vm, nil, 1, after_nine(22)).work_summary

      assert idle == %{
               runs: 0,
               github_jobs: 0,
               minutes: 1,
               cpu_cores: %{"average" => 0.2, "highest" => 0.2},
               memory_mb: %{"average" => 1250.0, "highest" => 1500}
             }

      assert %{runs: 0, github_jobs: 1, minutes: 18, memory_mb: %{"highest" => 3017}} = job_alone
      assert %{runs: 2, github_jobs: 1, minutes: 2, memory_mb: %{"highest" => 3019}} = with_runs
    end

    test "is no summary of the hours the store the build before kept, whose lines stay as they were", %{vm: vm} do
      # A row as that build wrote it: lines with no items.
      line = %{
        "at" => "2026-12-24T09:00:00Z",
        "minutes" => 1,
        "work_ids" => ["run-1", "rnr_1"],
        "cpu_cores" => %{"average" => 1.0, "highest" => 2},
        "memory_mb" => %{"average" => 900.0, "highest" => 1000},
        "work" => %{"cpu_cores" => %{"average" => 1.0, "highest" => 1}, "memory_mb" => %{"average" => 500.0, "highest" => 600}},
        "serving" => %{"cpu_cores" => nil, "memory_mb" => nil},
        "other" => %{"cpu_cores" => nil, "memory_mb" => nil},
        "other_most" => []
      }

      row = %{id: "ush/#{vm.id}//2026-12-24T09", host_id: vm.id, vm: nil, kind: nil, hour: "2026-12-24T09", cores: 4, memory_mb: 8192}
      row = Map.merge(row, %{figures: %{"worked" => 1, "swapped" => 0, "full" => 0, "highest" => %{}}, lines: :erlang.term_to_binary([line], [:compressed])})
      {:ok, :ok, []} = Store.write(fn -> {:ok, Store.insert(UsageHour, Entity.new(UsageHour, row, @nine)), []} end)

      none = %{count: 0, peak_memory_mb: nil, average_cpu_cores: nil}
      page = page!(vm, nil, 1, after_nine(1))
      assert page.points == [line]
      assert page.work_summary == %{minutes: 0, runs: none, github_jobs: none, at_once: []}

      # The hour goes on in the same row.
      told!(vm, [1], readings([[item("run-1", 1, 700)]]))
      page = page!(vm, nil, 1, after_nine(2))
      assert [^line, %{"work_items" => [_run]}] = page.points
      assert %{minutes: 1, runs: %{count: 1}} = page.work_summary
      assert [%{"minutes" => 2, "work_ids" => ["run-1", "rnr_1"], "work_items" => [%{"readings" => 1}]}] = page!(vm, nil, 24, after_nine(2)).points
    end
  end

  describe "the history" do
    test "keeps a minute once, in the store for 30 days and its readings in a file for 7", %{vm: vm} do
      told!(vm, [0, 0, 1], %{work_ids: ["run-1"]})
      page = page!(vm, nil, 1, after_nine(3))

      assert [%{"at" => "2026-12-24T09:00:00Z", "work_ids" => ["run-1"]}, %{"at" => "2026-12-24T09:01:00Z"}] =
               page.points

      assert %{cores: 4, memory_mb: 8192, kind: nil, point_minutes: 1, advice: nil, vms: []} = page

      assert page.highest == %{
               cpu_cores: %{"at" => "2026-12-24T09:00:00Z", "value" => 0.5},
               memory_mb: %{"at" => "2026-12-24T09:00:00Z", "value" => 3000}
             }

      file = Path.join(page.readings_folder, "2026-12-24.jsonl.gz")
      assert {lines, 0} = System.cmd("gunzip", ["-c", file])
      assert [first, _second] = lines |> String.split("\n", trim: true) |> Enum.map(&Jason.decode!/1)

      assert %{
               "at" => "2026-12-24T09:00:00Z",
               "work_ids" => ["run-1"],
               "whole" => [%{"second" => 0}, %{"second" => 1}],
               "processes" => [_five]
             } = first

      # Six days on it is still there; a week on it is not, nor the folder of a VM that went.
      old_vm = UsageFiles.folder(vm.id, "symphony-ticket-old")
      File.mkdir_p!(Path.join(old_vm, "diagnostics"))
      told!(vm, [6 * 1440])
      assert File.exists?(file)
      refute File.exists?(old_vm)
      told!(vm, [7 * 1440])
      refute File.exists?(file)
      assert length(page!(vm, nil, 24 * 8, after_nine(7 * 1440 + 1)).points) == 3

      told!(vm, [31 * 1440])

      assert [%{hour: "2026-12-30T09"}, %{hour: "2026-12-31T09"}, %{hour: "2027-01-24T09"}] =
               Store.read(fn -> Store.where(UsageHour, :host_id, vm.id) end) |> Enum.sort_by(& &1.hour)
    end

    test "a file that can't be written is logged, and the line is kept", %{vm: vm} do
      File.mkdir_p!(Paths.usage_dir())
      File.write!(Path.join(Paths.usage_dir(), vm.id), "in the way")
      log = capture_log(fn -> told!(vm, [0]) end)
      assert log =~ "vm_usage.not_kept host_id=#{vm.id} vm=itself what=readings reason="
      assert [_line] = page!(vm, nil, 1, after_nine(1)).points
    end

    test "an old file that can't be removed is logged", %{vm: vm} do
      told!(vm, [0])
      in_the_way = Path.join([page!(vm, nil, 1, after_nine(1)).readings_folder, "2026-12-01.jsonl.gz", "kept"])
      File.mkdir_p!(in_the_way)
      assert capture_log(fn -> told!(vm, [1440]) end) =~ "vm_usage.old_file_not_removed path="
      assert File.exists?(in_the_way)
    end

    test "of a Mac holds its own and each of its VMs'", %{mac: mac} do
      told!(mac, [0], %{cpu: 3})
      told!(mac, [0, 1], @job_vm)
      told!(mac, [5], %{"vm" => "symphony-ticket-web-1", "kind" => "ticket"})
      page = page!(mac, "symphony-job-web", 24, after_nine(6))

      assert %{
               vm: "symphony-job-web",
               kind: "job",
               point_minutes: 10,
               points: [%{"minutes" => 2}],
               other_most: [%{"name" => "mds_stores"}, %{"name" => "logd"}]
             } = page

      assert page.vms == [
               %{name: "symphony-ticket-web-1", kind: "ticket", last_at: "2026-12-24T09:05:00Z"},
               %{name: "symphony-job-web", kind: "job", last_at: "2026-12-24T09:01:00Z"}
             ]

      assert %{points: [], cores: nil, readings_folder: nil, other_most: [], highest: %{cpu_cores: nil}} =
               page!(mac, "symphony-job-none", 720, after_nine(6))

      assert VmUsage.page("hst_none", nil, 1, @nine) == {:error, {:unknown_host, "hst_none"}}
    end

    test "of the last day is on the host, of the VMs it has now", %{mac: mac} do
      told!(mac, [0, 20], %{cpu: 3})
      told!(mac, [20], @job_vm)
      told!(mac, [20], %{"vm" => "symphony-ticket-gone", "kind" => "ticket"})

      now = %{
        mac
        | last_report: %{"macos_vms" => [%{"name" => "symphony-job-web"}, %{"name" => "symphony-ticket-new"}]}
      }

      assert [%{vm: nil, cores: 4, memory_mb: 8192, cpu: cpu, memory: memory}, %{vm: "symphony-job-web"}] =
               VmUsage.last_day(now, after_nine(22))

      assert %{
               now: 3.0,
               highest: 3,
               highest_at: "2026-12-24T09:00:00Z",
               points: [%{at: "2026-12-24T09:00:00Z", value: 3}, %{at: "2026-12-24T09:20:00Z"}]
             } = cpu

      assert %{now: 2000.0, highest: 3000} = memory
      # What it uses now is not known of an old line.
      assert [%{cpu: %{now: nil}} | _vms] = VmUsage.last_day(now, after_nine(60))
      assert VmUsage.last_day(mac, after_nine(2 * 1440)) == []
    end
  end

  describe "a warning" do
    test "of what is beside the work names the process, and ends once it stopped", %{mac: mac} do
      busy = Map.merge(@job_vm, %{cpu: 3, other: 1.4, work_ids: ["rnr_1"]})
      told!(mac, 0..3, busy)
      # A minute under a core begins it again.
      told!(mac, [4], Map.merge(@job_vm, %{other: 0.2}))
      told!(mac, 5..8, busy)
      assert warnings(mac) == []
      told!(mac, 9..12, busy)

      assert [
               %{
                 warning: "other_busy",
                 vm: "symphony-job-web",
                 process: "mds_stores",
                 value: 1.4,
                 since: "2026-12-24T09:05:00Z",
                 until: nil,
                 sentence: sentence
               }
             ] = VmUsage.warnings(mac.id)

      assert sentence == "1.4 cores used beside the work, most by mds_stores"
      assert [event] = events()
      assert Summary.render(event) == %{title: "VM warning", detail: sentence <> " · symphony-job-web"}

      told!(mac, 13..16, Map.merge(@job_vm, %{work_ids: ["rnr_1"]}))
      assert warnings(mac) == ["other_busy"]
      told!(mac, [17], Map.merge(@job_vm, %{work_ids: ["rnr_1"]}))
      assert warnings(mac) == []
      assert [%{payload: %{until: "2026-12-24T09:13:00Z"}} = over] = events() -- [event]
      assert %{title: "VM warning over"} = Summary.render(over)
      assert [%{until: "2026-12-24T09:13:00Z"}] = page!(mac, "symphony-job-web", 1, after_nine(18)).warnings
    end

    test "comes of a full processor, of swapping and of a VM that works for no one", %{vm: vm} do
      told!(vm, 0..8, %{cpu: 3.9, work: 3.5, swapped: 20})
      assert warnings(vm) == ["swapping"]
      told!(vm, [9], %{cpu: 3.9, work: 3.5, swapped: 20})
      assert warnings(vm) == ["swapping", "cpu_full"]
      # The site it serves is work; with neither it nor a run, what the VM uses is for no one.
      told!(vm, 10..14, %{cpu: 1.2})
      assert "busy_without_work" in warnings(vm)
      sentences = for warning <- page!(vm, nil, 1, after_nine(15)).warnings, do: warning.sentence

      assert Enum.sort(sentences) == [
               "1.2 cores used with no work running, most by mds_stores",
               "Out of memory: it writes to its swap",
               "Processor full for 10 minutes or more"
             ]

      assert Enum.sort(UsageWarning.names()) ==
               Enum.sort(Enum.uniq(for %{payload: payload} <- events(), do: payload.warning) ++ ["other_busy"])

      # Processes that were read with none to name: the warning names none.
      told!(vm, [90])
      idle = %{"cpu_cores" => 0, "memory_mb" => 0}
      unnamed = %{"second" => 5, "work" => idle, "serving" => idle, "other" => %{"cpu_cores" => 2, "memory_mb" => 60}}
      told!(vm, 100..104, %{"processes" => [unnamed], cpu: 2})

      assert %{sentence: "2.0 cores used with no work running", process: nil} =
               vm.id |> VmUsage.warnings() |> Enum.filter(&(&1.warning == "busy_without_work")) |> List.last()
    end

    test "of use with no work needs the processes read: a site that serves is work no id says", %{vm: vm} do
      told!(vm, 0..4, %{"processes" => [], cpu: 2})
      assert warnings(vm) == []
      # A few pages a system writes to its swap by itself are no swapping.
      refute UsageMinute.swapping?(%{"swapped_out_mb" => 15})
      assert UsageMinute.swapping?(%{"swapped_out_mb" => 16})
    end

    test "ends when its host is silent, and goes with a host that is deleted", %{vm: vm} do
      {:ok, _host} =
        Store.write(fn -> with {:ok, host} <- Store.update(Host, vm.id, %{last_reported_at: DateTime.to_iso8601(@nine)}, @nine), do: {:ok, host, []} end) |> then(fn {:ok, host, []} -> {:ok, host} end)

      told!(vm, 0..4, %{cpu: 1.2})
      assert warnings(vm) == ["busy_without_work"]
      :ok = Infrastructure.record_silent_hosts(after_nine(600))
      assert warnings(vm) == []
      assert [%{payload: %{until: "2026-12-24T09:05:00Z"}}] = Enum.filter(events(), & &1.payload[:until])
      assert [_ended] = Store.read(fn -> Store.all(UsageWarning) end)
      {:ok, :ok, []} = Store.write(fn -> {:ok, VmUsage.host_deleted(vm.id), []} end)
      assert Store.read(fn -> Store.all(UsageWarning) end) == []
    end

    test "is of no physical machine: a person works on it", %{mac: mac} do
      told!(mac, 0..12, %{cpu: 4, other: 3, swapped: 5})
      assert VmUsage.warnings(mac.id) == []
      assert length(page!(mac, nil, 1, after_nine(13)).points) == 13
    end

    test "ends with its VM, and not while a report still tells what an outage held back", %{mac: mac} do
      told!(mac, 0..4, Map.merge(@job_vm, %{other: 2}))
      assert ["other_busy", "busy_without_work"] -- warnings(mac) == ["busy_without_work"]
      late = UsageMinute.read_report([minute(5, Map.put(@job_vm, :other, 2)) |> Map.put("seconds_ago", 1500)])
      :ok = VmUsage.after_report(mac, late, [], after_nine(30))
      assert warnings(mac) == ["other_busy"]
      :ok = VmUsage.after_report(mac, [], [], after_nine(31))
      assert warnings(mac) == []
      assert [%{until: "2026-12-24T09:06:00Z"}] = page!(mac, "symphony-job-web", 1, after_nine(31)).warnings
      # Those that ended go with the lines of their time.
      told!(mac, (40 * 1440)..(40 * 1440 + 4), Map.merge(@job_vm, %{other: 2}))
      assert [%{until: nil}] = Store.read(fn -> Store.where(UsageWarning, :host_id, mac.id) end)
    end

    test "that nothing says the end of ends where it began", %{vm: vm} do
      row =
        Entity.new(
          UsageWarning,
          %{host_id: vm.id, warning: "swapping", value: 1, since: "2026-12-24T09:00:00Z"},
          @nine
        )

      {:ok, :ok, []} = Store.write(fn -> {:ok, Store.insert(UsageWarning, row), []} end)
      :ok = VmUsage.after_report(vm, [], [], after_nine(20))
      assert [%{until: "2026-12-24T09:01:00Z"}] = Store.read(fn -> Store.all(UsageWarning) end)

      assert {UsageWarning.prefix(), UsageHour.prefix(), UsageWarning.append_only?(), UsageHour.append_only?()} ==
               {"usw", "ush", false, false}
    end
  end

  describe "what a VM's size should be" do
    # `hours` of minutes with work from `from` hours after nine, straight into the store.
    defp worked!(host, hours, said) do
      {:ok, :kept, []} =
        Store.write(fn ->
          for hour <- hours, [read] = UsageMinute.read_report([minute(hour * 60, said)]), at <- 0..59 do
            began = after_nine(hour * 60 + at)
            true = UsageHour.keep(host.id, read, UsageMinute.line(read, began), began)
          end

          {:ok, :kept, []}
        end)
    end

    test "is said once enough work was seen, by the highest of the size it has now", %{mac: mac} do
      job = Map.merge(@job_vm, %{work_ids: ["rnr_1"], cpu: 1.5, memory: 3000})
      # Before it was given what it has now, it swapped: that says nothing of the size it has.
      worked!(mac, 0..5, Map.merge(job, %{"memory_mb" => 4096, swapped: 90}))
      worked!(mac, 6..9, job)
      assert page!(mac, "symphony-job-web", 1, after_nine(600)).advice == nil

      # Another job VM of the Mac has the same size, and counts.
      worked!(mac, 10..10, %{job | "vm" => "symphony-job-api"})
      advice = page!(mac, "symphony-job-web", 1, after_nine(660)).advice

      assert %{
               cores: 4,
               suggested_cores: 3,
               memory_mb: 8192,
               suggested_memory_mb: 4096,
               minutes_with_work: 300,
               minutes_swapped: 0,
               minutes_full: 0
             } = advice

      assert advice.highest.memory_mb["value"] == 3000

      # Swapped in five minutes of 305 with work: too few to say it needs more.
      told!(mac, 660..664, Map.merge(job, %{swapped: 20}))

      assert %{minutes_swapped: 5, suggested_memory_mb: 4096} =
               page!(mac, "symphony-job-web", 1, after_nine(666)).advice

      worked!(mac, 12..13, Map.merge(job, %{cpu: 4, swapped: 20}))

      assert %{suggested_cores: 6, suggested_memory_mb: 12_288} =
               page!(mac, "symphony-job-web", 1, after_nine(840)).advice
    end

    test "is what it has when nothing was read of it", %{vm: vm} do
      worked!(vm, 0..5, %{"whole" => [], work: 2})

      assert %{suggested_cores: 4, suggested_memory_mb: 8192, highest: %{cpu_cores: nil}} =
               page!(vm, nil, 1, after_nine(360)).advice
    end
  end

  describe "a job VM's diagnostics" do
    @diagnostic %{
      "vm" => "symphony-job-web",
      "name" => "mds_stores_2026-12-24-091500_job.diag",
      "text" => "Event: cpu usage"
    }

    test "are kept before the VM is forgotten, said once, for 30 days", %{mac: mac} do
      read =
        UsageFiles.read_diagnostics([
          @diagnostic,
          %{@diagnostic | "name" => "../x.diag"},
          %{@diagnostic | "vm" => ".."},
          %{@diagnostic | "text" => 1},
          "x"
        ])

      assert read == [@diagnostic]
      assert UsageFiles.read_diagnostics(nil) == []

      for _twice <- 1..2, do: :ok = VmUsage.after_report(mac, [], read, @nine)
      path = Path.join([UsageFiles.folder(mac.id, "symphony-job-web"), "diagnostics", @diagnostic["name"]])
      assert File.read!(path) == "Event: cpu usage"

      assert [%{payload: %{vm: "symphony-job-web", names: [_name]}} = event] =
               Enum.filter(Infrastructure.events(), &(&1.type == "infrastructure.vm_diagnostics_kept"))

      assert Summary.render(event) == %{title: "A deleted VM's diagnostics kept", detail: "symphony-job-web"}

      File.touch!(path, DateTime.to_unix(@nine))
      told!(mac, [30 * 1440 - 600])
      assert File.exists?(path)
      told!(mac, [31 * 1440])
      refute File.exists?(path)
    end

    test "that can't be kept are logged", %{mac: mac} do
      folder = Path.join(UsageFiles.folder(mac.id, "symphony-job-web"), "diagnostics")
      File.mkdir_p!(folder)
      File.chmod!(folder, 0o500)
      on_exit(fn -> File.chmod(folder, 0o700) end)

      assert capture_log(fn -> :ok = VmUsage.after_report(mac, [], [@diagnostic], @nine) end) =~
               "vm=symphony-job-web what=diagnostics reason=eacces"
    end
  end
end
