defmodule SymphonyElixir.ClaudeTokenTest do
  use ExUnit.Case, async: false

  alias SymphonyElixir.{ClaudeToken, Paths}

  setup do
    File.mkdir_p!(Path.dirname(Paths.claude_token_file()))
    File.rm(Paths.claude_token_file())
    on_exit(fn -> File.rm(Paths.claude_token_file()) end)
  end

  test "names the credential Claude Code reads its token from" do
    assert ClaudeToken.credential_name() == "CLAUDE_CODE_OAUTH_TOKEN"
  end

  test "a missing or blank file is no token" do
    assert ClaudeToken.read() == nil
    refute ClaudeToken.present?()

    File.write!(Paths.claude_token_file(), " \n")
    assert ClaudeToken.read() == nil
    refute ClaudeToken.present?()
  end

  test "the file's content, trimmed, is read each time" do
    File.write!(Paths.claude_token_file(), "\n sk-ant-oat01-fake \n")
    assert ClaudeToken.read() == "sk-ant-oat01-fake"
    assert ClaudeToken.present?()

    File.write!(Paths.claude_token_file(), "sk-ant-oat01-fake-2")
    assert ClaudeToken.read() == "sk-ant-oat01-fake-2"
  end
end
