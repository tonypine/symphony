defmodule Greet.MixProject do
  use Mix.Project

  # Its tests are *_check.exs, not *_test.exs: this fixture lives in Symphony's own test/ folder,
  # whose mix test would otherwise take them for Symphony's.
  def project do
    [app: :greet, version: "0.1.0", elixir: "~> 1.19", deps: [{:jason, "~> 1.4"}], test_load_filters: [~r/_check\.exs$/]]
  end

  def application, do: []
end
