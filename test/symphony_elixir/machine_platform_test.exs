defmodule SymphonyElixir.MachinePlatformTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.MachinePlatform

  test "a Mac is macos and any other machine linux, this one by default" do
    assert MachinePlatform.current({:unix, :darwin}) == :macos
    assert MachinePlatform.current({:unix, :linux}) == :linux
    assert MachinePlatform.current() == MachinePlatform.current(:os.type())
  end
end
