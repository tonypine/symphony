defmodule SymphonyElixir.Runner.GalleryBasePicturesTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.RepoManifest
  alias SymphonyElixir.Runner.GalleryBasePictures

  defmodule Symphony do
    # Symphony's side of the Run API as `RunApiClient` calls it: `answer` is what it says, given the request.
    use GenServer

    def start(answer) do
      connection = %{api_url: "http://symphony.test", run_token: fn -> "token" end, req_options: [plug: answer]}
      connection = Map.merge(connection, %{backoff: %{first: 1, most: 1}, unreachable_wait_ms: 0, away: false})
      GenServer.start(__MODULE__, connection)
    end

    @impl true
    def init(connection), do: {:ok, connection}
    @impl true
    def handle_call(:connection, _from, connection), do: {:reply, connection, connection}
    def handle_call(:gave_up, _from, connection), do: {:reply, :ok, connection}
  end

  @drawing %{tree: "tree-1", product: "site", width: 1440, appearances: ["light", "dark"], started_with: nil}

  setup do
    root = Path.join(System.tmp_dir!(), "gallery-base-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf(root) end)
    %{root: root, workspace: Path.join(root, "workspace")}
  end

  defp manifest(platform, runtimes \\ %{"node" => "22"}) do
    ui = if platform == "web", do: "{web: {app_id: \"http://site.test\"}}", else: "{macos: {adapter: macos-appium, app_id: a.b, target: {build: app}}}"
    app = if platform == "web", do: "", else: ", app: {builds: [{name: app, run: make, artifact: A.app}]}"

    {:ok, manifest} =
      RepoManifest.parse("""
      version: 7
      status: empty
      toolchain: {runtimes: #{Jason.encode!(runtimes)}}
      parts:
        - {id: site, kind: client, platforms: [#{platform}], paths: [site], delivery: release, ui: #{ui}#{app}}
      """)

    manifest
  end

  # A run on a Linux host, in its run image; `installed` is what each question about a version answers.
  defp context(changes \\ %{}, installed \\ "/installs/node/22.1.0") do
    spec = %{
      "image" => "run:1",
      "runner_tree" => "runner-1",
      "host_id" => "host-1",
      "adapters" => [%{"name" => "web-playwright", "tree" => "adapter-1"}],
      "internet_access" => "strict",
      "egress" => ["fonts.test"],
      "app_service_images" => [],
      "services" => [%{"name" => "db", "image" => "postgres:17", "env" => %{}}],
      "manifest" => %{"parts" => [%{"app" => %{"secrets" => ["GALLERY_BASE_TEST_SECRET"]}}]}
    }

    %{host: :linux, workspace: "/w", today: ~D[2026-12-25], spec: Map.merge(spec, changes), version_command: fn _question, "/w", nil, %{}, _timeout -> {:ok, {installed <> "\n", 0}} end}
  end

  defp key(context, drawing \\ @drawing, manifest \\ manifest("web")) do
    assert {:ok, key} = GalleryBasePictures.key(context, drawing, manifest)
    key
  end

  describe "key/3" do
    test "is the same for the same base on another ticket's run, on any host with the same run image" do
      key = key(context())
      assert key =~ ~r/\A[0-9a-f]{64}\z/
      assert key(context(%{"host_id" => "host-2", "run_id" => "another", "prompt" => "another"})) == key
      # The same runtime in another sandbox user's home.
      assert key(context(%{}, "/home/other/installs/node/22.1.0")) == key
    end

    test "is another for each thing the pictures are drawn from" do
      drawings = [
        %{@drawing | tree: "tree-2"},
        %{@drawing | product: "admin"},
        %{@drawing | width: 390},
        %{@drawing | appearances: ["dark"]},
        %{@drawing | started_with: %{"settings" => %{"page" => "home"}}}
      ]

      specs = [
        %{"image" => "run:2"},
        %{"runner_tree" => "runner-2"},
        %{"adapters" => [%{"name" => "web-playwright", "tree" => "adapter-2"}]},
        %{"internet_access" => "open"},
        %{"egress" => []},
        %{"app_service_images" => ["redis:8"]},
        %{"services" => [%{"image" => "postgres:18"}]}
      ]

      others =
        Enum.map(drawings, &key(context(), &1)) ++
          Enum.map(specs, &key(context(&1))) ++
          [key(context(%{}, "/installs/node/22.2.0")), key(%{context() | today: ~D[2026-12-26]}), key(context(), @drawing, manifest("web", %{}))]

      with_secret = fn value ->
        System.put_env("GALLERY_BASE_TEST_SECRET", value)
        key(context())
      end

      on_exit(fn -> System.delete_env("GALLERY_BASE_TEST_SECRET") end)
      all = [key(context()) | others] ++ [with_secret.("one"), with_secret.("two")]
      assert Enum.uniq(all) == all
    end

    test "names the host where its screen or system draws: an app that is no web page, or a host with no run image" do
      mac = manifest("macos")
      refute key(context(), @drawing, mac) == key(context(%{"host_id" => "host-2"}), @drawing, mac)
      refute key(context(%{"image" => nil})) == key(context(%{"image" => nil, "host_id" => "host-2"}))

      # On macOS, its versions too.
      on_mac = &%{context(%{"image" => nil}, &1) | host: :macos}
      refute key(on_mac.("27.2")) == key(on_mac.("27.3"))
    end

    test "is none when a version can't be told, and the day is the sandbox's when none is given" do
      untold = %{context() | version_command: fn _question, _directory, nil, %{}, _timeout -> {:ok, {"", 1}} end}
      assert GalleryBasePictures.key(untold, @drawing, manifest("web")) == {:error, "`mise where 'node@22' 2>/dev/null` told no version"}
      assert key(Map.delete(context(), :today)) =~ ~r/\A[0-9a-f]{64}\z/
    end
  end

  describe "store/1" do
    defp store(ctx, answer) do
      {:ok, symphony} = Symphony.start(answer)
      GalleryBasePictures.store(%{run_api: symphony, workspace: ctx.workspace})
    end

    defp digest(bytes), do: :sha256 |> :crypto.hash(bytes) |> Base.encode16(case: :lower)

    # A Symphony that keeps what it is sent, and tells `test` each picture that passes.
    defp keeping(test) do
      {:ok, kept} = Agent.start_link(fn -> %{sets: %{}, pictures: %{}} end)

      fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        [_empty, kind, name] = String.split(conn.request_path, "/")
        answer(conn, {conn.method, kind, name}, body, {kept, test})
      end
    end

    defp answer(conn, {"POST", "gallery_sets", key}, body, {kept, _test}) do
      %{"pictures" => set} = Jason.decode!(body)
      missing = Enum.uniq(Map.values(set)) -- Agent.get(kept, &Map.keys(&1.pictures))
      if missing == [], do: Agent.update(kept, &put_in(&1.sets[key], set))
      Req.Test.json(conn, %{missing: missing})
    end

    defp answer(conn, {"GET", "gallery_sets", key}, _body, {kept, _test}), do: Req.Test.json(conn, %{pictures: Agent.get(kept, &Map.fetch!(&1.sets, key))})

    defp answer(conn, {"PUT", "gallery_pictures", sha256}, body, {kept, test}) do
      assert sha256 == digest(body)
      send(test, {:sent, body})
      Agent.update(kept, &put_in(&1.pictures[sha256], body))
      Req.Test.json(conn, %{kept: true})
    end

    defp answer(conn, {"GET", "gallery_pictures", sha256}, _body, {kept, test}) do
      picture = Agent.get(kept, &Map.fetch!(&1.pictures, sha256))
      send(test, {:read, picture})
      Plug.Conn.send_resp(conn, 200, picture)
    end

    defp passed(way, bytes \\ []) do
      receive do
        {^way, picture} -> passed(way, [picture | bytes])
      after
        0 -> Enum.sort(bytes)
      end
    end

    test "only the pictures Symphony lacks are sent, and only those the pass does not hold are read", ctx do
      store = store(ctx, keeping(self()))
      base = %{"a.png" => <<1>>, "b.png" => <<2>>, "same-as-b.png" => <<2>>}
      assert store.keep.("base", base) == :ok
      assert passed(:sent) == [<<1>>, <<2>>]

      # The change drew one more, and one another way.
      change = %{base | "a.png" => <<3>>} |> Map.put("new.png", <<4>>)
      assert store.keep.("change", change) == :ok
      assert passed(:sent) == [<<3>>, <<4>>]
      assert store.keep.("change-again", change) == :ok
      assert passed(:sent) == []

      assert store.fetch.("base", Map.values(change), fn _name -> true end) == {:ok, base}
      assert passed(:read) == [<<1>>]
      assert store.fetch.("base", [], fn _name -> true end) == {:ok, base}
      assert passed(:read) == [<<1>>, <<2>>]
      # Asked by name, only those are read, and none for a name it does not hold.
      assert store.fetch.("base", [], &(&1 in ["b.png", "gone.png"])) == {:ok, %{"b.png" => <<2>>}}
      assert passed(:read) == [<<2>>]
    end

    test "none kept, damaged ones, one Symphony loses and a Symphony that does not answer are each said, never raised", ctx do
      any = fn _name -> true end
      answers = fn status, body -> store(ctx, &Plug.Conn.send_resp(&1, status, body)).fetch.("key-1", [], any) end
      assert answers.(404, "{}") == {:error, "none are kept drawn the same way today"}
      assert answers.(410, "{}") == {:error, "the ones kept were damaged, and are removed"}

      damaged =
        store(ctx, fn
          %{request_path: "/gallery_sets/key-1"} = conn -> Req.Test.json(conn, %{pictures: %{"a.png" => digest("a")}})
          conn -> Plug.Conn.send_resp(conn, 410, "{}")
        end)

      assert damaged.fetch.("key-1", [], any) == {:error, "the ones kept were damaged, and are removed"}
      assert damaged.fetch.("key-1", ["a"], any) == {:ok, %{"a.png" => "a"}}

      loses = store(ctx, &Req.Test.json(&1, %{missing: [digest("a")]}))
      assert loses.keep.("key-1", %{"a.png" => "a"}) == {:error, "Symphony still lacks 1 of them once they were sent"}

      away = store(ctx, &Req.Test.transport_error(&1, :econnrefused))
      assert {:error, "the ones kept could not be read: Symphony could not be reached" <> _why} = away.fetch.("key-1", [], any)
      assert {:error, "Symphony could not be reached" <> _why} = away.keep.("key-1", %{"a.png" => "a"})
    end

    test "a pass with no Symphony to ask has none" do
      assert GalleryBasePictures.store(%{workspace: "/w"}) == nil
    end
  end
end
