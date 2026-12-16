defmodule SymphonyElixir.MachinePlatform do
  @moduledoc """
  Which platform the machine this process runs on is, as a repository's manifest names them in an
  entry's `hosts`: what the step list, `run_tests` and `run_checks` pick the entries that run here
  by. The manifest's own `toolchain.host` says where its runs may go, never where one is.
  """

  @type t :: :linux | :macos

  @doc "This machine's platform (`os_type`: `:os.type/0` by default)."
  @spec current({atom(), atom()}) :: t()
  def current(os_type \\ :os.type()), do: if(os_type == {:unix, :darwin}, do: :macos, else: :linux)
end
