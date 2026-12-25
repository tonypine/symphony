defmodule SymphonyElixir.Runner.SteersTest do
  use ExUnit.Case, async: false

  alias SymphonyElixir.Runner.Steers

  test "the runner's own queue takes a steer and hands every waiting one to the next agent turn, once" do
    start_supervised!({Steers, []})

    :ok = Steers.deliver("Use the fixture.", nil)
    :ok = Steers.deliver("The build step failed on the lockfile.", "build")

    assert Steers.waiting(Steers) == [
             %{text: "Use the fixture.", failed_step: nil},
             %{text: "The build step failed on the lockfile.", failed_step: "build"}
           ]

    assert [%{text: "Use the fixture."}, %{failed_step: "build"}] = Steers.take()
    assert Steers.take() == []
  end
end
