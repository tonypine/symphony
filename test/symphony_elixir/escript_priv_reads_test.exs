defmodule SymphonyElixir.EscriptPrivReadsTest do
  use ExUnit.Case, async: true

  # Symphony ships as an escript, which holds no `priv/` folder: `:code.priv_dir/1` and
  # `Application.app_dir/2` name a path inside the archive, and a file read there fails with
  # `enotdir`. A file of `priv/` that Symphony needs is read when its module is compiled
  # (`@external_resource`). Only a lookup that finds the file elsewhere when `priv/` has none may
  # name the folder at run time.
  @lookups_with_a_fallback %{
    "lib/symphony_elixir/infrastructure/agent_binary.ex" => "the agent binaries, else host_agent/dist",
    "lib/symphony_elixir/infrastructure/runner_tarball.ex" => "the runner tarballs, else _build/runner-dist",
    "lib/symphony_elixir/mcp_server.ex" => "the MCP shim, else the copy embedded at compile time"
  }

  @run_time_priv ~r/:code\.priv_dir\(|Application\.app_dir\(/

  test "no module reads priv/ at run time, but a lookup that falls back when an escript has none" do
    root = Path.expand("../..", __DIR__)

    readers =
      root
      |> Path.join("lib/**/*.ex")
      |> Path.wildcard()
      |> Enum.filter(&(&1 |> File.read!() |> String.match?(@run_time_priv)))
      |> Enum.map(&Path.relative_to(&1, root))
      |> Enum.sort()

    assert readers == @lookups_with_a_fallback |> Map.keys() |> Enum.sort()
  end
end
