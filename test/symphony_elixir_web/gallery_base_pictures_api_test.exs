defmodule SymphonyElixirWeb.GalleryBasePicturesApiTest do
  # The pictures of a base's Gallery over the Run API, and the Gallery step that reads and keeps them there: the driver,
  # its store and the run's client on a real repository, through Symphony's router to the files it keeps. Only the
  # pass's UI sessions are a double, which writes the pictures.
  use SymphonyElixir.TestSupport

  import ExUnit.CaptureLog
  import Phoenix.ConnTest, only: [build_conn: 0, get: 2, post: 3, put: 3, json_response: 2, response: 2]
  import Plug.Conn, only: [put_req_header: 3]

  alias SymphonyElixir.PngFixture
  alias SymphonyElixir.RemoteRuns.{GalleryBasePictures, RunToken, TransferLimits}
  alias SymphonyElixir.RepoManifest
  alias SymphonyElixir.Runner.{QaStepDriver, QaSteps, ReportBuffer, RunApiClient}

  @endpoint SymphonyElixirWeb.Endpoint
  @key String.duplicate("a", 64)

  defmodule Sessions do
    # A pass's UI sessions whose gallery has one entry; each draw writes its `picture` and is told to `test` by `side`.
    use GenServer

    def start(side, picture, directory, test), do: GenServer.start(__MODULE__, %{side: side, picture: picture, directory: directory, test: test, drawn: 0})

    @impl true
    def init(state), do: {:ok, state}

    @impl true
    def handle_call(:evidence_directory, _from, state), do: {:reply, state.directory, state}
    def handle_call(:close, _from, state), do: {:stop, :normal, %{faults: []}, state}
    def handle_call({:call_tool_unkept, "ui_catalog_list", _arguments}, _from, state), do: answer(%{"entries" => [%{"component" => "Button"}]}, state)
    def handle_call({_call, _name, _arguments}, _from, state), do: answer(%{}, state)

    def handle_call({:draw_entries, %{"entries" => entries, "width" => width}}, _from, state) do
      send(state.test, {:drawn, state.side, width})
      File.mkdir_p!(state.directory)
      names = for {_entry, n} <- Enum.with_index(entries, state.drawn), do: "#{state.side}-#{n}.png"
      for name <- names, do: File.write!(Path.join(state.directory, name), state.picture)
      answer(%{"drawn" => Enum.map(names, &%{"pictures" => [&1]})}, %{state | drawn: state.drawn + length(names)})
    end

    defp answer(answer, state), do: {:reply, %{"output" => Jason.encode!(answer), "success" => true}, state}
  end

  setup do
    :ok = RunStore.clear()
    root = Path.join(System.tmp_dir!(), "gallery-base-api-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    Application.put_env(:symphony_elixir, :gallery_base_pictures_root, Path.join(root, "kept"))

    on_exit(fn ->
      Application.delete_env(:symphony_elixir, :gallery_base_pictures_root)
      RunStore.clear()
      File.rm_rf(root)
    end)

    endpoint_config =
      :symphony_elixir
      |> Application.get_env(SymphonyElixirWeb.Endpoint, [])
      |> Keyword.merge(server: false, secret_key_base: String.duplicate("s", 64))

    Application.put_env(:symphony_elixir, SymphonyElixirWeb.Endpoint, endpoint_config)
    start_supervised!({SymphonyElixirWeb.Endpoint, []})
    %{root: root}
  end

  # A run of its own ticket, with its token.
  defp run!(run_id, kind \\ "qa") do
    :ok = RunStore.put_run(%{repo_key: "mayor", run_id: run_id, issue_id: "issue-" <> run_id, started_at: DateTime.utc_now()})
    ticket = %{repo_key: "mayor", issue_id: "issue-" <> run_id, identifier: run_id}
    :ok = RunStore.put_run_spec(run_id, %{run_id: run_id, ticket: ticket, kind: kind, steps: []})
    {token, _digest} = RunToken.mint(run_id)
    token
  end

  defp digest(body), do: :sha256 |> :crypto.hash(body) |> Base.encode16(case: :lower)

  describe "the Run API" do
    defp put_piece(token, run_id, key, piece, body, sha256) do
      build_conn()
      |> put_req_header("authorization", "Bearer " <> token)
      |> put_req_header("content-type", "application/octet-stream")
      |> put_req_header("x-sha256", sha256)
      |> put("/run-api/#{run_id}/gallery_base_pictures/#{key}/#{piece}", body)
    end

    defp keep_pictures(token, run_id, key, pieces, sha256) do
      build_conn()
      |> put_req_header("authorization", "Bearer " <> token)
      |> put_req_header("content-type", "application/json")
      |> post("/run-api/#{run_id}/gallery_base_pictures/#{key}", Jason.encode!(%{pieces: pieces, sha256: sha256}))
    end

    defp get_pictures(token, run_id, key), do: build_conn() |> put_req_header("authorization", "Bearer " <> token) |> get("/run-api/#{run_id}/gallery_base_pictures/#{key}")

    defp code(conn, status), do: json_response(conn, status)["error"]["code"]

    test "one run's pictures are the next one's to read; damaged ones are gone, and say so once" do
      [first, second] = [run!("qa-1"), run!("qa-2")]
      assert get_pictures(first, "qa-1", @key) |> code(404) == "not_found"

      for {piece, body} <- [{1, "pic"}, {2, "tures"}] do
        assert put_piece(first, "qa-1", @key, piece, body, digest(body)) |> json_response(200) == %{"received" => true}
      end

      assert get_pictures(second, "qa-2", @key) |> code(404) == "not_found"
      assert keep_pictures(first, "qa-1", @key, 2, digest("pictures")) |> json_response(200) == %{"kept" => true}
      assert get_pictures(second, "qa-2", @key) |> response(200) == "pictures"

      {:ok, path} = GalleryBasePictures.fetch_path("qa-1", @key)
      File.write!(path, "pict")
      assert get_pictures(second, "qa-2", @key) |> code(410) == "damaged"
      assert get_pictures(second, "qa-2", @key) |> code(404) == "not_found"
    end

    test "another run than a QA run, a key or a piece that is none, one that is missing, other bytes, too many of them and a full disk are refused, and leave no file", %{root: root} do
      qa = run!("qa-1")
      assert put_piece(run!("code-1", "implementation"), "code-1", @key, 1, "x", digest("x")) |> code(403) == "not_a_qa_run"
      assert put_piece(qa, "qa-1", "key", 1, "x", digest("x")) |> code(422) == "invalid_key"
      assert put_piece(qa, "qa-1", @key, 0, "x", digest("x")) |> code(422) == "invalid_piece"
      assert put_piece(qa, "qa-1", @key, 1, "x", digest("y")) |> code(422) == "sha256_differs"
      assert keep_pictures(qa, "qa-1", @key, 1, digest("x")) |> code(422) == "piece_missing"

      :ok = RunStore.put_run(%{repo_key: "mayor", run_id: "qa-9", issue_id: "issue-9", started_at: DateTime.utc_now()})
      {unrecorded, _digest} = RunToken.mint("qa-9")
      assert get_pictures(unrecorded, "qa-9", @key) |> code(404) == "not_found"

      large = :binary.copy(<<0>>, TransferLimits.body_max_bytes() + 1)
      assert put_piece(qa, "qa-1", @key, 1, large, digest(large)) |> code(413) == "too_large"
      Application.put_env(:symphony_elixir, :gallery_base_pictures_max_bytes, 1)
      on_exit(fn -> Application.delete_env(:symphony_elixir, :gallery_base_pictures_max_bytes) end)
      assert put_piece(qa, "qa-1", @key, 1, "xy", digest("xy")) |> code(413) == "too_large"

      # The repository's folder can't be made, then the body can't be received.
      receiving = Path.join(root, "kept/.receiving")
      File.write!(Path.join(root, "kept/mayor"), "a file")
      assert put_piece(qa, "qa-1", @key, 1, "x", digest("x")) |> json_response(200) == %{"received" => true}
      assert keep_pictures(qa, "qa-1", @key, 1, digest("x")) |> code(500) == "unwritten"
      assert File.ls!(receiving) == []
      File.chmod!(receiving, 0o500)
      on_exit(fn -> File.chmod(receiving, 0o700) end)
      assert put_piece(qa, "qa-1", @key, 1, "x", digest("x")) |> code(500) == "unwritten"
    end
  end

  describe "the Gallery step" do
    @manifest """
    version: 7
    status: empty
    parts:
      - {id: site, kind: client, platforms: [web], paths: [site], delivery: deploy, ui: {web: {app_id: "http://site.test"}}}
      - {id: gallery, kind: catalog, platforms: [web], paths: [stories], catalogs: [site], delivery: none, app: {start: {run: serve, source: package.json}, foreground: true, ready: "true"}, catalog: {kind: storybook, url_template: "http://g.test/{component}--{state}?{appearance}"}}
    """

    defp git!(repository, arguments) do
      {output, 0} = System.cmd("git", ["-c", "user.name=t", "-c", "user.email=t@example.com" | arguments], cd: repository, stderr_to_stdout: true)
      String.trim(output)
    end

    # A ticket's clone: `main` with `story`, and a commit of the ticket's own on it, which makes the story `change`.
    defp clone!(root, name, story, change) do
      repository = Path.join([root, name, "clone"])
      File.mkdir_p!(Path.join(repository, ".symphony"))
      git!(repository, ["init", "-q", "-b", "main"])
      File.write!(Path.join(repository, ".symphony/manifest.yml"), @manifest)
      File.write!(Path.join(repository, "story"), story)
      git!(repository, ["add", "-A"])
      git!(repository, ["commit", "-q", "-m", "main as #{name} has it"])
      git!(repository, ["update-ref", "refs/remotes/origin/main", "HEAD"])
      File.write!(Path.join(repository, "story"), change)
      git!(repository, ["commit", "-q", "-a", "-m", "the ticket's"])
      repository
    end

    # The Gallery step of a pass of its own run and ticket: where the base's pictures came from, and the sides it drew.
    defp compared!(root, name, options \\ []) do
      {changes, sides} = gallery_changes!(root, name, options)
      {changes["base_pictures"], sides}
    end

    @desktop %{name: "desktop", width: 1440, height: 900}
    @phone %{name: "phone", width: 390, height: 844}
    @phone_first [windows: [@phone, @desktop]]

    defp gallery_changes!(root, name, options) do
      token = run!(name)
      directory = Path.join(root, name)
      repository = clone!(root, name, Keyword.get(options, :story, "one"), Keyword.get(options, :change, "#{name}'s"))
      if dirty = options[:uncommitted], do: File.write!(Path.join(repository, dirty), "not in the commit")
      [buffer, client] = for part <- ~w(buffer client), do: :"gallery_#{part}_#{name}"
      start_supervised!({ReportBuffer, directory: Path.join(directory, "reports"), name: buffer}, id: buffer)

      address = "http://symphony.test/run-api/#{name}"
      client_options = [name: client, buffer: buffer, api_url: address, run_token: fn -> token end]
      through_router = [on_stop: fn _why -> :ok end, req_options: [plug: SymphonyElixirWeb.Endpoint]]
      start_supervised!({RunApiClient, client_options ++ through_router}, id: client)

      {:ok, manifest} = RepoManifest.parse(@manifest)
      spec = %{"run_id" => name, "image" => "run:1", "runner_tree" => "runner-1", "manifest" => Keyword.get(options, :spec_manifest, manifest.raw)}
      [red, blue] = for pixel <- [<<255, 0, 0, 255>>, <<0, 0, 255, 255>>], do: PngFixture.encode(1, 1, pixel, 2)
      {:ok, sessions} = Sessions.start(:change, blue, Path.join(directory, "evidence"), self())
      context = %{ui_sessions: sessions, workspace: repository, host: :linux, base_branch: "main", run_api: client}
      context = Map.merge(context, %{manifest: manifest, spec: spec})
      context = Map.merge(context, %{run_id: name, agent_socket: nil, walker: self(), evidence_folder: Path.join(directory, "evidence"), today: Keyword.get(options, :today, ~D[2026-12-25])})
      job = %{qa_target: %{window: nil, appearance: Keyword.get(options, :appearance, "dark")}, gallery_windows: Keyword.get(options, :windows, [@desktop])}

      test = self()

      open_base = fn checkout, _manifest ->
        assert File.read!(Path.join(checkout, "story")) == Keyword.get(options, :story, "one")
        Sessions.start(:base, red, Path.join(directory, "base-evidence"), test)
      end

      {:ok, driver} = context |> QaSteps.driver_options(job, "site") |> Keyword.merge(open_base: open_base, close_base: &GenServer.call(&1, :close)) |> QaStepDriver.start_link()
      assert {:ok, %{"new" => [], "removed" => []} = changes} = QaStepDriver.gallery_changes(driver)
      # Nothing of the base stays, in the clone or beside it.
      assert File.ls!(directory) |> Enum.reject(&(&1 in ~w(base-evidence reports))) |> Enum.sort() == ~w(clone evidence)
      assert git!(repository, ["status", "--porcelain"]) == if(options[:uncommitted], do: "?? #{options[:uncommitted]}", else: "")
      {changes, drawn_sides()}
    end

    # What was drawn, in order: each side at 1440 px, or a side with the other width it was drawn at.
    defp drawn_sides(sides \\ []) do
      receive do
        {:drawn, side, 1440} -> drawn_sides([side | sides])
        {:drawn, side, width} -> drawn_sides([{side, width} | sides])
      after
        0 -> Enum.reverse(sides)
      end
    end

    test "a base one ticket's pass drew is read by another's, and drawn again for another tree, appearance or day, or once damaged", %{root: root} do
      # Less than their tar takes, so it goes in pieces.
      Application.put_env(:symphony_elixir, :transfer_body_max_bytes, 4_000)
      on_exit(fn -> Application.delete_env(:symphony_elixir, :transfer_body_max_bytes) end)
      assert {%{"drawn" => %{"pictures" => 1, "missed" => missed} = drawn} = first, [:change, :base]} = compared!(root, "qa-1")
      assert missed =~ ~r/\Abase [0-9a-f]{12} at 1440 px wide: none are kept drawn the same way today\z/
      refute Map.has_key?(first, "read") or Map.has_key?(drawn, "not_kept")

      # Another ticket, another commit of main with the same tree; a size's name and height draw nothing else.
      assert {%{"read" => %{"pictures" => 1}} = read, [:change]} = compared!(root, "qa-2", windows: [%{width: 1440, height: 1000}])
      refute Map.has_key?(read, "drawn")

      for {name, options} <- [{"qa-tree", [story: "two"]}, {"qa-appearance", [appearance: "light"]}, {"qa-day", [today: ~D[2026-12-26]]}] do
        assert {%{"drawn" => _facts}, [:change, :base]} = compared!(root, name, options)
      end

      assert {%{}, _sides} = compared!(root, "qa-again")
      # Damaged in place, each with the time of its last use: that order is what decides which sets stay.
      for kept <- Path.wildcard(Path.join(root, "kept/mayor/*")) do
        %File.Stat{mtime: last_used} = File.stat!(kept, time: :posix)
        File.write!(kept, "damaged")
        File.touch!(kept, last_used)
      end

      assert {%{"drawn" => %{"missed" => missed}}, [:change, :base]} = compared!(root, "qa-damaged")
      assert missed =~ "at 1440 px wide: the ones kept were damaged, and are removed"
      assert {%{"read" => _facts}, [:change]} = compared!(root, "qa-after")
    end

    test "each size is a set of its own: a pass reads the sizes kept of its base, draws the others alone, and compares them all", %{root: root} do
      assert {_changes, [:change, :base]} = gallery_changes!(root, "qa-desktop", [])

      assert {changes, [{:change, 390}, :change, {:base, 390}]} = gallery_changes!(root, "qa-both", @phone_first)
      assert %{"read" => %{"pictures" => 1}, "drawn" => %{"pictures" => 1, "missed" => missed} = drawn} = changes["base_pictures"]
      assert missed =~ "at 390 px wide: none are kept"
      refute Map.has_key?(drawn, "not_kept") or Map.has_key?(changes, "change_not_kept")
      # Of the change's two, both differ from the base's: the one read and the one drawn, each under its size's name.
      assert changes["changed"] == ["button-default-desktop-1.png", "button-default-phone-1.png"]
      assert {changes["same"], Enum.map(changes["files"], &Path.basename/1)} == {[], changes["changed"]}

      # Both are kept now, by whichever pass drew them.
      assert {%{"changed" => ["button-default-1.png"]}, [{:change, 390}]} = gallery_changes!(root, "qa-phone", windows: [@phone])
      assert {%{"read" => %{"pictures" => 2}}, [{:change, 390}, :change]} = compared!(root, "qa-both-again", @phone_first)
    end

    test "a change drawn at two sizes is the next ticket's base at either one or both", %{root: root} do
      assert {changes, _sides} = gallery_changes!(root, "qa-merged", [change: "two"] ++ @phone_first)
      refute Map.has_key?(changes, "change_not_kept")

      for {name, windows, sides, same} <- [
            {"qa-desktop", [@desktop], [:change], ["button-default-1.png"]},
            {"qa-phone", [@phone], [{:change, 390}], ["button-default-1.png"]},
            {"qa-both", [@desktop, @phone], [:change, {:change, 390}], ["button-default-desktop-1.png", "button-default-phone-1.png"]}
          ] do
        assert {%{"same" => ^same, "changed" => []}, ^sides} = gallery_changes!(root, name, story: "two", windows: windows)
      end
    end

    test "the pictures a pass drew of its change are the base's of the next ticket once it is merged, so that pass draws its change alone", %{root: root} do
      assert {%{"changed" => ["button-default-1.png"]} = first, [:change, :base]} = gallery_changes!(root, "qa-merged", change: "two")
      refute Map.has_key?(first, "change_not_kept")

      # Squashed onto the main it was up to date with: another commit, the same tree.
      # The double draws every change alike.
      assert {%{"same" => ["button-default-1.png"], "base_pictures" => %{"read" => _facts}}, [:change]} = gallery_changes!(root, "qa-next", story: "two", change: "three")

      # Merged behind its main, whose tree then holds another's change too: no pass drew it.
      assert {%{"base_pictures" => %{"drawn" => _facts}}, [:change, :base]} = gallery_changes!(root, "qa-behind", story: "two and another's")
    end

    test "a change drawn from something else than its commit's tree is not kept, and the answer says why", %{root: root} do
      for {name, options, why} <- [
            {"qa-files", [uncommitted: "left-over"], "the workspace holds changes that are not in the commit"},
            {"qa-manifest", [spec_manifest: %{"version" => 7}], "this branch's .symphony/manifest.yml is not in every part the one this pass goes by"}
          ] do
        assert {%{"change_not_kept" => ^why}, [:change, :base]} = gallery_changes!(root, name, [change: "changed by #{name}", story: "of #{name}"] ++ options)
        assert {%{"base_pictures" => %{"drawn" => _facts}}, [:change, :base]} = gallery_changes!(root, name <> "-next", story: "changed by #{name}")
      end
    end

    test "of a secret's value, what is kept, what the step answers and what is logged carry nothing but the one key", %{root: root} do
      on_exit(fn -> System.delete_env("GALLERY_BASE_API_SECRET") end)

      [one, two] =
        for {name, secret} <- [{"qa-one", "first-secret-value"}, {"qa-two", "second-secret-value"}] do
          System.put_env("GALLERY_BASE_API_SECRET", secret)
          before = Path.wildcard(Path.join(root, "kept/mayor/*"))
          options = [spec_manifest: %{"parts" => [%{"app" => %{"secrets" => ["GALLERY_BASE_API_SECRET"]}}]}]
          {{changes, [:change, :base]}, log} = with_log(fn -> gallery_changes!(root, name, options) end)

          [kept] = Path.wildcard(Path.join(root, "kept/mayor/*")) -- before
          [key, sha256, "tar"] = kept |> Path.basename() |> String.split(".")
          tar = File.read!(kept)
          assert sha256 == digest(tar)
          {:ok, pictures} = :erl_tar.extract({:binary, tar}, [:memory])

          hashes = for kind <- [:md5, :sha, :sha256], do: :crypto.hash(kind, secret)
          encodings = [& &1, &Base.encode16/1, &Base.encode16(&1, case: :lower), &Base.encode64/1]
          forms = for bytes <- [secret | hashes], encode <- encodings, do: encode.(bytes)
          answer = inspect(changes, limit: :infinity, printable_limit: :infinity)
          for text <- [Path.basename(kept), tar, answer, log], do: refute(String.contains?(text, forms))

          # The step does not even name the key.
          refute inspect(changes) =~ key
          # Each clone has commits of its own, and each draw its time.
          answered = changes |> Map.drop(["base", "change_seconds"]) |> update_in(["base_pictures", "drawn"], &Map.delete(&1, "seconds"))
          answered = answered |> inspect() |> String.replace(name, "the run") |> String.replace(String.slice(changes["base"], 0, 12), "the base")
          {key, %{pictures: pictures, answered: answered}}
        end

      # Two values make two keys, and all else is the same.
      refute elem(one, 0) == elem(two, 0)
      assert elem(one, 1) == elem(two, 1)
    end
  end
end
