defmodule SymphonyElixir.Runner.SecretRedactionTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.Runner.SecretRedaction

  defp values(held), do: SecretRedaction.values(Map.keys(held) ++ ["NONE"], &held[&1])

  test "a value is taken out as it is, and as JSON writes it, in a file that quotes the JSON too; one no one holds is none" do
    quoting = ~s(pass"word\\1)
    values = values(%{"KEY" => quoting, "EMPTY" => ""})
    in_file = Jason.encode!(%{"key" => quoting})

    assert SecretRedaction.redact("key=#{quoting}.", values) == "key=[redacted]."
    assert SecretRedaction.redact(in_file, values) == ~s({"key":"[redacted]"})
    assert SecretRedaction.redact(Jason.encode!(%{"read" => in_file}), values) == Jason.encode!(%{"read" => ~s({"key":"[redacted]"})})
    assert SecretRedaction.redact("nothing", values(%{})) == "nothing"
  end

  test "a value that ends with a line break is taken out where it is printed without it" do
    values = values(%{"TOKEN" => "tok-123456\n", "WINDOWS" => "\twin-123456\r\n"})
    assert SecretRedaction.redact("token=tok-123456 (win-123456)\n", values) == "token=[redacted] ([redacted])\n"
  end

  test "of a value of several lines, each line printed apart is taken out, and the whole as one" do
    key = "-----BEGIN KEY-----\nMIIEvQIBADANBgkq\r\n\n  hkiG9w0BAQEF  \n-----END KEY-----\n"
    values = values(%{"KEY" => key})

    assert SecretRedaction.redact("key: #{key}", values) == "key: [redacted]\n"
    assert SecretRedaction.redact("1| MIIEvQIBADANBgkq\n2| hkiG9w0BAQEF\n", values) == "1| [redacted]\n2| [redacted]\n"
    assert SecretRedaction.redact(Jason.encode!(%{"key" => key}), values) == ~S({"key":"[redacted]\n"})
  end

  test "values that overlap leave no rest of either, and what stands in a value's place is not looked in again" do
    values = values(%{"FIRST" => "abcdefgh", "SECOND" => "efghijkl", "LONGER" => "abcdefgh-1", "WORD" => "redacted"})
    assert SecretRedaction.redact("abcdefghijkl, abcdefgh-1, abcdefgh", values) == "[redacted], [redacted], [redacted]"
  end
end
