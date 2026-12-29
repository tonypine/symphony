defmodule SymphonyElixir.Runner.AppServicesTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.RepoManifest
  alias SymphonyElixir.RepoManifest.Product
  alias SymphonyElixir.RepoManifest.Product.App
  alias SymphonyElixir.Runner.{AgentSocket, AppServices}

  setup do
    root = Path.join(System.tmp_dir!(), "svc-#{System.unique_integer([:positive])}")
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

  defp product(name, services), do: %Product{name: name, kind: :backend, platform: :web, app: %App{services: services}}

  test "the services the products' apps name, once each, each its image at the manifest's version and open to the app" do
    manifest = %RepoManifest{
      version: 6,
      products: [product("Api", ["postgres", "redis", "sqlite"]), product("Web", ["redis", "mongodb", "acme/search"]), %Product{name: "Lib", kind: :library}],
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
             %{name: "postgres", image: "postgres:16", env: %{"POSTGRES_HOST_AUTH_METHOD" => "trust", "POSTGRES_DB" => "tests"}, port: 5432},
             %{name: "redis", image: "redis:latest", env: %{}, port: 6379},
             %{name: "mongodb", image: "mongo:7", env: %{}, port: 27_017},
             %{name: "search", image: "acme/search:latest", env: %{}, port: 7700}
           ]

    assert [%{name: "spicedb"} = unknown] = AppServices.needed(%RepoManifest{version: 6, products: [product("Api", ["authzed/spicedb"])]})
    refute Map.has_key?(unknown, :port)

    assert AppServices.needed(%RepoManifest{version: 6, products: [product("Api", [])]}) == []
  end

  test "a pass's subjects start only their own services and those of the apps they need, never another client's" do
    api = product("Api", ["postgres"])
    web = %{product("Web", ["redis"]) | app: %App{services: ["redis"], needs: ["Api"]}}
    manifest = %RepoManifest{version: 7, products: [api, web, product("Admin", ["mongodb"])], raw: %{}}

    assert manifest |> AppServices.needed(["Web"]) |> Enum.map(& &1.name) == ["postgres", "redis"]
    assert manifest |> AppServices.needed(["Api", "Web"]) |> Enum.map(& &1.name) == ["postgres", "redis"]
    assert AppServices.needed(manifest, ["Nobody"]) == []

    cyclic = %RepoManifest{manifest | products: [%{api | app: %App{services: ["postgres"], needs: ["Web"]}}, web]}
    assert AppServices.needed(cyclic, ["Web"]) == []
    assert manifest |> AppServices.needed() |> Enum.map(& &1.name) == ["postgres", "redis", "mongodb"]
  end

  test "the manifest's services are the catalogue a name is resolved from, then the known names, then an image" do
    manifest = %RepoManifest{
      version: 6,
      products: [],
      raw: %{"services" => [%{"name" => "postgres", "version" => "16"}, %{"name" => "redis"}, %{"name" => "sqlite"}, %{"name" => "acme/search", "port" => 7700}, "junk", %{"name" => 1}]}
    }

    assert AppServices.declared(manifest) == [
             %{name: "postgres", image: "postgres:16", env: %{"POSTGRES_HOST_AUTH_METHOD" => "trust", "POSTGRES_DB" => "tests"}, port: 5432},
             %{name: "redis", image: "redis:latest", env: %{}, port: 6379},
             %{name: "search", image: "acme/search:latest", env: %{}, port: 7700}
           ]

    assert AppServices.declared(nil) == []
    assert AppServices.declared(%RepoManifest{version: 6, products: []}) == []

    # As the manifest declares it; a version asked for, or a tag in the name, is taken over it.
    assert {:ok, %{image: "postgres:16", port: 5432}} = AppServices.named("postgres", %{}, manifest)
    assert {:ok, %{image: "postgres:15"}} = AppServices.named("postgres", %{"version" => "15"}, manifest)
    assert {:ok, %{image: "postgres:14"}} = AppServices.named("postgres:14", %{"version" => "15"}, manifest)
    assert {:ok, %{name: "search", image: "acme/search:latest", port: 7700}} = AppServices.named("acme/search", %{}, manifest)
    # One the manifest declares with no version, and one it does not declare, have the name's own tag.
    assert {:ok, %{image: "redis:7-alpine", port: 6379}} = AppServices.named("redis", %{"version" => " "}, manifest)
    assert {:ok, %{image: "postgres:17-alpine", env: %{"POSTGRES_HOST_AUTH_METHOD" => "trust", "POSTGRES_DB" => "app"}}} = AppServices.named(" postgres ", %{"env" => %{"POSTGRES_DB" => "app"}})
    assert {:ok, %{name: "nats", image: "nats:latest", port: 4222}} = AppServices.named("nats")
    # Any other image is its own, at its last path segment, with the port asked for.
    assert {:ok, %{name: "queue", image: "registry.test:5000/acme/queue:latest", port: 9000}} = AppServices.named("registry.test:5000/acme/queue", %{"port" => 9000})
    assert {:ok, unknown} = AppServices.named("axllent/mailpit:v1")
    assert unknown == %{name: "mailpit", image: "axllent/mailpit:v1", env: %{}}

    assert {:error, "sqlite is a file" <> _rest} = AppServices.named("sqlite")
    assert {:error, "\"\" names no service" <> _rest} = AppServices.named("")
    assert {:error, "\"--privileged\" names no service" <> _rest} = AppServices.named("--privileged")
    assert {:error, "env takes variables" <> _rest} = AppServices.named("redis", %{"env" => %{"A B" => "x"}})
    assert {:error, "env takes variables" <> _rest} = AppServices.named("redis", %{"env" => %{"A" => 1}})
    assert {:error, "env takes variables" <> _rest} = AppServices.named("redis", %{"env" => "A=1"})
  end

  test "a test runner needs the services it names, else the ones the manifest says the tests need, those of some parts only for their files" do
    part = &%{"id" => &1, "kind" => "service", "paths" => [&2], "delivery" => "deploy", "source" => "s"}
    service = &%{"name" => &1, "required_by" => &2, "source" => "s"}

    services = [
      service.("postgres", [%{"stage" => "tests"}, %{"stage" => "qa"}]),
      service.("redis", [%{"stage" => "tests", "parts" => ["api"]}]),
      service.("nats", [%{"stage" => "qa"}]),
      service.("sqlite", [%{"stage" => "tests"}]),
      service.("mongodb", nil)
    ]

    manifest = %RepoManifest{version: 7, products: [], raw: %{"parts" => [part.("api", "apps/api"), part.("site", "apps/site")], "services" => services}}
    needed = fn runner, files -> manifest |> AppServices.list_needed_for_tests(runner, files) |> Enum.map(& &1.name) end

    assert needed.(%{}, ["apps/site/a.test.ts"]) == ["postgres"]
    assert needed.(%{}, ["apps/site/a.test.ts", "apps/api/b.test.ts"]) == ["postgres", "redis"]
    assert needed.(%{}, []) == ["postgres", "redis"]
    assert needed.(%{"services" => ["nats", "sqlite"]}, []) == ["nats"]
    assert needed.(%{"services" => []}, []) == []
  end

  test "a service's clients read its address in the variable of their convention" do
    env = fn name -> name |> AppServices.named() |> elem(1) |> AppServices.connection_env() end

    assert env.("postgres") == %{"DATABASE_URL" => "postgres://postgres@postgres:5432/postgres"}
    assert env.("mysql") == %{"DATABASE_URL" => "mysql://root@mysql:3306/mysql"}
    assert env.("mariadb") == %{"DATABASE_URL" => "mysql://root@mariadb:3306/mysql"}
    assert env.("redis") == %{"REDIS_URL" => "redis://redis:6379"}
    assert env.("valkey") == %{"REDIS_URL" => "redis://valkey:6379"}
    assert env.("mongodb") == %{"MONGODB_URL" => "mongodb://mongodb:27017"}
    assert env.("rabbitmq") == %{"AMQP_URL" => "amqp://rabbitmq:5672"}
    assert env.("nats") == %{"NATS_URL" => "nats://nats:4222"}
    assert env.("mailpit") == %{}
    assert AppServices.address(%{name: "spicedb", image: "authzed/spicedb:latest", env: %{}}) == "spicedb"
  end

  test "the tests have their own place on a server that has places, made as it starts, and share one that has none" do
    named = fn name, options -> name |> AppServices.named(options) |> elem(1) end
    env = fn name -> name |> named.(%{}) |> AppServices.connection_env(:tests) end

    assert env.("postgres") == %{"DATABASE_URL" => "postgres://postgres@postgres:5432/tests"}
    assert env.("mysql") == %{"DATABASE_URL" => "mysql://root@mysql:3306/tests"}
    assert env.("mariadb") == %{"DATABASE_URL" => "mysql://root@mariadb:3306/tests"}
    assert env.("redis") == %{"REDIS_URL" => "redis://redis:6379/1"}
    assert env.("valkey") == %{"REDIS_URL" => "redis://valkey:6379/1"}
    assert env.("mongodb") == %{"MONGODB_URL" => "mongodb://mongodb:27017/tests"}
    assert env.("rabbitmq") == %{"AMQP_URL" => "amqp://rabbitmq:5672"}

    # The database is one the server makes at its start: the one it was told to, else the one it always has.
    for {name, variable} <- [{"postgres", "POSTGRES_DB"}, {"mysql", "MYSQL_DATABASE"}, {"mariadb", "MARIADB_DATABASE"}] do
      assert named.(name, %{}).env[variable] == "tests"
      assert %{"DATABASE_URL" => url} = name |> named.(%{"env" => %{variable => "own"}}) |> AppServices.connection_env(:tests)
      assert String.ends_with?(url, "/own")
    end

    bare = %{name: "postgres", image: "postgres:16", env: %{}, port: 5432}
    assert AppServices.connection_env(bare, :tests) == AppServices.connection_env(bare)
  end

  describe "file-storage" do
    setup context do
      {:ok, file_storage} = AppServices.named("file-storage")
      key_folder = Path.join(Path.dirname(context.socket), "keys")
      options = [key_folder: key_folder, req_options: [plug: {Req.Test, __MODULE__}]]
      %{file_storage: file_storage, key_folder: key_folder, options: options}
    end

    @versitygw "versity/versitygw:v1.12.0@sha256:6c597c8e9f7aa4ea25ebc1c414349949d1b385a08eac84705e1ec2a876bb8158"
    @started "HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n"

    test "is the server Symphony pins, whatever version is asked for, and gives the variables of a deploy", %{file_storage: file_storage} do
      assert %{name: "file-storage", image: @versitygw, port: 7070, env: env} = file_storage
      assert %{"VGW_BACKEND" => "posix", "VGW_BACKEND_ARG" => "/tmp/vgw", "ROOT_ACCESS_KEY_ID" => _id, "ROOT_SECRET_ACCESS_KEY" => _secret} = env

      manifest = %RepoManifest{version: 7, products: [], raw: %{"services" => [%{"name" => "file-storage", "version" => "1"}]}}
      assert AppServices.declared(manifest) == [file_storage]
      assert AppServices.named("file-storage:2", %{"version" => "3"}, manifest) == {:ok, file_storage}

      assert AppServices.connection_env(file_storage) == %{
               "FILE_STORAGE_ENDPOINT" => "http://file-storage:7070",
               "FILE_STORAGE_REGION" => "us-east-1",
               "FILE_STORAGE_BUCKET" => "files",
               "FILE_STORAGE_ACCESS_KEY_ID_FILE" => "/tmp/symphony-file-storage/file_storage_access_key_id",
               "FILE_STORAGE_SECRET_ACCESS_KEY_FILE" => "/tmp/symphony-file-storage/file_storage_secret_access_key"
             }

      assert AppServices.connection_env(file_storage, :tests) == %{AppServices.connection_env(file_storage) | "FILE_STORAGE_BUCKET" => "tests"}

      # Another image that happens to have the name is its own.
      assert {:ok, other} = AppServices.named("acme/file-storage:1")
      assert {other.name, AppServices.connection_env(other)} == {"file-storage", %{}}
    end

    test "has its keys' files, the app's bucket and the tests' once started, and starting it again changes nothing", context do
      %{file_storage: %{env: env} = file_storage, key_folder: key_folder, options: options, socket: socket} = context
      test = self()

      Req.Test.stub(__MODULE__, fn connection ->
        send(test, {:bucket, connection.method, Plug.Conn.request_url(connection), Plug.Conn.get_req_header(connection, "authorization")})

        if Process.put({:made, connection.request_path}, true),
          do: connection |> Plug.Conn.put_status(409) |> Req.Test.text("<Code>BucketAlreadyOwnedByYou</Code>"),
          else: Req.Test.text(connection, "")
      end)

      serve(socket, [@started, @started])
      assert AppServices.start(socket, [file_storage], "run-1", options) == :ok
      assert_received {:bucket, "PUT", "http://file-storage:7070/files", [authorization]}
      assert_received {:bucket, "PUT", "http://file-storage:7070/tests", [_authorization]}
      assert authorization =~ "Credential=#{env["ROOT_ACCESS_KEY_ID"]}/"
      assert authorization =~ "/us-east-1/s3/aws4_request"
      assert File.read!(Path.join(key_folder, "file_storage_access_key_id")) == env["ROOT_ACCESS_KEY_ID"]
      assert File.read!(Path.join(key_folder, "file_storage_secret_access_key")) == env["ROOT_SECRET_ACCESS_KEY"]

      assert AppServices.add(socket, [file_storage], "run-1", 5_000, options) == :ok
      assert_received {:bucket, "PUT", _url, _authorization}
    end

    test "is named with the server's own words when its bucket cannot be created", %{file_storage: file_storage, options: options, socket: socket} do
      Req.Test.stub(__MODULE__, fn connection -> connection |> Plug.Conn.put_status(403) |> Req.Test.text("<Code>SignatureDoesNotMatch</Code>\n") end)
      serve(socket, [@started, @started])
      detail = "app service file-storage started, but its bucket files could not be created (403): <Code>SignatureDoesNotMatch</Code>"
      assert AppServices.start(socket, [file_storage], "run-1", options) == {:error, detail}
      assert AppServices.add(socket, [file_storage], "run-1", 5_000, options) == {:error, {:not_ready, detail}}

      Req.Test.stub(__MODULE__, &Req.Test.transport_error(&1, :econnrefused))
      serve(socket, [@started])
      assert {:error, {:not_ready, detail}} = AppServices.add(socket, [file_storage], "run-1", 5_000, options)
      assert detail =~ "app service file-storage started, but its bucket files could not be created: "
      assert detail =~ "refused"
    end

    test "is named when its keys' files cannot be written, and asked for no bucket", %{file_storage: file_storage, options: options, key_folder: key_folder, socket: socket} do
      File.write!(key_folder, "a file where the folder goes")
      serve(socket, [@started])

      assert {:error, {:not_ready, detail}} = AppServices.add(socket, [file_storage], "run-1", 5_000, options)
      # The system's own reason follows, which differs from one to another.
      assert detail =~ "app service file-storage started, but the files of its keys could not be written in #{key_folder}: "
    end

    test "minio is the same server at MinIO's name, port and default keys, with no variables or bucket, and MinIO's own image is still itself", %{options: options, socket: socket} do
      assert {:ok, %{name: "minio", image: @versitygw, port: 9000, env: env} = minio} = AppServices.named("minio", %{"version" => "latest"})
      assert %{"VGW_PORT" => ":9000", "ROOT_ACCESS_KEY_ID" => "minioadmin", "ROOT_SECRET_ACCESS_KEY" => "minioadmin"} = env
      assert AppServices.connection_env(minio) == %{}
      serve(socket, [@started])
      assert AppServices.start(socket, [minio], "run-1", options) == :ok
      refute File.exists?(options[:key_folder])

      tag = "RELEASE.2025-04-22T22-12-26Z"
      manifest = %RepoManifest{version: 7, products: [], raw: %{"services" => [%{"name" => "minio/minio", "version" => tag, "port" => 9000}]}}
      own = %{name: "minio", image: "minio/minio:#{tag}", env: %{}, port: 9000}
      assert AppServices.declared(manifest) == [own]
      assert AppServices.named("minio/minio:#{tag}", %{"port" => 9000}) == {:ok, own}
      assert AppServices.connection_env(own) == %{}
    end
  end

  test "add asks the host agent to start services beside the running ones, and says how it refused", context do
    services = [%{name: "redis", image: "redis:7-alpine", env: %{}, port: 6379}]
    serve(context.socket, ["HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n", "HTTP/1.1 422 Unprocessable Entity\r\nContent-Length: 7\r\n\r\ndenied\n"])

    assert AppServices.add(context.socket, services, "run-1") == :ok
    assert_received {:request, %{line: "POST /run/app-services HTTP/1.1", body: body}}
    assert body == %{"pass_id" => "run-1", "add" => true, "services" => [%{"name" => "redis", "image" => "redis:7-alpine", "env" => %{}, "port" => 6379}]}

    assert AppServices.add(context.socket, services, "run-1") == {:error, {:refused, 422, "denied"}}
    assert AppServices.add(nil, services, "run-1") == {:error, {:unreachable, "this sandbox has no host agent socket"}}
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
    assert {:error, "the app services could not be removed: the host agent's socket " <> _rest} = AppServices.stop(Path.join(System.tmp_dir!(), "no-such.sock"), "run-1")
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
    assert {:error, "the app services could not be removed: it closed the connection before it answered"} = AppServices.stop(context.socket, "run-1")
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
        {:ok, second} = :gen_tcp.accept(listener)
        Process.sleep(200)
        Enum.each([connection, second], &:gen_tcp.close/1)
      end)

    :ok = :gen_tcp.controlling_process(listener, acceptor)
    assert AgentSocket.request(context.socket, "POST", "/x", %{}, timeout_ms: 20) == {:error, {:relay_unanswered, :timeout}}
    assert AppServices.add(context.socket, [], "run-1", 20) == {:error, {:unreachable, "it gave no answer in the time it had"}}
  end
end
