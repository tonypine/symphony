defmodule SymphonyElixir.ConductorConfigTest do
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.Config.{Runs, Schema, SystemSchema}

  @base %{
    "issues" => %{"provider" => "memory"},
    "repositories" => [%{"key" => "web"}],
    "execution" => %{"harnesses" => %{"codex" => %{"command" => "codex app-server"}, "claude" => %{"command" => "claude", "small_model" => %{"anthropic" => "haiku"}}}},
    "runs" => %{"default" => %{"harness" => "codex", "provider" => "openai", "model" => "gpt-test"}}
  }

  @junctions ~w(grooming after_coding after_qa_fail after_qa_blocked after_rework after_run_failed before_merge message sub_ticket_ended final_check child_message)

  test "is off, at every junction, for three minutes, when the section is missing" do
    assert {:ok, %{conductor: conductor}} = SystemSchema.parse(@base)
    assert %Schema.Conductor{enabled: false, junctions: @junctions, timeout_ms: 180_000} = conductor
    assert %{grooming_timeout_ms: 600_000, final_check_rounds: 3} = conductor
    assert Schema.Conductor.junctions() == @junctions
  end

  test "Grooming gets ten minutes and the final check 3 rounds by default, and neither may be 0" do
    assert {:ok, %{conductor: %{grooming_timeout_ms: 900_000, final_check_rounds: 1}}} =
             SystemSchema.parse(Map.put(@base, "conductor", %{"grooming_timeout_ms" => 900_000, "final_check_rounds" => 1}))

    assert {:error, {:invalid_symphony_config, "conductor.grooming_timeout_ms must be greater than 0"}} =
             SystemSchema.parse(Map.put(@base, "conductor", %{"grooming_timeout_ms" => 0}))

    assert {:error, {:invalid_symphony_config, "conductor.final_check_rounds must be greater than 0"}} =
             SystemSchema.parse(Map.put(@base, "conductor", %{"final_check_rounds" => 0}))
  end

  test "a file that lists its junctions runs the Conductor only at those, the new ones too" do
    assert {:ok, %{conductor: %{junctions: ["grooming", "message"]}}} = SystemSchema.parse(Map.put(@base, "conductor", %{"junctions" => ["grooming", "message"]}))
  end

  test "reads the section, and refuses an unknown key, an unknown junction or a timeout of 0" do
    assert {:ok, %{conductor: %{enabled: true, junctions: ["before_merge"], timeout_ms: 60_000}}} =
             SystemSchema.parse(Map.put(@base, "conductor", %{"enabled" => true, "junctions" => ["before_merge"], "timeout_ms" => 60_000}))

    assert {:ok, %{conductor: %{junctions: []}}} = SystemSchema.parse(Map.put(@base, "conductor", %{"junctions" => []}))

    assert {:error, {:invalid_symphony_config, "unknown symphony.yml key `conductor.model`"}} =
             SystemSchema.parse(Map.put(@base, "conductor", %{"model" => "x"}))

    assert {:error, {:invalid_symphony_config, message}} = SystemSchema.parse(Map.put(@base, "conductor", %{"junctions" => ["whenever"]}))
    assert message =~ "conductor.junctions must name only grooming, after_coding"

    assert {:error, {:invalid_symphony_config, "conductor.timeout_ms must be greater than 0"}} =
             SystemSchema.parse(Map.put(@base, "conductor", %{"timeout_ms" => 0}))
  end

  test "files tickets, at most 2 per ticket, by default, and refuses a negative limit" do
    assert {:ok, %{conductor: %{file_tickets: true, max_filed_tickets: 2}}} = SystemSchema.parse(@base)

    assert {:ok, %{conductor: %{file_tickets: false, max_filed_tickets: 0}}} =
             SystemSchema.parse(Map.put(@base, "conductor", %{"file_tickets" => false, "max_filed_tickets" => 0}))

    assert {:error, {:invalid_symphony_config, "conductor.max_filed_tickets must be greater than or equal to 0"}} =
             SystemSchema.parse(Map.put(@base, "conductor", %{"max_filed_tickets" => -1}))
  end

  test "the watch is off by default, and refuses an unknown key or a limit of 0" do
    assert {:ok, %{conductor: %{watch: watch}}} = SystemSchema.parse(@base)

    assert watch == %Schema.Conductor.Watch{
             enabled: false,
             run_minutes: 30,
             run_tokens: 30_000_000,
             min_interval_minutes: 10,
             max_turns_per_run: 3,
             allow_stop: false
           }

    assert {:ok, %{conductor: %{watch: %{enabled: true, allow_stop: true, max_turns_per_run: 1}}}} =
             SystemSchema.parse(Map.put(@base, "conductor", %{"watch" => %{"enabled" => true, "allow_stop" => true, "max_turns_per_run" => 1}}))

    assert {:error, {:invalid_symphony_config, "unknown symphony.yml key `conductor.watch.every`"}} =
             SystemSchema.parse(Map.put(@base, "conductor", %{"watch" => %{"every" => 1}}))

    assert {:error, {:invalid_symphony_config, "conductor.watch.max_turns_per_run must be greater than 0"}} =
             SystemSchema.parse(Map.put(@base, "conductor", %{"watch" => %{"max_turns_per_run" => 0}}))
  end

  test "its keys are symphony.yml settings, which the macOS app must edit" do
    keys = SystemSchema.operator_key_paths()

    watch = ~w(enabled run_minutes run_tokens min_interval_minutes max_turns_per_run allow_stop) |> Enum.map(&("conductor.watch." <> &1))

    for key <- ~w(conductor.enabled conductor.junctions conductor.timeout_ms conductor.grooming_timeout_ms conductor.final_check_rounds conductor.file_tickets conductor.max_filed_tickets) ++ watch,
        do: assert(key in keys)

    refute "phases.conductor.steps" in keys
  end

  test "runs.conductor picks the turn's harness, provider and model, else runs.default" do
    harnesses = %{"codex" => %{command: "codex app-server", small_model: %{}}, "claude" => %{command: "claude", small_model: %{"anthropic" => "haiku"}}}

    assert {:ok, %{kind: :conductor, harness: "codex", model: "gpt-test"}} = Runs.resolve(nil, @base["runs"], harnesses, "conductor")

    runs = Map.put(@base["runs"], "conductor", %{"harness" => "claude", "provider" => "anthropic", "model" => "claude-opus-5-5", "effort" => "high"})
    assert {:ok, %{kind: :conductor, harness: "claude", model: "claude-opus-5-5", effort: "high"}} = Runs.resolve(nil, runs, harnesses, "conductor")
    assert {:ok, _system} = SystemSchema.parse(Map.put(@base, "runs", runs))
  end
end
