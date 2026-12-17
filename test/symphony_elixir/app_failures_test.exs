defmodule SymphonyElixir.AppFailuresTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.AppFailures

  test "a supervisor that gives up is told with the child that failed and why" do
    Process.flag(:trap_exit, true)
    child = %{id: :broken_child, start: {Agent, :start_link, [fn -> :ok end, [name: __MODULE__]]}}
    {:ok, supervisor} = Supervisor.start_link([child], strategy: :one_for_one, max_restarts: 0)
    Process.exit(Process.whereis(__MODULE__), :broke_on_purpose)
    assert_receive {:EXIT, ^supervisor, :shutdown}

    said = AppFailures.said()
    assert said =~ ~r/child_terminated :broken_child .*:broke_on_purpose/
    assert said =~ ~r/shutdown :broken_child .*:reached_max_restart_intensity/
  end
end
