defmodule SymphonyElixirWeb.Plugs.RefusedUploadTest do
  use SymphonyElixir.TestSupport

  import Plug.Test

  alias SymphonyElixirWeb.Endpoint
  alias SymphonyElixirWeb.Plugs.RefusedUpload

  @upload_bytes 20_000_000

  setup do
    config = Application.get_env(:symphony_elixir, Endpoint, [])
    Application.put_env(:symphony_elixir, Endpoint, Keyword.merge(config, server: false, secret_key_base: String.duplicate("s", 64)))
    start_supervised!({Endpoint, []})
    :ok
  end

  test "a refused upload is received whole before its answer, on a route Symphony no longer has and with a token that opens nothing" do
    server = start_supervised!({Bandit, plug: Endpoint, port: 0, ip: :loopback, startup_log: false})
    {:ok, {_ip, port}} = ThousandIsland.listener_info(server)

    assert upload(port, "/run-api/run-1/gallery_base_pictures/key/1") =~ ~r/^HTTP\/1.1 404 .*^connection: close/ms
    assert upload(port, "/run-api/run-1/saved_work/commits.bundle") =~ ~r/^HTTP\/1.1 401 .*^connection: close/ms
  end

  test "a refused request with no body left keeps its connection, on which the next is answered" do
    server = start_supervised!({Bandit, plug: Endpoint, port: 0, ip: :loopback, startup_log: false})
    {:ok, {_ip, port}} = ThousandIsland.listener_info(server)
    {:ok, socket} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])

    for _request <- 1..2 do
      :ok = :gen_tcp.send(socket, "GET /run-api/run-1/path_unlocks HTTP/1.1\r\nhost: localhost\r\n\r\n")
      assert {:ok, "HTTP/1.1 401" <> _rest} = :gen_tcp.recv(socket, 0, 5_000)
    end
  end

  test "a sender that goes away in the middle of a refused upload leaves the server answering others" do
    assert RefusedUpload.init([]) == []
    server = start_supervised!({Bandit, plug: Endpoint, port: 0, ip: :loopback, startup_log: false})
    {:ok, {_ip, port}} = ThousandIsland.listener_info(server)

    {:ok, socket} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])
    head = "PUT /run-api/run-1/none HTTP/1.1\r\nhost: localhost\r\ncontent-type: application/octet-stream\r\ncontent-length: #{@upload_bytes}\r\n\r\n"
    :ok = :gen_tcp.send(socket, [head, :binary.copy("0", 3_000_000)])
    :ok = :gen_tcp.close(socket)

    assert upload(port, "/run-api/run-1/none") =~ "HTTP/1.1 404"
  end

  test "no more is received than one request may carry, an HTTP/2 answer waits for nothing, nor does another path's" do
    Application.put_env(:symphony_elixir, :transfer_body_max_bytes, 2_000_000)
    on_exit(fn -> Application.delete_env(:symphony_elixir, :transfer_body_max_bytes) end)

    assert left_unread("/run-api/run-1/none") in 1..(@upload_bytes - 2_000_000)
    assert left_unread("/run-api/run-1/none", :"HTTP/2") == @upload_bytes
    assert left_unread("/none") == @upload_bytes
  end

  # What a sender that reads its answer only after its whole body went out is answered.
  defp upload(port, path) do
    {:ok, socket} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])
    head = "PUT #{path} HTTP/1.1\r\nhost: localhost\r\ncontent-type: application/octet-stream\r\ncontent-length: #{@upload_bytes}\r\n\r\n"
    assert :ok = :gen_tcp.send(socket, head)
    piece = :binary.copy("0", 1_000_000)
    for _piece <- 1..div(@upload_bytes, 1_000_000), do: assert(:ok = :gen_tcp.send(socket, piece))
    {:ok, answer} = :gen_tcp.recv(socket, 0, 5_000)
    :gen_tcp.close(socket)
    answer
  end

  # The bytes of the body still unread as the answer goes out.
  defp left_unread(path, protocol \\ :"HTTP/1.1") do
    test = self()

    answered =
      :put
      |> conn(path, :binary.copy("0", @upload_bytes))
      |> put_http_protocol(protocol)
      |> Plug.Conn.put_req_header("content-type", "application/octet-stream")
      |> Plug.Conn.register_before_send(fn conn ->
        send(test, {:left_unread, unread_bytes(conn, 0)})
        conn
      end)
      |> Endpoint.call([])

    assert answered.status in [401, 404]
    assert_received {:left_unread, bytes}
    bytes
  end

  defp unread_bytes(conn, bytes) do
    case Plug.Conn.read_body(conn) do
      {:more, data, conn} -> unread_bytes(conn, bytes + byte_size(data))
      {:ok, data, _conn} -> bytes + byte_size(data)
    end
  end
end
