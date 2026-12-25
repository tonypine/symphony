defmodule SymphonyElixir.ClaudeCode.SavedOutputHookTest do
  # Runs the hook script the way Claude Code does, with the event as JSON on stdin, against a config
  # folder laid out as Claude Code's own.
  use ExUnit.Case, async: true

  alias SymphonyElixir.ClaudeCode.SavedOutputHook

  @session "39f24918-8034-440f-9be8-a5e3ae08a603"

  setup do
    root = Path.join(System.tmp_dir!(), "saved-output-hook-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf(root) end)
    settings_dir = Path.join(root, "settings")
    project = Path.join(root, "projects/-workspaces-MA-33")
    [{script, contents}] = SavedOutputHook.files(settings_dir)
    write!(script, contents)
    %{root: root, script: script, project: project, copies: Path.join(settings_dir, "tool-results")}
  end

  test "settings run the script with perl after each round of tool calls, whatever the tool" do
    assert %{"PostToolBatch" => [entry]} = SavedOutputHook.settings("/tmp/it's")
    assert entry == %{"hooks" => [%{"type" => "command", "command" => ~S(/usr/bin/perl '/tmp/it'"'"'s/saved-output-hook.pl'), "timeout" => 30}]}
  end

  test "each saved output of the session has one copy, which the agent is told of once", ctx do
    saved = Path.join([ctx.project, @session, "tool-results"])
    first = write!(Path.join(saved, "bj55v8wla.txt"), "long output")
    copy = Path.join(ctx.copies, "bj55v8wla.txt")

    told = told(ctx, @session)
    assert told =~ "#{first}: read #{copy}"
    assert File.read!(copy) == "long output"

    assert told(ctx, @session) == nil

    second = write!(Path.join(saved, "toolu_1.json"), "[]")
    told = told(ctx, @session)
    assert told =~ "#{second}: read #{Path.join(ctx.copies, "toolu_1.json")}"
    refute told =~ "bj55v8wla"
  end

  test "nothing but the session's own saved outputs is copied: no transcript, no other session's or project's, none a link names", ctx do
    write!(Path.join(ctx.project, "#{@session}.jsonl"), "transcript")
    write!(Path.join([ctx.project, @session, "subagents/agent.jsonl"]), "transcript")
    write!(Path.join([ctx.project, "earlier-session/tool-results/a.txt"]), "earlier")
    secret = write!(Path.join(ctx.root, "projects/-other/s/tool-results/b.txt"), "other project's")
    saved = Path.join([ctx.project, @session, "tool-results"])
    write!(Path.join(saved, "nested/c.txt"), "nested")
    File.ln_s!(secret, Path.join(saved, "link.txt"))

    assert told(ctx, @session) == nil
    assert File.ls!(ctx.copies) == []

    # A copy never goes through a link already at its place.
    write!(Path.join(saved, "d.txt"), "mine")
    victim = Path.join(ctx.root, "victim")
    File.ln_s!(victim, Path.join(ctx.copies, "d.txt"))
    assert told(ctx, @session) == nil
    refute File.exists?(victim)
  end

  test "an event that does not name the session's own transcript copies nothing", ctx do
    write!(Path.join([ctx.project, @session, "tool-results/a.txt"]), "long")
    transcript = Path.join(ctx.project, "#{@session}.jsonl")

    for event <- [%{}, %{"session_id" => @session}, %{"session_id" => "..", "transcript_path" => transcript}, %{"session_id" => "other", "transcript_path" => transcript}],
        do: assert(run(ctx.script, Jason.encode!(event)) == {"", 0})

    assert run(ctx.script, "no json") == {"", 0}
    refute File.exists?(ctx.copies)
  end

  defp told(ctx, session) do
    event = %{"hook_event_name" => "PostToolBatch", "session_id" => session, "transcript_path" => Path.join(ctx.project, "#{session}.jsonl")}

    case run(ctx.script, Jason.encode!(event)) do
      {"", 0} -> nil
      {output, 0} -> output |> Jason.decode!() |> get_in(["hookSpecificOutput", "additionalContext"])
    end
  end

  defp run(script, input) do
    event = script <> ".event"
    File.write!(event, input)
    System.cmd("/bin/sh", ["-c", ~S(exec /usr/bin/perl "$0" <"$1"), script, event])
  end

  defp write!(path, text) do
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, text)
    path
  end
end
