defmodule SymphonyElixir.Infrastructure.ReachabilityTest do
  # The resolver and the request's plug are in the app's environment.
  use ExUnit.Case, async: false

  alias SymphonyElixir.Infrastructure.Reachability

  setup do
    previous = Application.get_env(:symphony_elixir, :address)
    on_exit(fn -> if previous, do: Application.put_env(:symphony_elixir, :address, previous), else: Application.delete_env(:symphony_elixir, :address) end)
    :ok
  end

  defp answer(resolved, plug) do
    test = self()

    resolve = fn hostname ->
      send(test, {:resolved, hostname})
      resolved
    end

    Application.put_env(:symphony_elixir, :address, reachability: [resolve: resolve, req_options: [plug: plug]])
  end

  test "Symphony's health, asked at the address public DNS gives, with the name for TLS and the Host" do
    test = self()

    answer(["203.0.113.7"], fn conn ->
      send(test, {:asked, conn.host, conn.request_path})
      Req.Test.json(conn, %{ok: true})
    end)

    assert Reachability.check("symphony.tp.dev.br") == :ok
    assert_received {:resolved, "symphony.tp.dev.br"}
    assert_received {:asked, "203.0.113.7", "/api/v1/health"}
    assert Reachability.health_path() == "/api/v1/health"
  end

  test "each failure is a sentence" do
    answer([], fn conn -> Req.Test.json(conn, %{ok: true}) end)
    assert Reachability.check("s.tp.dev.br") == {:error, "Public DNS has no address for s.tp.dev.br yet."}

    answer(["203.0.113.7"], fn conn -> conn |> Plug.Conn.put_status(530) |> Req.Test.text("error 1033") end)
    assert Reachability.check("s.tp.dev.br") == {:error, "s.tp.dev.br answered from outside with 530, not Symphony's health."}

    answer(["203.0.113.7"], fn conn -> Req.Test.json(conn, %{ok: false}) end)
    assert Reachability.check("s.tp.dev.br") == {:error, "s.tp.dev.br answered from outside with 200, not Symphony's health."}

    answer(["203.0.113.7"], &Req.Test.transport_error(&1, :econnrefused))
    assert Reachability.check("s.tp.dev.br") == {:error, "s.tp.dev.br couldn't be reached from outside."}

    answer(["203.0.113.7"], fn _conn -> raise "boom" end)
    assert Reachability.check("s.tp.dev.br") == {:error, "s.tp.dev.br couldn't be reached from outside."}
  end

  test "a resolver that doesn't answer gives no address" do
    assert Reachability.resolve("symphony.tp.dev.br", {{127, 0, 0, 1}, 9}) == []
    Application.put_env(:symphony_elixir, :address, reachability: [nameserver: {{127, 0, 0, 1}, 9}])
    assert Reachability.check("symphony.tp.dev.br") == {:error, "Public DNS has no address for symphony.tp.dev.br yet."}
  end
end
