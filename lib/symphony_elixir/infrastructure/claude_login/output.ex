defmodule SymphonyElixir.Infrastructure.ClaudeLogin.Output do
  @moduledoc """
  What `claude setup-token` prints in the pseudo-terminal Symphony starts it in
  (`SymphonyElixir.Infrastructure.ClaudeLogin`), read from everything it printed so far: the only
  module that reads the CLI's lines. Its tests are built from the output recorded of Claude Code
  2.1.335 (`test/support/fixtures/claude_setup_token/`).

  The CLI draws its screen with Ink: words are placed with cursor moves (`ESC [ <column> G`) rather
  than spaces, and the address is a terminal hyperlink (`ESC ] 8 ; ; <url> BEL`) as well as text.
  `text/1` turns a column move into a space and drops every other escape; the address is read from
  the hyperlink first, from the text otherwise.

  The token (`sk-ant-oat…`) is read only once a character that cannot be part of it follows it, so
  a token split across two reads of the terminal is never taken in part. Nothing here logs.
  """

  @authorization_link ~r/\e\]8;[^;\a\e]*;(https:\/\/[^\a\e\s]+\/oauth\/authorize\?[^\a\e\s]+)(?:\a|\e\\)/
  @authorization_text ~r/https:\/\/\S+\/oauth\/authorize\?\S+/
  @code_prompt "Paste code here"
  @token ~r/(sk-ant-oat\d+-[A-Za-z0-9_-]+)[^A-Za-z0-9_-]/
  # The CLI marks a failure with a cross; the sign-in's own say "OAuth error: <why>". The line is
  # read once it ends, never while it is still being drawn.
  @failure ~r/✘\s*(?:OAuth error:\s*)?([^\n]+)\n/u

  @doc "The printed screen as plain text: a column move is a space, every other escape is dropped."
  @spec text(binary()) :: String.t()
  def text(printed) when is_binary(printed) do
    printed
    |> String.replace(~r/\e\][^\a\e]*(?:\a|\e\\)/, "")
    |> String.replace(~r/\e\[\d*G/, " ")
    |> String.replace(~r/\e\[[0-9;?<>=]*[A-Za-z]/, "")
    |> String.replace(~r/\e[78=>]/, "")
    |> String.replace("\r", "")
  end

  @doc "The address the person opens to sign in, once printed; nil before."
  @spec authorization_url(binary()) :: String.t() | nil
  def authorization_url(printed) when is_binary(printed) do
    case Regex.run(@authorization_link, printed, capture: :all_but_first) do
      [url] -> url
      nil -> with [url] <- Regex.run(@authorization_text, text(printed)), do: url
    end
  end

  @doc "Whether the CLI asks for the code shown after the sign-in."
  @spec asks_for_code?(binary()) :: boolean()
  def asks_for_code?(printed) when is_binary(printed), do: String.contains?(text(printed), @code_prompt)

  @doc "The long-lived token the CLI printed once the sign-in finished; nil before it is whole."
  @spec token(binary()) :: String.t() | nil
  def token(printed) when is_binary(printed) do
    case Regex.run(@token, printed, capture: :all_but_first) do
      [token] -> token
      nil -> nil
    end
  end

  @doc "Why the sign-in failed, as the CLI says it; nil while it has not."
  @spec failure(binary()) :: String.t() | nil
  def failure(printed) when is_binary(printed) do
    case Regex.run(@failure, text(printed), capture: :all_but_first) do
      [why] -> String.trim(why)
      nil -> nil
    end
  end
end
