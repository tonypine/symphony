defmodule SymphonyElixir.Infrastructure.ClaudeLogin.OutputTest do
  # Built from what Claude Code 2.1.335 printed for `claude setup-token` in a 400-column terminal
  # (test/support/fixtures/claude_setup_token/2.1.335): the start and a refused code are recorded,
  # with the URL's login id replaced; the success screen is built from the binary's strings, its
  # token fake.
  use ExUnit.Case, async: true

  alias SymphonyElixir.Infrastructure.ClaudeLogin.Output

  @fixtures Path.expand("../../../support/fixtures/claude_setup_token/2.1.335", __DIR__)
  @fake_token "sk-ant-oat01-FAKE_fake-FAKE_fake-0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ_fake-FAKE"

  defp printed(name), do: File.read!(Path.join(@fixtures, name))

  test "the start: the address from the terminal hyperlink, and the prompt for the code" do
    start = printed("start.txt")

    assert Output.authorization_url(start) == "https://claude.ai/oauth/authorize?FAKEopaqueLoginId0123456789abcdefFAKEopaque"
    assert Output.asks_for_code?(start)
    assert Output.token(start) == nil
    assert Output.failure(start) == nil
    assert Output.text(start) =~ "This will guide you through long-lived (1-year) auth token setup"
  end

  test "nothing before the address and the prompt are printed" do
    start = printed("start.txt")
    {before_url, _rest} = :binary.split(start, "\e]8;") |> List.to_tuple()

    assert Output.authorization_url(before_url) == nil
    refute Output.asks_for_code?(before_url)
  end

  test "the address from the text when the terminal draws no hyperlink" do
    assert Output.authorization_url("Use the URL\e[13Gbelow\r\n\e[38;5;246mhttps://claude.ai/oauth/authorize?abc_DEF-1\e[39m\r\n") ==
             "https://claude.ai/oauth/authorize?abc_DEF-1"
  end

  test "a refused code: the CLI's own words" do
    assert Output.failure(printed("wrong_code.txt")) ==
             "That code wasn't accepted. It may be incomplete, expired, already used, or from an earlier sign-in attempt. Sign in again to get a new code."

    assert Output.token(printed("wrong_code.txt")) == nil
  end

  test "a failure line is read once it ends" do
    whole = printed("wrong_code.txt")
    {line_start, _rest} = :binary.split(whole, "Sign in again") |> List.to_tuple()

    assert Output.failure(line_start) == nil
  end

  test "the token, once whole" do
    success = printed("success.txt")
    assert Output.token(success) == @fake_token
    assert Output.failure(success) == nil

    # A read that ends inside the token takes none of it.
    {head, _rest} = :binary.split(success, "_fake-FAKE\e") |> List.to_tuple()
    assert Output.token(head) == nil
    assert Output.token(head <> "_fake-FAKE") == nil
    assert Output.token(head <> "_fake-FAKE\e[39m") == @fake_token
  end

  test "column moves read as spaces, other escapes as nothing" do
    assert Output.text("\e7\e[1mPaste\e[8Gcode\e[13Ghere\e[22m\r\r\n\e]8;;x\a\e8") == "Paste code here\n"
  end
end
