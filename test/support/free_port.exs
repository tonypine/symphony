defmodule SymphonyElixir.FreePort do
  @moduledoc """
  A TCP port nothing listens on, for a server a test starts later. It is below the ports the system picks by itself (from
  32768 on Linux, 49152 on macOS), for a listener on port 0 as for the near end of a connection, so nothing that asks
  for any port takes it before the test's server does.
  """

  @ports 20_000..29_999

  @spec pick() :: :inet.port_number()
  def pick do
    port = Enum.random(@ports)

    case :gen_tcp.listen(port, ip: {127, 0, 0, 1}) do
      {:ok, listener} ->
        :ok = :gen_tcp.close(listener)
        port

      {:error, _taken} ->
        pick()
    end
  end
end
