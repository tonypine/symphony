defmodule Greet do
  @moduledoc "Greets a name, as JSON."
  def hello(name \\ "world"), do: Jason.encode!(%{greeting: "Hello, #{name}!"})
end
