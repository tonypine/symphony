defmodule SymphonyElixir.Runner.GitTest do
  # Pushes in parts are driven against Symphony's git endpoint in
  # `SymphonyElixir.RemoteRuns.GitEndpointTest` ("Cloudflare's limits on a push").
  use ExUnit.Case, async: false

  alias SymphonyElixir.Runner.Git

  test "the run token is read from the runner's environment, nil when the host agent put none" do
    previous = System.get_env("SYMPHONY_RUN_TOKEN")
    on_exit(fn -> if previous, do: System.put_env("SYMPHONY_RUN_TOKEN", previous), else: System.delete_env("SYMPHONY_RUN_TOKEN") end)

    System.put_env("SYMPHONY_RUN_TOKEN", "token-1")
    assert Git.run_token_from_environment() == "token-1"
    System.delete_env("SYMPHONY_RUN_TOKEN")
    assert Git.run_token_from_environment() == nil
  end
end
