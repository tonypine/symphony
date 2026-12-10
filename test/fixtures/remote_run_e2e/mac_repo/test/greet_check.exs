defmodule GreetTest do
  use ExUnit.Case

  test "greets the world" do
    assert Greet.hello() == ~s({"greeting":"Hello, world!"})
  end
end
