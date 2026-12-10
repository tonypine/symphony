defmodule SymphonyElixir.UsageLimitTest do
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.Config.Schema
  alias SymphonyElixir.Config.Schema.Execution.UsageLimit, as: UsageLimitConfig
  alias SymphonyElixir.Config.SystemSchema
  alias SymphonyElixir.{Pauses, Providers, UsageLimit}

  @now ~U[2026-10-03 03:46:00Z]
  @config %UsageLimitConfig{
    auto_pause: true,
    resume_margin_seconds: 120,
    unknown_reset_retry_seconds: 900,
    sign_in_ask_after_seconds: 1800
  }

  defmodule FailingStore do
    def get_usage_limits, do: {:error, :mnesia_down}
  end

  defp info(attrs \\ %{}) do
    Map.merge(
      %{provider: "anthropic", window: "five_hour", scope: :all, resets_at: ~U[2026-10-03 05:00:00Z], utilization: 1.0, source: :rate_limit_event},
      attrs
    )
  end

  def three_hours_behind(utc), do: NaiveDateTime.add(utc, -3 * 3600)

  defp put(existing, info, opts \\ []) do
    UsageLimit.put(existing, info, Keyword.merge([now: @now, config: @config], opts))
  end

  test "limit labels name the provider and the window" do
    assert UsageLimit.limit_label(%{provider: "anthropic", window: "five_hour"}) == "Claude 5-hour limit"
    assert UsageLimit.limit_label(%{provider: "anthropic", window: "seven_day"}) == "Claude weekly limit"
    assert UsageLimit.limit_label(%{provider: "anthropic", window: "seven_day_opus"}) == "Claude weekly Opus limit"
    assert UsageLimit.limit_label(%{provider: "anthropic", window: "seven_day_sonnet"}) == "Claude weekly Sonnet limit"
    assert UsageLimit.limit_label(%{provider: "anthropic", window: "seven_day_fable"}) == "Claude weekly Fable limit"
    assert UsageLimit.limit_label(%{window: nil}) == "Claude usage limit"
    assert UsageLimit.limit_label(%{provider: "openrouter", window: "daily"}) == "OpenRouter daily limit"
    assert UsageLimit.limit_label(%{provider: "openai", window: "five_hour"}) == "OpenAI 5-hour limit"
    assert UsageLimit.limit_label(%{provider: "opencode-go", window: "seven_day"}) == "OpenCode Go weekly limit"
  end

  describe "a fallback provider's own usage limit" do
    @to_local [to_local: &__MODULE__.three_hours_behind/1]

    defp opencode_go(attrs \\ %{}) do
      put(nil, info(Map.merge(%{provider: "opencode-go", window: "seven_day", resets_at: ~U[2026-10-03 18:57:00Z], source: :result_text}, attrs)), issue_identifier: "TP-1615")
    end

    test "is held under its own name and reset, never as Claude's or with Claude's remembered reset" do
      windows = %{{"anthropic", "seven_day"} => %{resets_at: ~U[2026-10-04 16:02:00Z], utilization: 0.95}}
      entry = put(nil, info(%{provider: "opencode-go", window: "seven_day", resets_at: nil, source: :result_text}), windows: windows)

      assert %{provider: "opencode-go", reason: "provider_usage_limit"} = entry
      assert entry.resume_at == DateTime.add(@now, @config.unknown_reset_retry_seconds)

      entry = opencode_go()
      assert %{provider: "opencode-go", scope: :all, reason: "provider_usage_limit", resume_at: ~U[2026-10-03 18:59:00Z]} = entry
      assert UsageLimit.covers?(entry, %{provider: "opencode-go", model: "deepseek-v4.1-flash"})
      refute UsageLimit.covers?(entry, %{provider: "anthropic", model: "claude-opus-5-5"})

      assert UsageLimit.hold_label(entry) == "OpenCode Go weekly limit reached"
      assert UsageLimit.banner(entry, @now, @to_local) == "Paused: OpenCode Go weekly limit, resumes ~15:59"
      assert UsageLimit.reason(entry, @now, @to_local).text == "OpenCode Go's weekly limit until 15:59 UTC-3"
      assert UsageLimit.provider_name("opencode-go") == "OpenCode Go"
    end

    test "one line names every held provider of a run's list and the earliest reset" do
      reset = ~U[2026-10-03 16:02:00Z]
      claude = %{provider: "anthropic", scope: :all, window: "five_hour", phase: :headroom, reserve: 0.9}
      claude = Map.merge(claude, %{resets_at: reset, resume_at: reset})
      openrouter = %{opencode_go() | provider: "openrouter", resume_at: "2026-10-04T10:00:00Z"}

      assert UsageLimit.all_held_line([claude, opencode_go()], @now, @to_local) ==
               "Claude and OpenCode Go are at their usage limits; the earliest reset is 13:02 UTC-3"

      assert UsageLimit.all_held_line([opencode_go(), claude, openrouter], @now, @to_local) ==
               "OpenCode Go, Claude and OpenRouter are at their usage limits; the earliest reset is 13:02 UTC-3"

      assert UsageLimit.all_held_line([opencode_go(), opencode_go(%{scope: "opus"})], @now, @to_local) ==
               "OpenCode Go is at its usage limit; the earliest reset is 15:59 UTC-3"

      unknown_resets = [%{claude | resume_at: nil}, %{opencode_go() | resume_at: nil}]

      assert UsageLimit.all_held_line(unknown_resets, @now, @to_local) ==
               "Claude and OpenCode Go are at their usage limits"
    end
  end

  describe "an unreachable model API" do
    defp outage(attrs \\ %{}),
      do: Map.merge(%{provider: "anthropic", window: nil, scope: :all, resets_at: nil, utilization: nil, source: :api_unreachable, error: "ENOTFOUND"}, attrs)

    test "holds the provider for a first probe a minute away, ignoring remembered windows" do
      windows = %{{"anthropic", "five_hour"} => %{resets_at: ~U[2026-10-03 05:00:00Z], utilization: 0.99}}

      entry = put(nil, outage(), windows: windows, issue_identifier: "TP-540")

      assert entry == %{
               provider: "anthropic",
               scope: :all,
               reason: "model_api_unreachable",
               window: nil,
               since: @now,
               resets_at: nil,
               resume_at: DateTime.add(@now, 60),
               source: :api_unreachable,
               phase: :paused,
               canary_issue_id: nil,
               issue_identifier: "TP-540",
               utilization: nil,
               error: "ENOTFOUND",
               retry_seconds: 60
             }

      assert put(nil, Map.delete(outage(), :error)).error == "connection error"
    end

    test "each canary that still can't reach the API doubles the wait, up to the unknown-reset interval" do
      first = put(nil, outage())
      later = DateTime.add(@now, 60)

      second = put(UsageLimit.canary(first, "issue-canary"), outage(), now: later)
      assert %{retry_seconds: 120, since: @now, phase: :paused, canary_issue_id: nil} = second
      assert second.resume_at == DateTime.add(later, 120)

      assert put(UsageLimit.canary(%{second | retry_seconds: 600}, "issue-canary"), outage(), now: later).retry_seconds == 900
      assert put(UsageLimit.canary(%{second | retry_seconds: 900}, "issue-canary"), outage(), now: later).retry_seconds == 900
    end

    test "a run that finds a recently released outage again continues it, doubling the wait" do
      first = put(nil, outage())
      released_at = first.resume_at
      soon = DateTime.add(released_at, 899)

      again = put(nil, outage(), now: soon, last_outage: first)
      assert %{retry_seconds: 120, since: @now, phase: :paused} = again
      assert again.resume_at == DateTime.add(soon, 120)
      assert put(nil, outage(), now: soon, last_outage: %{again | retry_seconds: 900}).retry_seconds == 900

      # Long after the release, or with no outage remembered, it is a new outage.
      late = DateTime.add(released_at, 900)
      assert %{retry_seconds: 60, since: ^late} = put(nil, outage(), now: late, last_outage: first)
      assert %{retry_seconds: 60, since: ^soon} = put(nil, outage(), now: soon, last_outage: nil)

      # The memory is `unknown_reset_retry_seconds`, and at least ten minutes.
      assert UsageLimit.outage_memory_seconds(@config) == 900
      assert UsageLimit.outage_memory_seconds(%{@config | unknown_reset_retry_seconds: 60}) == 600
    end

    test "another run finding the same outage, or a usage limit still in force, leaves the hold as it is" do
      first = put(nil, outage())
      assert put(first, outage(%{error: "ECONNREFUSED"}), now: DateTime.add(@now, 30)) == first

      limited = put(nil, info())
      assert put(limited, outage()) == limited
    end

    test "replaces a usage-limit canary and a headroom hold with a fresh outage hold" do
      limit_canary = nil |> put(info()) |> UsageLimit.canary("issue-canary")
      assert %{reason: "model_api_unreachable", retry_seconds: 60, since: @now} = put(limit_canary, outage(), now: @now)

      headroom = %{put(nil, info()) | phase: :headroom, reason: "claude_usage_headroom"}
      assert %{reason: "model_api_unreachable", phase: :paused, resume_at: resume_at} = put(headroom, outage())
      assert resume_at == DateTime.add(@now, 60)
    end

    test "reads as `Claude API unreachable` in labels, banners, blockers and the snapshot" do
      entry = put(nil, outage())

      assert UsageLimit.api_unreachable?(entry)
      assert UsageLimit.api_unreachable?(outage())
      assert UsageLimit.api_unreachable?(%{reason: "claude_usage_limit", source: "api_unreachable"})
      refute UsageLimit.api_unreachable?(put(nil, info()))

      assert UsageLimit.limit_label(entry) == "Claude API unreachable"
      assert UsageLimit.hold_label(entry) == "Claude API unreachable"
      assert UsageLimit.hold_label(%{provider: "anthropic", window: "five_hour"}) == "Claude 5-hour limit reached"
      assert UsageLimit.hold_label(%{provider: "anthropic", window: "seven_day", phase: "headroom"}) == "Anthropic at its reserve: holding new runs"
      assert UsageLimit.hold_label(%{provider: "anthropic", window: "seven_day", phase: :headroom, reserve: 0.9}) == "Anthropic at its 90% reserve: holding new runs"

      to_local = [to_local: & &1]
      assert UsageLimit.banner(entry, @now, to_local) == "Paused: Claude API unreachable (ENOTFOUND), retries ~03:47"
      assert UsageLimit.banner(Map.delete(entry, :error), @now, to_local) == "Paused: Claude API unreachable, retries ~03:47"

      assert [%{reason: "model_api_unreachable", error: "ENOTFOUND", source: :api_unreachable}] = UsageLimit.snapshot(%{{"anthropic", :all} => entry}, %{})
    end
  end

  describe "an agent that can't sign in (TP-1515)" do
    @message "Failed to authenticate. API Error: 403 Attention Required! | Cloudflare"

    defp sign_in(attrs \\ %{}),
      do:
        Map.merge(
          %{
            provider: "anthropic",
            window: nil,
            scope: :all,
            resets_at: nil,
            utilization: nil,
            source: :api_unreachable,
            cause: :sign_in,
            error: @message
          },
          attrs
        )

    test "holds the provider for a second cause, probed on the outage's backoff with the provider's message" do
      entry = put(nil, sign_in(), issue_identifier: "TP-1505")

      assert %{
               reason: "model_api_sign_in_failed",
               source: :api_unreachable,
               error: @message,
               since: @now,
               retry_seconds: 60,
               phase: :paused
             } = entry

      assert UsageLimit.sign_in_failed?(entry)
      assert UsageLimit.sign_in_failed?(sign_in())
      assert UsageLimit.api_unreachable?(entry)
      refute UsageLimit.sign_in_failed?(put(nil, info()))
      refute UsageLimit.sign_in_failed?(%{reason: "model_api_unreachable"})

      # A refused probe keeps since and doubles the wait; so does a run that finds it again after release.
      canary = UsageLimit.canary(entry, "issue-1")
      later = DateTime.add(@now, 60)
      assert %{reason: "model_api_sign_in_failed", since: @now, retry_seconds: 120} = put(canary, sign_in(), now: later)
      released = %{entry | resume_at: later}
      assert %{since: @now, retry_seconds: 120} = put(nil, sign_in(), now: DateTime.add(later, 30), last_outage: released)
    end

    test "reads in words: the label, the banner and the pause's reason with since when" do
      entry = put(nil, sign_in())
      to_local = [to_local: & &1]

      assert UsageLimit.limit_label(entry) == "The agent can't sign in to Claude"
      assert UsageLimit.hold_label(entry) == "The agent can't sign in to Claude"
      assert UsageLimit.provider_name("anthropic") == "Claude"
      assert UsageLimit.banner(entry, @now, to_local) == "Paused: The agent can't sign in to Claude (#{@message}), retries ~03:47"

      assert UsageLimit.reason(entry, @now, to_local).text ==
               "The agent can't sign in to Claude since 03:46 UTC (#{@message}), trying again at 03:47 UTC"
    end
  end

  describe "banner" do
    # Local time three hours behind UTC, so the date can differ from the UTC one.
    @to_local [to_local: &__MODULE__.three_hours_behind/1]

    test "shows the local resume time alone when it is today" do
      entry = %{provider: "anthropic", window: "five_hour", resume_at: ~U[2026-10-03 17:05:00Z]}

      assert UsageLimit.banner(entry, ~U[2026-10-03 15:00:00Z], @to_local) == "Paused: Claude 5-hour limit, resumes ~14:05"
    end

    test "adds the local date when the resume is not today" do
      entry = %{provider: "anthropic", window: "seven_day", resume_at: "2026-10-05T12:30:00Z"}

      assert UsageLimit.banner(entry, ~U[2026-10-03 15:00:00Z], @to_local) == "Paused: Claude weekly limit, resumes ~Oct 5 09:30"
    end

    test "compares local dates, not UTC ones" do
      # 01:30 UTC on the 4th is 22:30 on the 3rd locally, the same local day as 15:00 UTC on the 3rd.
      entry = %{provider: "anthropic", window: "five_hour", resume_at: ~U[2026-10-04 01:30:00Z]}

      assert UsageLimit.banner(entry, ~U[2026-10-03 15:00:00Z], @to_local) == "Paused: Claude 5-hour limit, resumes ~22:30"
    end

    test "adds the date when a reset an hour ahead falls after midnight" do
      # The last hour before midnight on a host in UTC, as on CI.
      now = ~U[2026-10-04 23:03:00Z]
      paused = %{provider: "anthropic", window: "five_hour", resume_at: ~U[2026-10-05 00:03:00Z]}
      headroom = %{provider: "anthropic", window: "five_hour", phase: :headroom, utilization: 0.92, reserve: 0.9, resets_at: ~U[2026-10-05 00:03:00Z]}

      assert UsageLimit.banner(paused, now, to_local: & &1) == "Paused: Claude 5-hour limit, resumes ~Oct 5 00:03"
      assert UsageLimit.banner(headroom, now, to_local: & &1) == "Holding new runs: Anthropic at its 90% reserve, resets ~Oct 5 00:03"
    end

    test "uses the host time zone by default and drops an unreadable resume time" do
      now = DateTime.utc_now()

      local =
        now
        |> DateTime.to_naive()
        |> NaiveDateTime.to_erl()
        |> :calendar.universal_time_to_local_time()
        |> NaiveDateTime.from_erl!()

      expected = local |> NaiveDateTime.to_time() |> Calendar.strftime("%H:%M")

      assert UsageLimit.banner(%{provider: "anthropic", window: "five_hour", resume_at: now}, now) ==
               "Paused: Claude 5-hour limit, resumes ~#{expected}"

      assert UsageLimit.banner(%{provider: "anthropic", window: "five_hour", resume_at: "soon"}, now) == "Paused: Claude 5-hour limit"
      assert UsageLimit.banner(%{provider: "anthropic", window: "five_hour"}, now) == "Paused: Claude 5-hour limit"
    end
  end

  describe "a remote run's report of the limit that ended its turn" do
    test "is the info as JSON values, read back as the harness gave it on this Mac" do
      info = %{
        provider: "anthropic",
        scope: :all,
        source: :rate_limit_event,
        window: "seven_day",
        resets_at: ~U[2026-10-19 16:00:00Z],
        utilization: 0.97,
        overage: "rejected"
      }

      sign_in = %{provider: "anthropic", scope: :all, source: :api_unreachable, cause: :sign_in, error: "403"}
      sign_in = Map.merge(sign_in, %{window: nil, resets_at: nil, utilization: nil})

      assert UsageLimit.to_report(info) == %{
               provider: "anthropic",
               scope: "all",
               source: "rate_limit_event",
               window: "seven_day",
               resets_at: "2026-10-19T16:00:00Z",
               utilization: 0.97,
               overage: "rejected"
             }

      for held <- [info, sign_in], do: assert(held |> UsageLimit.to_report() |> Jason.encode!() |> Jason.decode!() |> UsageLimit.from_report() == held)
    end

    test "reads an unreadable reset as unknown, keeps a word it does not know as given, and drops fields it does not know" do
      reported = %{"provider" => "anthropic", "resets_at" => "soon", "source" => "a_new_source", "scope" => "all", "secret" => "x"}

      unknown = %{provider: nil, window: nil, resets_at: nil, utilization: nil}
      assert UsageLimit.from_report(reported) == %{unknown | provider: "anthropic"} |> Map.merge(%{source: "a_new_source", scope: :all})
      assert UsageLimit.from_report(%{scope: :all, cause: "sign_in"}) == Map.merge(unknown, %{scope: :all, cause: :sign_in})
    end

    test "keeps a false value as reported" do
      unknown = %{provider: nil, window: nil, resets_at: nil, utilization: nil}
      reported = %{scope: :all, overage: false} |> UsageLimit.to_report() |> Jason.encode!() |> Jason.decode!()
      assert UsageLimit.from_report(reported) == Map.merge(unknown, %{scope: :all, overage: false})
    end
  end

  test "snapshot lists holds soonest first with the window's utilization" do
    later = put(nil, info(%{window: "seven_day", resets_at: ~U[2026-10-05 00:00:00Z]}))
    sooner = put(nil, info(), issue_identifier: "TP-248")
    windows = %{{"anthropic", "five_hour"} => %{resets_at: ~U[2026-10-03 05:00:00Z], utilization: 1.0}}

    assert [first, second] = UsageLimit.snapshot(%{{"anthropic", :all} => later, {"anthropic", "x"} => sooner}, windows)

    assert first == %{
             provider: "anthropic",
             scope: :all,
             reason: "claude_usage_limit",
             window: "five_hour",
             phase: :paused,
             since: @now,
             resets_at: ~U[2026-10-03 05:00:00Z],
             resume_at: ~U[2026-10-03 05:02:00Z],
             source: :rate_limit_event,
             issue_identifier: "TP-248",
             utilization: 1.0
           }

    # Without a window seen since (after a restart), the hold's own utilization stands.
    assert %{window: "seven_day", utilization: 1.0} = second
    assert UsageLimit.snapshot(%{}, windows) == []
  end

  test "key defaults to the anthropic provider and the whole plan" do
    assert UsageLimit.key(%{}) == {"anthropic", :all}
    assert UsageLimit.key(%{provider: "openai", scope: "opus"}) == {"openai", "opus"}
  end

  test "a known reset resumes after the margin" do
    entry = put(nil, info(), issue_identifier: "TP-248")

    assert %{
             provider: "anthropic",
             scope: :all,
             reason: "claude_usage_limit",
             window: "five_hour",
             since: @now,
             resets_at: ~U[2026-10-03 05:00:00Z],
             resume_at: ~U[2026-10-03 05:02:00Z],
             source: :rate_limit_event,
             phase: :paused,
             issue_identifier: "TP-248"
           } = entry
  end

  test "a Codex hold is keyed and named for the openai provider" do
    entry = put(nil, info(%{provider: "openai", window: "primary", source: :codex_error}))

    assert %{provider: "openai", scope: :all, reason: "codex_usage_limit", window: "primary"} = entry
    assert UsageLimit.key(entry) == {"openai", :all}
  end

  test "an unknown reset uses the remembered window, else the retry interval" do
    windows =
      UsageLimit.remember_windows(%{}, %{
        "five_hour" => %{resets_at: ~U[2026-10-03 06:00:00Z], utilization: 0.5},
        "seven_day" => %{resets_at: ~U[2026-10-05 00:00:00Z], utilization: 0.99},
        "stale" => %{resets_at: ~U[2026-10-01 00:00:00Z], utilization: 1.0},
        :ignored => %{resets_at: ~U[2026-10-09 00:00:00Z]}
      })

    refute Map.has_key?(windows, {"anthropic", :ignored})

    # No window named: the window closest to used up with a future reset.
    assert put(nil, info(%{window: nil, resets_at: nil}), windows: windows).resume_at == ~U[2026-10-05 00:02:00Z]
    # A named window uses its own reset time.
    assert put(nil, info(%{resets_at: nil}), windows: windows).resume_at == ~U[2026-10-03 06:02:00Z]
    # Nothing remembered for the window.
    assert put(nil, info(%{window: "seven_day_opus", resets_at: nil}), windows: windows).resume_at == DateTime.add(@now, 900)
    assert put(nil, info(%{resets_at: nil})).resume_at == DateTime.add(@now, 900)
  end

  test "a refresh keeps since, and only a known reset brings the resume time forward" do
    existing = put(nil, info(%{resets_at: ~U[2026-10-03 07:00:00Z]}))
    later = ~U[2026-10-03 04:00:00Z]

    refreshed = put(existing, info(%{resets_at: nil}), now: later)
    assert refreshed.since == @now
    assert refreshed.resume_at == ~U[2026-10-03 07:02:00Z]

    assert put(existing, info(), now: later).resume_at == ~U[2026-10-03 05:02:00Z]

    early = put(nil, info(%{resets_at: ~U[2026-10-03 03:50:00Z]}))
    assert put(early, info(%{resets_at: nil}), now: later).resume_at == DateTime.add(later, 900)
  end

  test "covers a run by provider, and a model scope only its model family" do
    opus = UsageLimit.put(nil, info(%{scope: "opus", window: "seven_day_opus"}), now: @now, config: @config)

    assert UsageLimit.covers?({"anthropic", :all}, %{provider: "anthropic", model: nil})
    assert UsageLimit.covers?({"anthropic", :all}, %{model: "claude-sonnet-5-5"})
    refute UsageLimit.covers?({"anthropic", :all}, %{provider: "openrouter", model: "openai/gpt-5"})
    assert UsageLimit.covers?(opus, %{provider: "anthropic", model: "Claude-Opus-5-5"})
    refute UsageLimit.covers?(opus, %{provider: "anthropic", model: "claude-sonnet-5-5"})
    refute UsageLimit.covers?(opus, %{provider: "anthropic", model: nil})
  end

  test "holding returns the covering hold that resumes last" do
    all = put(nil, info())
    opus = put(nil, info(%{scope: "opus", resets_at: ~U[2026-10-08 00:00:00Z]}))
    limits = %{{"anthropic", :all} => all, {"anthropic", "opus"} => opus}

    assert UsageLimit.holding(limits, %{provider: "anthropic", model: "claude-opus-5-5"}) == opus
    assert UsageLimit.holding(limits, %{provider: "anthropic", model: "claude-sonnet-5-5"}) == all
    assert UsageLimit.holding(limits, %{provider: "openrouter", model: "x"}) == nil
  end

  test "persisted_holding reads the run store and ignores store errors" do
    on_exit(fn -> RunStore.put_usage_limits(%{}) end)
    entry = put(nil, info())
    assert :ok = RunStore.put_usage_limits(%{{"anthropic", :all} => entry})

    assert UsageLimit.persisted_holding(%{provider: "anthropic", model: nil}) == entry
    assert UsageLimit.persisted_holding(%{provider: "anthropic", model: nil}, FailingStore) == nil
  end

  test "remaining_ms and scope_label" do
    entry = put(nil, info())
    assert UsageLimit.remaining_ms(entry, @now) == DateTime.diff(entry.resume_at, @now, :millisecond)
    assert UsageLimit.remaining_ms(entry, ~U[2026-10-04 00:00:00Z]) == 0
    assert UsageLimit.scope_label(:all) == "all"
    assert UsageLimit.scope_label("opus") == "opus"
  end

  describe "a hold's reason on Symphony's pause" do
    @to_local [to_local: &__MODULE__.three_hours_behind/1]

    setup do
      :ok = RunStore.clear()
    end

    defp hold(attrs) do
      Map.merge(
        %{provider: "anthropic", scope: :all, window: "five_hour", phase: :paused, reason: "claude_usage_limit", resets_at: ~U[2026-10-03 17:00:00Z], resume_at: ~U[2026-10-03 17:30:00Z]},
        attrs
      )
    end

    test "waits on the hold's condition, with its line in local time" do
      assert UsageLimit.condition(hold(%{scope: "opus"})) == "usage_limit:anthropic:opus"

      assert UsageLimit.reason(hold(%{window: nil}), @now, @to_local) ==
               %{kind: :environment, waits_on: %{condition: "usage_limit:anthropic:all"}, text: "Claude's usage limit until 14:30 UTC-3"}

      assert UsageLimit.reason(hold(%{}), @now, @to_local).text == "Claude's 5-hour limit until 14:30 UTC-3"

      assert UsageLimit.reason(hold(%{phase: :headroom, window: "seven_day", reserve: 0.85}), @now, @to_local).text ==
               "Anthropic at its 85% reserve: new runs wait until 14:00 UTC-3"

      assert UsageLimit.reason(hold(%{phase: :headroom, resets_at: nil}), @now, @to_local).text == "Anthropic at its reserve: new runs wait"

      outage = hold(%{reason: "model_api_unreachable", source: :api_unreachable, window: nil, resets_at: nil})
      assert UsageLimit.reason(outage, @now, @to_local).text == "Claude API unreachable, retrying at 14:30 UTC-3"
    end

    test "says the limit is still on once a canary was refused" do
      assert UsageLimit.reason(hold(%{still_on: true}), @now, @to_local).text == "Claude's 5-hour limit is still on, until 14:30 UTC-3"
      assert UsageLimit.banner(hold(%{still_on: true}), @now, @to_local) == "Paused: Claude 5-hour limit still on, resumes ~14:30"
    end

    test "names the zone of its local time" do
      at = ~U[2026-10-03 17:30:00Z]
      assert UsageLimit.zone_label(at, to_local: & &1) == "UTC"
      assert UsageLimit.zone_label(at, @to_local) == "UTC-3"
      assert UsageLimit.zone_label(at, to_local: &NaiveDateTime.add(&1, 5 * 3600 + 30 * 60)) == "UTC+5:30"
      assert UsageLimit.zone_label(at, to_local: &NaiveDateTime.add(&1, -(9 * 3600 + 30 * 60))) == "UTC-9:30"
      assert UsageLimit.zone_label(at, []) =~ ~r/\AUTC([+-]\d{1,2}(:\d{2})?)?\z/
    end

    test "is set with each hold, refreshed when its line changes and cleared when the hold ends" do
      other = %{kind: :environment, waits_on: %{condition: "github_down"}}
      {:ok, _pause} = Pauses.set(:symphony, other)
      opus = hold(%{scope: "opus", window: "seven_day_opus"})

      assert UsageLimit.sync_reasons(%{{"anthropic", :all} => hold(%{}), {"anthropic", "opus"} => opus}, @now, @to_local) == :ok
      assert Pauses.why(:symphony) == ["Waiting for the environment to be ready", "Claude's 5-hour limit until 14:30 UTC-3", "Claude's weekly Opus limit until 14:30 UTC-3"]

      # Nothing changed: nothing is written again.
      {:ok, pause} = Pauses.get(:symphony)
      assert UsageLimit.sync_reasons(%{{"anthropic", :all} => hold(%{}), {"anthropic", "opus"} => opus}, @now, @to_local) == :ok
      assert Pauses.get(:symphony) == {:ok, pause}

      later = hold(%{resume_at: ~U[2026-10-03 18:00:00Z]})
      assert UsageLimit.sync_reasons(%{{"anthropic", :all} => later}, @now, @to_local) == :ok
      assert Pauses.why(:symphony) == ["Waiting for the environment to be ready", "Claude's 5-hour limit until 15:00 UTC-3"]

      assert UsageLimit.sync_reasons(%{}, @now, @to_local) == :ok
      assert {:ok, %{reasons: [%{waits_on: %{condition: "github_down"}}]}} = Pauses.get(:symphony)
    end

    test "passes a refused write on" do
      too_long = hold(%{provider: String.duplicate("p", 300)})
      holds = %{{too_long.provider, :all} => too_long}
      assert {:error, {:invalid_reason, _reason}} = UsageLimit.sync_reasons(holds, @now)
      assert Pauses.get(:symphony) == {:ok, nil}
    end
  end

  describe "execution.usage_limit config" do
    test "defaults to auto pause with a 120s margin and a 900s unknown-reset retry" do
      write_workflow_file!(Workflow.workflow_file_path())

      assert %UsageLimitConfig{
               auto_pause: true,
               resume_margin_seconds: 120,
               unknown_reset_retry_seconds: 900,
               sign_in_ask_after_seconds: 1800
             } = Config.settings!().execution.usage_limit
    end

    test "reads the three keys" do
      write_workflow_file!(Workflow.workflow_file_path(),
        agent_usage_limit: %{
          auto_pause: false,
          resume_margin_seconds: 0,
          unknown_reset_retry_seconds: 60,
          sign_in_ask_after_seconds: 600
        }
      )

      assert %UsageLimitConfig{
               auto_pause: false,
               resume_margin_seconds: 0,
               unknown_reset_retry_seconds: 60,
               sign_in_ask_after_seconds: 600
             } = Config.settings!().execution.usage_limit
    end

    test "a provider's reserve is off by default and takes a share in (0, 1]" do
      write_workflow_file!(Workflow.workflow_file_path())
      assert Schema.Execution.reserve(Config.settings!().execution, "anthropic") == nil

      for value <- [0.9, 1] do
        write_workflow_file!(Workflow.workflow_file_path(), execution_providers: %{anthropic: %{reserve: value}})

        assert Schema.Execution.reserve(Config.settings!().execution, "anthropic") == value / 1
        assert Providers.reserves(Config.settings!()) == %{"anthropic" => value / 1}
      end

      write_workflow_file!(Workflow.workflow_file_path(), execution_providers: %{anthropic: %{reserve: nil}})
      assert Providers.reserves(Config.settings!()) == %{}

      # OpenCode Go takes one too (TP-1642), beside Anthropic's.
      providers = %{anthropic: %{reserve: 0.9}, "opencode-go": %{reserve: 0.8}}
      write_workflow_file!(Workflow.workflow_file_path(), execution_providers: providers)
      assert Schema.Execution.reserve(Config.settings!().execution, "opencode-go") == 0.8
      assert Providers.reserves(Config.settings!()) == %{"anthropic" => 0.9, "opencode-go" => 0.8}
    end

    test "Anthropic's endpoint is claude's own by default and takes an http(s) address" do
      write_workflow_file!(Workflow.workflow_file_path())
      assert Schema.Execution.base_url(Config.settings!().execution, "anthropic") == nil
      assert Providers.base_urls(Config.settings!()) == %{}

      providers = %{anthropic: %{base_url: " https://llm-gateway.example.com/ ", reserve: 0.9}}
      write_workflow_file!(Workflow.workflow_file_path(), execution_providers: providers)
      assert Schema.Execution.base_url(Config.settings!().execution, "anthropic") == "https://llm-gateway.example.com"
      assert Schema.Execution.reserve(Config.settings!().execution, "anthropic") == 0.9
      assert Providers.base_urls(Config.settings!()) == %{"anthropic" => "https://llm-gateway.example.com"}

      for blank <- [nil, ""] do
        write_workflow_file!(Workflow.workflow_file_path(), execution_providers: %{anthropic: %{base_url: blank}})
        assert Schema.Execution.base_url(Config.settings!().execution, "anthropic") == nil
      end

      assert "execution.providers.anthropic.base_url" in SystemSchema.operator_key_paths()
      refute "execution.providers.opencode-go.base_url" in SystemSchema.operator_key_paths()
    end

    test "an endpoint that is not an http(s) address, or on another provider, is refused naming the key" do
      for {providers, words} <- [
            {%{anthropic: %{base_url: "ftp://example.com"}}, "`execution.providers.anthropic.base_url` must be an http:// or https:// address"},
            {%{anthropic: %{base_url: "not a url"}}, "`execution.providers.anthropic.base_url` must be an http:// or https:// address"},
            {%{anthropic: %{base_url: 8080}}, "`execution.providers.anthropic.base_url` must be an http:// or https:// address"},
            {%{"opencode-go": %{base_url: "https://example.com"}}, "unknown symphony.yml key `execution.providers.opencode-go.base_url`"}
          ] do
        write_workflow_file!(Workflow.workflow_file_path(), execution_providers: providers)
        assert {:error, {:invalid_workflow_config, message}} = Config.validate_repo_workflows()
        assert message =~ words
      end
    end

    test "a reserve is refused for a provider whose usage Symphony can't read, naming the key" do
      for {providers, words} <- [
            {%{openai: %{reserve: 0.9}}, "`execution.providers.openai.reserve` is not accepted: Symphony can't read OpenAI's usage"},
            {%{openrouter: %{reserve: 0.9}}, "`execution.providers.openrouter.reserve` is not accepted: Symphony can't read OpenRouter's usage"},
            {%{mystery: %{reserve: 0.9}}, "unknown symphony.yml key `execution.providers.mystery`"},
            {%{anthropic: %{reserve: 0}}, "`execution.providers.anthropic.reserve` must be a share above 0 and at most 1"},
            {%{anthropic: %{reserve: 1.5}}, "`execution.providers.anthropic.reserve` must be a share above 0 and at most 1"},
            {%{anthropic: %{reserve: "high"}}, "`execution.providers.anthropic.reserve` must be a share above 0 and at most 1"},
            {%{anthropic: %{stop_at: 0.9}}, "unknown symphony.yml key `execution.providers.anthropic.stop_at`"},
            {%{anthropic: 0.9}, "`execution.providers.anthropic` must be an object"},
            {"anthropic", "`execution.providers` must be an object"}
          ] do
        write_workflow_file!(Workflow.workflow_file_path(), execution_providers: providers)
        assert {:error, {:invalid_workflow_config, message}} = Config.validate_repo_workflows()
        assert message =~ words
      end
    end

    test "the old headroom setting is refused at load with where it went" do
      write_workflow_file!(Workflow.workflow_file_path(), agent_usage_limit: %{headroom_utilization: 0.9})
      assert {:error, {:invalid_workflow_config, message}} = Config.validate_repo_workflows()
      assert message =~ "`execution.usage_limit.headroom_utilization` is not valid; use `execution.providers.anthropic.reserve`"
    end

    test "only the providers whose usage Symphony reads take a reserve" do
      assert Providers.usage_readable() == ["anthropic", "opencode-go"]
      assert "execution.providers.anthropic.reserve" in SystemSchema.operator_key_paths()
      assert "execution.providers.opencode-go.reserve" in SystemSchema.operator_key_paths()
      refute "execution.providers.openai.reserve" in SystemSchema.operator_key_paths()
    end

    test "rejects invalid values and unknown keys" do
      for {usage_limit, key} <- [
            {%{auto_pause: "sometimes"}, "execution.usage_limit.auto_pause"},
            {%{resume_margin_seconds: -1}, "execution.usage_limit.resume_margin_seconds"},
            {%{unknown_reset_retry_seconds: 59}, "execution.usage_limit.unknown_reset_retry_seconds"},
            {%{unknown_reset_retry_seconds: "soon"}, "execution.usage_limit.unknown_reset_retry_seconds"},
            {%{sign_in_ask_after_seconds: 59}, "execution.usage_limit.sign_in_ask_after_seconds"},
            {%{resume_after: 5}, "execution.usage_limit"}
          ] do
        write_workflow_file!(Workflow.workflow_file_path(), agent_usage_limit: usage_limit)
        assert {:error, {:invalid_workflow_config, message}} = Config.validate_repo_workflows()
        assert message =~ key
      end
    end
  end

  describe "RunStore" do
    test "usage limits round-trip next to the operator pause" do
      on_exit(fn ->
        RunStore.put_usage_limits(%{})
        RunStore.set_paused(false, nil)
      end)

      entry = put(nil, info())
      assert RunStore.get_usage_limits() == %{}
      assert :ok = RunStore.set_paused(true, "maintenance")
      assert :ok = RunStore.put_usage_limits(%{{"anthropic", :all} => entry})
      assert RunStore.get_usage_limits() == %{{"anthropic", :all} => entry}
      assert %{paused: true, reason: "maintenance"} = RunStore.get_paused()

      assert :ok = RunStore.put_usage_limits(%{})
      assert RunStore.get_usage_limits() == %{}
      assert %{paused: true} = RunStore.get_paused()
      assert {:error, :invalid_usage_limits} = RunStore.put_usage_limits(nil)
    end
  end

  test "a canary hold lets only its canary through, and a refresh pauses it again" do
    canary = put(nil, info()) |> UsageLimit.canary("issue-canary")
    profile = %{provider: "anthropic", model: "claude-opus-5-5"}

    assert %{phase: :canary, canary_issue_id: "issue-canary"} = canary
    assert UsageLimit.canary?(canary, "issue-canary")
    refute UsageLimit.canary?(canary, "issue-other")
    refute UsageLimit.canary?(put(nil, info()), nil)

    assert UsageLimit.holding(%{{"anthropic", :all} => canary}, profile, "issue-other") == canary
    assert UsageLimit.holding(%{{"anthropic", :all} => canary}, profile) == canary
    assert UsageLimit.holding(%{{"anthropic", :all} => canary}, profile, "issue-canary") == nil

    later = DateTime.add(@now, 4 * 3600)
    repaused = put(canary, info(%{resets_at: nil, window: nil}), now: later)
    assert %{phase: :paused, canary_issue_id: nil, since: @now, resume_at: resume_at} = repaused
    assert resume_at == DateTime.add(later, 900)

    assert %{phase: :paused, canary_issue_id: nil} = UsageLimit.paused(canary)
  end

  test "a refused canary marks the hold still on, a refresh keeps the mark, and a new hold has none" do
    canary = put(nil, info()) |> UsageLimit.canary("issue-canary")
    refused = put(canary, info(%{resets_at: ~U[2026-10-03 09:00:00Z]}))
    assert %{phase: :paused, still_on: true, resets_at: ~U[2026-10-03 09:00:00Z]} = refused
    assert put(refused, info()).still_on == true
    refute Map.has_key?(put(nil, info()), :still_on)
    assert [%{still_on: true}] = UsageLimit.snapshot(%{{"anthropic", :all} => refused}, %{})
  end

  test "checking a paused hold moves it to the canary phase with no canary picked, keeping its resume time" do
    paused = put(nil, info())
    checking = UsageLimit.checking(paused)
    profile = %{provider: "anthropic", model: "claude-opus-5-5"}

    assert %{phase: :canary, canary_issue_id: nil, resume_at: resume_at} = checking
    assert resume_at == paused.resume_at
    assert UsageLimit.holding(%{{"anthropic", :all} => checking}, profile, "issue-any") == checking
  end

  describe "headroom" do
    defp warning(utilization, resets_at \\ ~U[2026-10-03 05:00:00Z]),
      do: %{status: "allowed_warning", utilization: utilization, resets_at: resets_at}

    defp headroom(existing, info), do: UsageLimit.put_headroom(existing, info, now: @now, config: @config, issue_identifier: "TP-330")

    test "crossings are the allowed windows at or above the reserve that reset later, each with the reserve" do
      windows = %{
        "five_hour" => warning(0.9),
        "seven_day_opus" => warning(0.95, ~U[2026-10-08 00:00:00Z]),
        "seven_day" => warning(0.89),
        "seven_day_sonnet" => %{warning(0.99) | status: "rejected"},
        "seven_day_extra" => %{warning(0.91) | status: "allowed"},
        "overage" => warning(0.99, @now),
        "other" => warning(nil)
      }

      assert [
               %{
                 provider: "anthropic",
                 window: "five_hour",
                 scope: :all,
                 resets_at: ~U[2026-10-03 05:00:00Z],
                 utilization: 0.9,
                 reserve: 0.9,
                 source: :rate_limit_event
               },
               %{window: "seven_day_extra", utilization: 0.91},
               %{window: "seven_day_opus", scope: "opus", utilization: 0.95}
             ] = UsageLimit.headroom_crossings(windows, 0.9, @now)

      assert UsageLimit.headroom_crossings(windows, 1.0, @now) == []
    end

    test "a read of another provider's usage crosses under that provider, counting the statuses it names" do
      used_up = %{status: "rejected", utilization: 1.0, resets_at: ~U[2026-10-06 00:00:00Z]}
      windows = %{"seven_day" => used_up, "monthly" => %{used_up | status: "allowed", utilization: 0.5}}

      assert UsageLimit.headroom_crossings(windows, 0.9, @now, provider: "opencode-go") == []

      assert [%{provider: "opencode-go", window: "seven_day", scope: :all, utilization: 1.0, reserve: 0.9}] =
               UsageLimit.headroom_crossings(windows, 0.9, @now, provider: "opencode-go", statuses: ["allowed", "rejected"])
    end

    test "a headroom hold lasts until the reset plus the margin, a later window refreshes it and the same window raises its utilization" do
      [info] = UsageLimit.headroom_crossings(%{"five_hour" => warning(0.92)}, 0.9, @now)
      entry = headroom(nil, info)

      assert %{
               reason: "claude_usage_headroom",
               phase: :headroom,
               window: "five_hour",
               since: @now,
               resets_at: ~U[2026-10-03 05:00:00Z],
               resume_at: ~U[2026-10-03 05:02:00Z],
               utilization: 0.92,
               reserve: 0.9,
               issue_identifier: "TP-330"
             } = entry

      assert UsageLimit.reserve_percent(entry) == 90
      assert UsageLimit.reserve_percent(%{phase: :headroom}) == nil
      refute Map.has_key?(UsageLimit.put_headroom(nil, Map.delete(info, :reserve), now: @now, config: @config), :reserve)

      assert headroom(entry, %{info | utilization: 0.97}) == %{entry | utilization: 0.97}
      assert headroom(%{entry | utilization: 0.97}, info) == %{entry | utilization: 0.97}
      assert headroom(entry, %{info | window: "seven_day", utilization: 0.99, resets_at: ~U[2026-10-03 04:00:00Z]}) == entry

      later = headroom(entry, %{info | window: "seven_day", resets_at: ~U[2026-10-05 00:00:00Z]})
      assert %{window: "seven_day", since: @now, resume_at: ~U[2026-10-05 00:02:00Z]} = later
      assert UsageLimit.paused(later) == later
    end

    test "a headroom hold holds new runs but not landing runs or continuations" do
      [info] = UsageLimit.headroom_crossings(%{"five_hour" => warning(0.92)}, 0.9, @now)
      entry = headroom(nil, info)
      limits = %{{"anthropic", :all} => entry}
      paused = put(nil, info())

      assert UsageLimit.headroom?(entry)
      assert UsageLimit.headroom?(%{phase: "headroom"})
      refute UsageLimit.headroom?(paused)

      assert UsageLimit.holding(limits, %{provider: "anthropic", kind: :implementation}) == entry
      assert UsageLimit.holding(limits, %{provider: "anthropic", kind: :landing}) == nil
      assert UsageLimit.holding(limits, %{provider: "anthropic", kind: "landing"}) == nil
      assert UsageLimit.holding(limits, %{provider: "anthropic", kind: :implementation, continuation: true}) == nil
      refute UsageLimit.holds?(entry, %{provider: "openrouter", kind: :implementation})

      assert UsageLimit.holds?(paused, %{provider: "anthropic", kind: :landing})
      assert UsageLimit.holds?(paused, %{provider: "anthropic", continuation: true})
    end

    test "scope_for_window holds the weekly model windows to their model family" do
      assert UsageLimit.scope_for_window("seven_day_opus") == "opus"
      assert UsageLimit.scope_for_window("seven_day_sonnet") == "sonnet"
      assert UsageLimit.scope_for_window("seven_day_fable") == "fable"
      assert UsageLimit.scope_for_window("seven_day_") == :all
      assert UsageLimit.scope_for_window("seven_day") == :all
      assert UsageLimit.scope_for_window("five_hour") == :all
      assert UsageLimit.scope_for_window(nil) == :all
    end

    test "the banner names the provider, its reserve and the local reset time" do
      to_local = [to_local: &__MODULE__.three_hours_behind/1]

      hold = %{
        provider: "anthropic",
        window: "five_hour",
        phase: :headroom,
        utilization: 0.914,
        reserve: 0.9,
        resets_at: ~U[2026-10-03 17:05:00Z],
        resume_at: ~U[2026-10-03 17:07:00Z]
      }

      assert UsageLimit.banner(hold, ~U[2026-10-03 12:00:00Z], to_local) == "Holding new runs: Anthropic at its 90% reserve, resets ~14:05"

      assert UsageLimit.banner(%{hold | phase: "headroom", resets_at: "2026-10-04T17:05:00Z"}, ~U[2026-10-03 12:00:00Z], to_local) ==
               "Holding new runs: Anthropic at its 90% reserve, resets ~Oct 4 14:05"

      assert UsageLimit.banner(%{provider: "anthropic", window: "five_hour", phase: "headroom"}, @now) == "Holding new runs: Anthropic at its reserve"
    end
  end
end
