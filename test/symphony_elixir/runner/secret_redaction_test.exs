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
    # A value JSON cannot write is looked for as it is.
    assert SecretRedaction.redact("key=" <> <<255>> <> "tok-123456", values(%{"BYTES" => <<255>> <> "tok-123456"})) == "key=[redacted]"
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

  test "a file that is not text goes as it is, and is refused when it holds a value; a text goes without it" do
    values = values(%{"TOKEN" => "tok-123456"})
    picture = <<0x89, "PNG\r\n", 0x1A, "\n">>

    for start <- [picture, "%PDF-1.7\n", "PK" <> <<3, 4, 0, 0>>, <<255, 254>>] do
      assert SecretRedaction.redact_file(start <> "seen", values) == {:ok, start <> "seen"}
      assert {:error, "it holds the value of one of the run's secrets, which cannot be taken out" <> _} = SecretRedaction.redact_file(start <> "tok-123456", values)
    end

    assert SecretRedaction.redact_file("é: tok-123456", values) == {:ok, "é: [redacted]"}
  end

  test "a secret too short to look for is left in a text, and named" do
    held = %{"FLAG" => " true\n", "TOKEN" => "tok-123456", "EMPTY" => "\n"}
    assert SecretRedaction.redact("true: tok-123456", values(held)) == "true: [redacted]"
    assert SecretRedaction.too_short(["FLAG", "TOKEN", "EMPTY", "NONE", "FLAG"], &held[&1]) == ["FLAG"]
  end
end
