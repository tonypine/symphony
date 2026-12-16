defmodule SymphonyElixir.Runner.SecretRedactionTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.Runner.SecretRedaction

  test "a value is taken out as it is and as JSON writes it, the longer of two first, and one no one holds is none" do
    held = %{"SHORT" => "abc", "LONG" => "abc-def", "KEY" => "line 1\nline 2", "EMPTY" => "", "BYTES" => <<255, 1>>}
    values = SecretRedaction.values(["SHORT", "LONG", "KEY", "EMPTY", "BYTES", "NONE"], &held[&1])

    assert SecretRedaction.redact("abc-def, abc", values) == "[redacted], [redacted]"
    assert SecretRedaction.redact(held["KEY"] <> Jason.encode!(held["KEY"]), values) == ~s([redacted]"[redacted]")
    assert SecretRedaction.redact(<<0, 255, 1, 0>>, values) == <<0, "[redacted]", 0>>
    assert SecretRedaction.redact("nothing", SecretRedaction.values(["NONE"], &held[&1])) == "nothing"
  end
end
