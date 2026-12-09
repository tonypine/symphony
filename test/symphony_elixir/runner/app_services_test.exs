defmodule SymphonyElixir.Runner.AppServicesTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.RepoManifest
  alias SymphonyElixir.RepoManifest.Product
  alias SymphonyElixir.RepoManifest.Product.App
  alias SymphonyElixir.Runner.{AgentSocket, AppServices}

  setup do
    root = Path.join("/tmp", "svc-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf(root) end)
    %{socket: Path.join(root, "agent.sock")}
  end

  # A host agent on `socket` that tells the test each request (its line and body) and answers it
  # with `answer`, one request per answer.
  defp serve(socket, answers) do
    File.rm(socket)
    {:ok, listener} = :gen_tcp.listen(0, [:binary, ifaddr: {:local, socket}, active: false])
    test = self()

    acceptor =
      spawn_link(fn ->
        for answer <- answers do
          {:ok, connection} = :gen_tcp.accept(listener)
          send(test, {:request, read_request(connection, "")})
          :ok = :gen_tcp.send(connection, answer)
          :gen_tcp.close(connection)
        end
      end)

    :ok = :gen_tcp.controlling_process(listener, acceptor)
  end

  defp read_request(connection, buffer) do
    with [head, body] <- :binary.split(buffer, "\r\n\r\n"),
         [_line, length] <- Regex.run(~r/Content-Length: (\d+)/, head),
         true <- byte_size(body) >= String.to_integer(length) do
      %{line: head |> String.split("\r\n") |> hd(), body: if(body == "", do: nil, else: Jason.decode!(body))}
    else
      _incomplete ->
        {:ok, data} = :gen_tcp.recv(connection, 0)
        read_request(connection, buffer <> data)
    end
  end

  defp product(name, services), do: %Product{name: name, kind: :backend, path: ".", platform: :web, app: %App{services: services}}

  test "the services the products' apps name, once each, each its image at the manifest's version and open to the app" do
    manifest = %RepoManifest{
      version: 6,
      products: [product("Api", ["postgres", "redis", "sqlite"]), product("Web", ["redis", "mongodb", "acme/search"]), %Product{name: "Lib", kind: :library, path: "."}],
      raw: %{
        "services" => [
          %{"name" => "postgres", "version" => "16"},
          # A port the repository maps on its CI host is not the container's: a known image keeps its own.
          %{"name" => "mongodb", "version" => "7", "port" => 27_018},
          %{"name" => "acme/search", "port" => 7700}
        ]
      }
    }

    assert AppServices.needed(manifest) == [
             %{name: "postgres", image: "postgres:16", env: %{"POSTGRES_HOST_AUTH_METHOD" => "trust"}, port: 5432},
             %{name: "redis", image: "redis:latest", env: %{}, port: 6379},
             %{name: "mongodb", image: "mongo:7", env: %{}, port: 27_017},
             %{name: "search", image: "acme/search:latest", env: %{}, port: 7700}
           ]

    assert [%{name: "spicedb"} = unknown] = AppServices.needed(%RepoManifest{version: 6, products: [product("Api", ["authzed/spicedb"])]})
    refute Map.has_key?(unknown, :port)

    assert AppServices.needed(%RepoManifest{version: 6, products: [product("Api", [])]}) == []
  end

  test "start asks the host agent for the pass's services, and stop removes them", context do
    services = [%{name: "postgres", image: "postgres:16", env: %{"POSTGRES_HOST_AUTH_METHOD" => "trust"}}]
    serve(context.socket, ["HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n", "HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n"])

    assert AppServices.start(context.socket, services, "run-1") == :ok
    assert_received {:request, %{line: "POST /run/app-services HTTP/1.1", body: body}}
    assert body == %{"pass_id" => "run-1", "services" => [%{"name" => "postgres", "image" => "postgres:16", "env" => %{"POSTGRES_HOST_AUTH_METHOD" => "trust"}}]}

    assert AppServices.stop(context.socket, "run-1") == :ok
    assert_received {:request, %{line: "DELETE /run/app-services?pass=run-1 HTTP/1.1", body: nil}}

    # None to start asks nothing.
    assert AppServices.start(context.socket, [], "run-1") == :ok
  end

  test "a host that cannot start or remove them, or no host agent, is the fault's words", context do
    services = [%{name: "postgres", image: "postgres:16", env: %{}}]
    refusal = "app.services need a Linux host: this host starts no service containers\n"
    serve(context.socket, ["HTTP/1.1 501 Not Implemented\r\nContent-Length: #{byte_size(refusal)}\r\n\r\n#{refusal}", "HTTP/1.1 502 Bad Gateway\r\nContent-Length: 4\r\n\r\ngone"])

    assert AppServices.start(context.socket, services, "run-1") ==
             {:error, "the host could not start the app services postgres (501): app.services need a Linux host: this host starts no service containers"}

    assert AppServices.stop(context.socket, "run-1") == {:error, "the host could not remove the app services (502): gone"}

    assert {:error, "the app services postgres could not be asked for: this sandbox has no host agent socket"} = AppServices.start(nil, services, "run-1")
    assert {:error, "the app services could not be removed: the host agent's socket " <> _rest} = AppServices.stop(Path.join("/tmp", "no-such.sock"), "run-1")
  end

  test "an agent that closes before answering is named as such", context do
    File.rm(context.socket)
    {:ok, listener} = :gen_tcp.listen(0, [:binary, ifaddr: {:local, context.socket}, active: false])

    acceptor =
      spawn_link(fn ->
        {:ok, connection} = :gen_tcp.accept(listener)
        {:ok, _request} = :gen_tcp.recv(connection, 0)
        :gen_tcp.close(connection)
      end)

    :ok = :gen_tcp.controlling_process(listener, acceptor)
    assert {:error, "the app services could not be removed: {:relay_unanswered, :closed}"} = AppServices.stop(context.socket, "run-1")
  end

  test "an answer's body is read as far as its Content-Length, however it comes", context do
    File.rm(context.socket)
    {:ok, listener} = :gen_tcp.listen(0, [:binary, ifaddr: {:local, context.socket}, active: false])

    acceptor =
      spawn_link(fn ->
        {:ok, connection} = :gen_tcp.accept(listener)
        {:ok, _request} = :gen_tcp.recv(connection, 0)
        :ok = :gen_tcp.send(connection, "HTTP/1.1 400 Bad Request\r\nContent-Length: 11\r\n\r\nhello")
        Process.sleep(20)
        :ok = :gen_tcp.send(connection, " world")
        :gen_tcp.close(connection)
      end)

    :ok = :gen_tcp.controlling_process(listener, acceptor)
    assert AgentSocket.request(context.socket, "GET", "/x", nil) == {:ok, 400, "hello world"}
  end

  test "a body cut short is what came", context do
    File.rm(context.socket)
    {:ok, listener} = :gen_tcp.listen(0, [:binary, ifaddr: {:local, context.socket}, active: false])

    acceptor =
      spawn_link(fn ->
        {:ok, connection} = :gen_tcp.accept(listener)
        {:ok, _request} = :gen_tcp.recv(connection, 0)
        :ok = :gen_tcp.send(connection, "HTTP/1.1 400 Bad Request\r\nContent-Length: 50\r\n\r\nhalf")
        :gen_tcp.close(connection)
      end)

    :ok = :gen_tcp.controlling_process(listener, acceptor)
    assert AgentSocket.request(context.socket, "GET", "/x", %{"a" => 1}) == {:ok, 400, "half"}
  end

  test "a request waits for the agent as long as its own bound, past which it is unanswered", context do
    File.rm(context.socket)
    {:ok, listener} = :gen_tcp.listen(0, [:binary, ifaddr: {:local, context.socket}, active: false])

    acceptor =
      spawn_link(fn ->
        {:ok, connection} = :gen_tcp.accept(listener)
        {:ok, _request} = :gen_tcp.recv(connection, 0)
        Process.sleep(200)
        :gen_tcp.close(connection)
      end)

    :ok = :gen_tcp.controlling_process(listener, acceptor)
    assert AgentSocket.request(context.socket, "POST", "/x", %{}, timeout_ms: 20) == {:error, {:relay_unanswered, :timeout}}
  end
end
