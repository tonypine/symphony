defmodule SymphonyElixir.Runner.GalleryBasePicturesTest do
  # Not async: it sets the application's limits.
  use ExUnit.Case, async: false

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

  @drawing %{tree: "tree-1", product: "site", sizes: [{"desktop", 1440, 900}], appearances: ["light", "dark"], started_with: nil}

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
        %{@drawing | sizes: [{"desktop", 1280, 900}]},
        %{@drawing | sizes: [{"desktop", 1440, 800}]},
        %{@drawing | sizes: [{"wide", 1440, 900}]},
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

    defp set_limit(name, bytes) do
      Application.put_env(:symphony_elixir, name, bytes)
      on_exit(fn -> Application.delete_env(:symphony_elixir, name) end)
    end

    defp digest(bytes), do: :sha256 |> :crypto.hash(bytes) |> Base.encode16(case: :lower)

    test "what it keeps goes in pieces one request carries, is read back picture by picture, and leaves no file beside the clone", ctx do
      set_limit(:transfer_body_max_bytes, 4_000)
      {:ok, sent} = Agent.start_link(fn -> [] end)
      whole = fn -> sent |> Agent.get(& &1) |> Enum.reverse() |> Enum.join() end

      store =
        store(ctx, fn conn ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)

          case {conn.method, conn.request_path} do
            {"PUT", "/gallery_base_pictures/key-1/" <> piece} ->
              assert piece == Integer.to_string(length(Agent.get(sent, & &1)) + 1)
              assert byte_size(body) <= 4_000
              assert Plug.Conn.get_req_header(conn, "x-sha256") == [digest(body)]
              Agent.update(sent, &[body | &1])
              Req.Test.json(conn, %{received: true})

            {"POST", "/gallery_base_pictures/key-1"} ->
              assert Jason.decode!(body) == %{"pieces" => length(Agent.get(sent, & &1)), "sha256" => digest(whole.())}
              Req.Test.json(conn, %{kept: true})

            {"GET", "/gallery_base_pictures/key-1"} ->
              Plug.Conn.send_resp(conn, 200, whole.())
          end
        end)

      pictures = %{"button-default-1.png" => <<1, 2, 3>>, (String.duplicate("long-", 40) <> "1.png") => <<4>>}
      assert store.keep.("key-1", pictures) == :ok
      assert length(Agent.get(sent, & &1)) > 1
      assert store.fetch.("key-1") == {:ok, pictures}
      assert File.ls!(ctx.root) == []
    end

    test "none kept, damaged ones and a Symphony that does not answer are each said, never raised", ctx do
      answers = fn status, body -> store(ctx, &Plug.Conn.send_resp(&1, status, body)).fetch.("key-1") end
      assert answers.(404, "{}") == {:error, "none are kept of this base drawn the same way today"}
      assert answers.(410, "{}") == {:error, "the ones kept were damaged, and are removed"}
      assert answers.(200, "no tar") == {:error, "the ones kept came back damaged"}

      away = store(ctx, &Req.Test.transport_error(&1, :econnrefused))
      assert {:error, "the ones kept could not be read: Symphony could not be reached" <> _why} = away.fetch.("key-1")
      assert {:error, "Symphony could not be reached" <> _why} = away.keep.("key-1", %{"a.png" => "a"})
    end

    test "pictures past the most Symphony keeps of one base, or that cannot be written, are not sent", ctx do
      never = fn _conn -> flunk("nothing is sent") end
      set_limit(:gallery_base_pictures_max_bytes, 1_000)
      assert {:error, "they take " <> bytes} = store(ctx, never).keep.("key-1", %{"a.png" => "a"})
      assert bytes =~ "and Symphony keeps at most 1000 of one base"
      set_limit(:gallery_base_pictures_max_bytes, 1_000_000)

      nowhere = store(%{workspace: Path.join(ctx.root, "none/workspace")}, never)
      assert {:error, "they could not be written: " <> _why} = nowhere.keep.("key-1", %{"a.png" => "a"})
    end

    test "a pass with no Symphony to ask has none" do
      assert GalleryBasePictures.store(%{workspace: "/w"}) == nil
    end
  end
end
