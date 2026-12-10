defmodule Greet.MixProject do
  use Mix.Project

  def project, do: [app: :greet, version: "0.1.0", elixir: "~> 1.19", deps: [{:jason, "~> 1.4"}]]

  def application, do: []
end
