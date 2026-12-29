defmodule SymphonyElixir.McpServerTest do
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.AgentTools.Linear.CommentRegistry
  alias SymphonyElixir.DependencyGate
  alias SymphonyElixir.McpServer
  alias SymphonyElixir.Questions
  alias SymphonyElixir.Runner.ReportBuffer

  defmodule AllowAudit do
    @moduledoc false

    def audit(workspace, opts) do
      opts[:command_runner].({:audit, workspace, opts})
      {:ok, []}
    end
  end

  defmodule HoldAudit do
    @moduledoc false

    def audit(workspace, opts) do
      opts[:command_runner].({:audit, workspace, opts})

      {:hold, [%{path: "mix.exs", package: "helper", from: nil, to: "git", reason: "untrusted_git_source"}]}
    end
  end

  defmodule ErrorAudit do
    @moduledoc false

    def audit(workspace, opts) do
      opts[:command_runner].({:audit, workspace, opts})
      {:error, {:git_failed, ["diff"], "boom"}}
    end
  end

  test "startup reaps orphaned managed socket directories" do
    orphan_dir = managed_socket_dir("orphan")
    File.mkdir_p!(orphan_dir)
    File.write!(Path.join(orphan_dir, "sock"), "stale")

    on_exit(fn -> File.rm_rf(orphan_dir) end)

    server = unique_server()
    start_supervised!({McpServer, name: server})

    refute File.exists?(orphan_dir)
  end

  test "startup reaper preserves extracted shim files and unrelated temp paths" do
    shim_path = Path.join(test_socket_root(), "symphony-mcp-shim-test-#{System.unique_integer([:positive])}")
    stale_managed_dir = managed_socket_dir("stale-control")
    outside_glob_dir = Path.join(test_socket_root(), "something-else-#{System.unique_integer([:positive])}")

    File.write!(shim_path, "shim")
    File.mkdir_p!(stale_managed_dir)
    File.write!(Path.join(stale_managed_dir, "sock"), "stale")
    File.mkdir_p!(outside_glob_dir)

    on_exit(fn ->
      File.rm(shim_path)
      File.rm_rf(stale_managed_dir)
      File.rm_rf(outside_glob_dir)
    end)

    server = unique_server()
    start_supervised!({McpServer, name: server})

    assert File.exists?(shim_path)
    refute File.exists?(stale_managed_dir)
    assert File.exists?(outside_glob_dir)
  end

  test "startup reaper leaves a live managed socket directory alone" do
    if_unix_socket_bind_supported(fn ->
      first_server = unique_server()
      start_supervised!({McpServer, name: first_server}, id: first_server)

      {:ok, session} =
        McpServer.start_session(%{workspace: System.tmp_dir!()},
          server: first_server,
          shim_path: "/tmp/shim"
        )

      second_server = unique_server()
      start_supervised!({McpServer, name: second_server}, id: second_server)

      assert File.dir?(session.socket_dir)
      assert File.exists?(session.socket_path)

      McpServer.stop_session(session, server: first_server)
    end)
  end

  test "startup reaper leaves a fresh managed socket directory without sock alone" do
    fresh_dir = managed_socket_dir("fresh-control")
    File.mkdir_p!(fresh_dir)

    on_exit(fn -> File.rm_rf(fresh_dir) end)

    server = unique_server()
    start_supervised!({McpServer, name: server})

    assert File.dir?(fresh_dir)
  end

  test "sessions started after init create managed socket directories" do
    preserve_socket_root_overrides()
    Application.delete_env(:symphony_elixir, :mcp_socket_root)
    System.delete_env("SYMPHONY_MCP_SOCKET_ROOT")

    server = unique_server()
    start_supervised!({McpServer, name: server})

    # Sandboxed agent runs deny writes to `/tmp` itself; sessions then live
    # under the sandbox's own TMPDIR instead of failing with `:eperm`.
    expected_root = if tmp_root_writable?(), do: "/tmp", else: System.tmp_dir!()
    assert_default_root_session(server, expected_root)
  end

  defp assert_default_root_session(server, expected_root) do
    {:ok, session} =
      McpServer.start_session(%{workspace: System.tmp_dir!()},
        server: server,
        shim_path: "/tmp/shim"
      )

    try do
      case unix_socket_probe_case() do
        :supported ->
          assert session.transport == :unix
          assert Path.dirname(session.socket_dir) == expected_root
          assert String.starts_with?(Path.basename(session.socket_dir), "symphony-mcp-")
          assert byte_size(session.socket_path) <= 103
          assert File.dir?(session.socket_dir)
          assert File.exists?(session.socket_path)

        :eperm ->
          assert session.transport == :tcp
          assert session.socket_dir == nil
          assert session.socket_path == nil
          assert session.tcp_host == "127.0.0.1"
          assert is_integer(session.tcp_port)
      end
    after
      McpServer.stop_session(session, server: server)
    end
  end

  test "sessions fall back to the next default root when /tmp is not writable" do
    {unwritable_root, fallback_root} = unwritable_and_fallback_roots("f")

    preserve_socket_root_overrides()
    Application.delete_env(:symphony_elixir, :mcp_socket_root)
    System.delete_env("SYMPHONY_MCP_SOCKET_ROOT")
    orphan_dir = Path.join(fallback_root, "symphony-mcp-orphan")
    File.mkdir_p!(orphan_dir)
    File.write!(Path.join(orphan_dir, "sock"), "stale")

    server = unique_server()

    log =
      capture_log(fn ->
        start_supervised!({McpServer, name: server, default_socket_roots: [unwritable_root, fallback_root]})
      end)

    assert log =~ "MCP socket root=#{fallback_root}"
    refute File.exists?(orphan_dir)

    if_unix_socket_bind_supported(fn ->
      {:ok, session} =
        McpServer.start_session(%{workspace: System.tmp_dir!()},
          server: server,
          shim_path: "/tmp/shim"
        )

      try do
        assert session.transport == :unix
        assert Path.dirname(session.socket_dir) == fallback_root
        assert byte_size(session.socket_path) <= 103
        assert File.exists?(session.socket_path)
      after
        McpServer.stop_session(session, server: server)
      end
    end)
  end

  test "sessions use the last default root when none is writable" do
    {unwritable_root, _fallback_root} = unwritable_and_fallback_roots("n")

    preserve_socket_root_overrides()
    Application.delete_env(:symphony_elixir, :mcp_socket_root)
    System.delete_env("SYMPHONY_MCP_SOCKET_ROOT")
    server = unique_server()
    start_supervised!({McpServer, name: server, default_socket_roots: ["/nonexistent-symphony-root", unwritable_root]})

    assert {:error, {:mcp_socket_dir_failed, dir, :enotdir}} =
             McpServer.start_session(%{workspace: System.tmp_dir!()}, server: server, shim_path: "/tmp/shim")

    assert Path.dirname(dir) == unwritable_root
  end

  test "sessions under a long socket root use a short hashed directory name" do
    server = unique_server()
    start_supervised!({McpServer, name: server})

    long_root = padded_socket_root("h", 60)
    File.mkdir_p!(long_root)
    on_exit(fn -> File.rm_rf(long_root) end)

    if_unix_socket_bind_supported(fn ->
      {:ok, session} =
        McpServer.start_session(%{workspace: System.tmp_dir!()},
          server: server,
          socket_root: long_root,
          shim_path: "/tmp/shim"
        )

      try do
        assert session.transport == :unix
        assert Path.dirname(session.socket_dir) == long_root
        assert Path.basename(session.socket_dir) =~ ~r/\Asymphony-mcp-[0-9a-f]{12}\z/
        assert byte_size(session.socket_path) <= 103
        assert File.exists?(session.socket_path)
      after
        McpServer.stop_session(session, server: server)
      end

      refute File.exists?(session.socket_dir)
    end)
  end

  test "sessions refuse a socket root too long for the sun_path limit" do
    server = unique_server()
    start_supervised!({McpServer, name: server})

    too_long_root = padded_socket_root("t", 80)
    on_exit(fn -> File.rm_rf(too_long_root) end)

    assert {:error, {:mcp_socket_path_too_long, path}} =
             McpServer.start_session(%{workspace: System.tmp_dir!()},
               server: server,
               socket_root: too_long_root,
               shim_path: "/tmp/shim"
             )

    assert byte_size(path) > 103
    refute File.exists?(too_long_root)
  end

  test "sessions honor a custom :socket_root opt for sandboxed environments" do
    server = unique_server()
    start_supervised!({McpServer, name: server})

    custom_root = Path.join(test_socket_root(), "r-#{System.unique_integer([:positive])}")
    File.mkdir_p!(custom_root)
    on_exit(fn -> File.rm_rf(custom_root) end)

    {:ok, session} =
      McpServer.start_session(%{workspace: System.tmp_dir!()},
        server: server,
        socket_root: custom_root,
        shim_path: "/tmp/shim"
      )

    try do
      case unix_socket_probe_case() do
        :supported ->
          assert session.transport == :unix
          assert String.starts_with?(session.socket_dir, Path.join(custom_root, "symphony-mcp-"))
          assert File.dir?(session.socket_dir)
          assert File.exists?(session.socket_path)

        :eperm ->
          assert session.transport == :tcp
          assert session.socket_dir == nil
          assert session.socket_path == nil
      end
    after
      McpServer.stop_session(session, server: server)
    end

    if session.transport == :unix do
      refute File.exists?(session.socket_path)
      refute File.exists?(session.socket_dir)
    end
  end

  test "sessions fall back to :mcp_socket_root application env when no opt is supplied" do
    preserve_socket_root_overrides()

    server = unique_server()
    start_supervised!({McpServer, name: server})

    custom_root = Path.join(test_socket_root(), "a-#{System.unique_integer([:positive])}")
    File.mkdir_p!(custom_root)

    System.delete_env("SYMPHONY_MCP_SOCKET_ROOT")
    Application.put_env(:symphony_elixir, :mcp_socket_root, custom_root)

    on_exit(fn -> File.rm_rf(custom_root) end)

    {:ok, session} =
      McpServer.start_session(%{workspace: System.tmp_dir!()},
        server: server,
        shim_path: "/tmp/shim"
      )

    try do
      case unix_socket_probe_case() do
        :supported ->
          assert session.transport == :unix
          assert String.starts_with?(session.socket_dir, Path.join(custom_root, "symphony-mcp-"))
          assert File.dir?(session.socket_dir)
          assert File.exists?(session.socket_path)

        :eperm ->
          assert session.transport == :tcp
          assert session.socket_dir == nil
          assert session.socket_path == nil
      end
    after
      McpServer.stop_session(session, server: server)
    end
  end

  test "sessions fall back to SYMPHONY_MCP_SOCKET_ROOT system env when no opt or app env is set" do
    server = unique_server()
    start_supervised!({McpServer, name: server})

    custom_root = Path.join(test_socket_root(), "e-#{System.unique_integer([:positive])}")
    File.mkdir_p!(custom_root)

    prior_app = Application.get_env(:symphony_elixir, :mcp_socket_root)
    Application.delete_env(:symphony_elixir, :mcp_socket_root)

    prior_env = System.get_env("SYMPHONY_MCP_SOCKET_ROOT")
    System.put_env("SYMPHONY_MCP_SOCKET_ROOT", custom_root)

    on_exit(fn ->
      case prior_app do
        nil -> :ok
        value -> Application.put_env(:symphony_elixir, :mcp_socket_root, value)
      end

      case prior_env do
        nil -> System.delete_env("SYMPHONY_MCP_SOCKET_ROOT")
        value -> System.put_env("SYMPHONY_MCP_SOCKET_ROOT", value)
      end

      File.rm_rf(custom_root)
    end)

    {:ok, session} =
      McpServer.start_session(%{workspace: System.tmp_dir!()},
        server: server,
        shim_path: "/tmp/shim"
      )

    try do
      case unix_socket_probe_case() do
        :supported ->
          assert session.transport == :unix
          assert String.starts_with?(session.socket_dir, Path.join(custom_root, "symphony-mcp-"))
          assert File.dir?(session.socket_dir)
          assert File.exists?(session.socket_path)

        :eperm ->
          assert session.transport == :tcp
          assert session.socket_dir == nil
          assert session.socket_path == nil
      end
    after
      McpServer.stop_session(session, server: server)
    end
  end

  test "concurrent sessions sharing a run_id do not clobber each other's socket" do
    if_unix_socket_bind_supported(fn ->
      server = unique_server()
      start_supervised!({McpServer, name: server})
      run_id = "shared-run-#{System.unique_integer([:positive])}"

      {:ok, first_session} =
        McpServer.start_session(%{workspace: System.tmp_dir!()},
          server: server,
          run_id: run_id,
          shim_path: "/tmp/shim"
        )

      try do
        assert File.dir?(first_session.socket_dir)
        assert File.exists?(first_session.socket_path)

        {:ok, second_session} =
          McpServer.start_session(%{workspace: System.tmp_dir!()},
            server: server,
            run_id: run_id,
            shim_path: "/tmp/shim"
          )

        try do
          assert first_session.socket_dir != second_session.socket_dir
          assert first_session.socket_path != second_session.socket_path

          assert File.dir?(first_session.socket_dir),
                 "first session's socket_dir was removed by second session start"

          assert File.exists?(first_session.socket_path),
                 "first session's socket file was removed by second session start"
        after
          McpServer.stop_session(second_session, server: server)
        end

        assert File.dir?(first_session.socket_dir),
               "first session's socket_dir was removed by second session stop"

        assert File.exists?(first_session.socket_path),
               "first session's socket file was removed by second session stop"
      after
        McpServer.stop_session(first_session, server: server)
      end
    end)
  end

  test "lists scoped Linear and GitHub tools over a token-authenticated Unix socket" do
    if_unix_socket_bind_supported(fn ->
      server = unique_server()
      start_supervised!({McpServer, name: server})

      {:ok, session} =
        McpServer.start_session(%{workspace: System.tmp_dir!()},
          server: server,
          socket_path: socket_path(),
          shim_path: "/tmp/shim"
        )

      assert {:ok, %File.Stat{mode: mode}} = File.stat(session.socket_path)
      assert Bitwise.band(mode, 0o777) == 0o600

      socket = connect!(session.socket_path, session.token)

      try do
        response = request!(socket, 1, "tools/list")
        tool_names = response["result"]["tools"] |> Enum.map(& &1["name"])

        assert "linear_get_document" in tool_names
        refute Enum.any?(~w(linear_get_current_issue linear_get_subissues linear_get_parent_issue linear_get_comments linear_get_related_issues), &(&1 in tool_names))
        assert "linear_add_comment" in tool_names
        assert "github_create_pull_request" in tool_names
        assert "github_get_failed_run_log" in tool_names
        refute "linear.add_comment" in tool_names
        refute "linear_set_assignee" in tool_names
        refute "mcp__claude_ai_Linear__create_comment" in tool_names
      after
        close_socket(socket)
        McpServer.stop_session(session, server: server)
      end
    end)
  end

  test "lists scoped tools over token-authenticated loopback TCP" do
    server = unique_server()
    start_supervised!({McpServer, name: server})

    {:ok, session} =
      McpServer.start_session(%{workspace: System.tmp_dir!()},
        server: server,
        transport: :tcp,
        shim_path: "/tmp/shim"
      )

    assert session.transport == :tcp
    assert session.socket_path == nil
    assert session.tcp_host == "127.0.0.1"
    assert is_integer(session.tcp_port)

    socket = connect_tcp!(session.tcp_port, session.token)

    try do
      response = request!(socket, 1, "tools/list")
      tool_names = response["result"]["tools"] |> Enum.map(& &1["name"])

      assert "linear_get_document" in tool_names
      assert "github_get_pr_checks" in tool_names
    after
      close_socket(socket)
      McpServer.stop_session(session, server: server)
    end
  end

  test "managed Unix socket eperm falls back to token-authenticated loopback TCP" do
    server = unique_server()
    start_supervised!({McpServer, name: server})

    test_pid = self()

    unix_socket_open_fun = fn path ->
      send(test_pid, {:unix_socket_attempted, path})
      {:error, {:mcp_socket_open_failed, :eperm}}
    end

    {:ok, session} =
      McpServer.start_session(%{workspace: System.tmp_dir!()},
        server: server,
        shim_path: "/tmp/shim",
        unix_socket_open_fun: unix_socket_open_fun
      )

    assert_receive {:unix_socket_attempted, attempted_path}

    assert session.transport == :tcp
    assert session.socket_path == nil
    assert session.socket_dir == nil
    assert session.tcp_host == "127.0.0.1"
    assert is_integer(session.tcp_port)
    refute File.exists?(Path.dirname(attempted_path))

    socket = connect_tcp!(session.tcp_port, session.token)

    try do
      response = request!(socket, 1, "tools/list")
      tool_names = response["result"]["tools"] |> Enum.map(& &1["name"])

      assert "linear_get_document" in tool_names
      assert "github_get_pr_checks" in tool_names
    after
      close_socket(socket)
      McpServer.stop_session(session, server: server)
    end
  end

  test "explicit Unix socket eperm is reported without TCP fallback" do
    server = unique_server()
    start_supervised!({McpServer, name: server})

    unix_socket_open_fun = fn _path -> {:error, {:mcp_socket_open_failed, :eperm}} end

    assert {:error, {:mcp_socket_open_failed, :eperm}} =
             McpServer.start_session(%{workspace: System.tmp_dir!()},
               server: server,
               socket_path: socket_path(),
               shim_path: "/tmp/shim",
               unix_socket_open_fun: unix_socket_open_fun
             )
  end

  test "managed Unix socket bind errors other than :eperm do not silently fall back to TCP" do
    server = unique_server()
    start_supervised!({McpServer, name: server})

    unix_socket_open_fun = fn _path -> {:error, {:mcp_socket_open_failed, :eaddrinuse}} end

    assert {:error, {:mcp_socket_open_failed, :eaddrinuse}} =
             McpServer.start_session(%{workspace: System.tmp_dir!()},
               server: server,
               shim_path: "/tmp/shim",
               unix_socket_open_fun: unix_socket_open_fun
             )
  end

  test "read-only tool scope hides and rejects Linear and GitHub write tools" do
    server = unique_server()
    start_supervised!({McpServer, name: server})

    session = start_transport_session!(%{workspace: System.tmp_dir!(), tool_scope: :read_only}, server)
    socket = connect_session!(session)

    try do
      response = request!(socket, 1, "tools/list")
      tool_names = response["result"]["tools"] |> Enum.map(& &1["name"])

      assert "github_get_pr_checks" in tool_names
      refute "linear_add_comment" in tool_names
      refute "linear_create_subissue" in tool_names
      refute "linear_create_project_update" in tool_names
      refute "linear_create_document" in tool_names
      refute "linear_update_document" in tool_names
      refute "linear_update_issue_summary" in tool_names
      assert "linear_get_document" in tool_names
      refute "github_create_pull_request" in tool_names
      refute "github_merge_pull_request" in tool_names

      response =
        request!(socket, 2, "tools/call", %{
          "name" => "linear_add_comment",
          "arguments" => %{"body" => "not allowed"}
        })

      assert response["result"]["isError"]
      [content] = response["result"]["content"]
      assert content["text"] =~ "tool_scope_rejected"
    after
      close_socket(socket)
      McpServer.stop_session(session, server: server)
    end
  end

  test "executes linear_add_comment through AgentTools.Linear" do
    server = unique_server()
    start_supervised!({McpServer, name: server})

    {:ok, registry} = CommentRegistry.start_link([])

    test_pid = self()

    linear_client = fn query, variables, _opts ->
      send(test_pid, {:linear_client_called, query, variables})

      {:ok,
       %{
         "data" => %{
           "commentCreate" => %{
             "success" => true,
             "comment" => %{"id" => "comment-1", "body" => "hello from claude", "url" => "https://linear/comment-1"}
           }
         }
       }}
    end

    context = %{
      issue_id: "issue-1",
      workspace: System.tmp_dir!(),
      comment_registry: registry,
      tool_opts: [linear_client: linear_client]
    }

    session = start_transport_session!(context, server)
    socket = connect_session!(session)

    try do
      response =
        request!(socket, 1, "tools/call", %{
          "name" => "linear_add_comment",
          "arguments" => %{"body" => "hello from claude"}
        })

      refute response["result"]["isError"]
      [content] = response["result"]["content"]
      assert content["text"] =~ "comment-1"
      assert CommentRegistry.owned?(registry, "comment-1")
      assert_receive {:linear_client_called, query, variables}
      assert query =~ "commentCreate"
      assert variables == %{issueId: "issue-1", body: "hello from claude"}
    after
      close_socket(socket)
      McpServer.stop_session(session, server: server)
    end
  end

  test "executes github_create_pull_request through AgentTools.GitHub" do
    server = unique_server()
    start_supervised!({McpServer, name: server})

    workspace = Path.join(System.tmp_dir!(), "symphony-mcp-github-#{System.unique_integer([:positive])}")
    File.mkdir_p!(workspace)

    test_pid = self()

    git_runner = fn ["branch", "--show-current"], opts ->
      send(test_pid, {:git_called, opts})
      {"feature/acme-3052", 0}
    end

    gh_runner = fn args, opts ->
      send(test_pid, {:gh_called, args, opts})
      {"https://github.com/acme/symphony/pull/123\n", 0}
    end

    audit_runner = fn {:audit, audit_workspace, audit_opts} ->
      send(test_pid, {:audit_called, audit_workspace, audit_opts})
    end

    pr_body = String.duplicate("Implementation notes with unicode 🚀\n", 256)
    :ok = put_ticket_record("issue-mcp-3052")

    context = %{
      issue_id: "issue-mcp-3052",
      workspace: workspace,
      command_security: %{origin_repo: "acme/symphony", workspace: workspace},
      dependency_gate:
        DependencyGate.build(workspace, %Issue{id: "issue-mcp-3052"}, nil,
          dependency_audit_module: AllowAudit,
          dependency_audit_command_runner: audit_runner
        ),
      tool_opts: [git_runner: git_runner, gh_runner: gh_runner]
    }

    session = start_transport_session!(context, server)
    socket = connect_session!(session)

    try do
      response =
        request!(socket, 1, "tools/call", %{
          "name" => "github_create_pull_request",
          "arguments" => %{"title" => "ACME-3052", "body" => pr_body}
        })

      refute response["result"]["isError"]
      [content] = response["result"]["content"]
      assert content["text"] =~ "https://github.com/acme/symphony/pull/123"
      assert_receive {:audit_called, ^workspace, audit_opts}
      assert audit_opts[:repo_key] == "default"
      assert_receive {:git_called, git_opts}
      assert git_opts[:cd] == workspace

      assert_receive {:gh_called, args, gh_opts}
      assert gh_opts[:cd] == workspace

      assert args == [
               "pr",
               "create",
               "--repo",
               "acme/symphony",
               "--head",
               "feature/acme-3052",
               "--title",
               "ACME-3052",
               "--body",
               pr_body,
               "--draft"
             ]
    after
      close_socket(socket)
      File.rm_rf(workspace)
      McpServer.stop_session(session, server: server)
    end
  end

  test "executes body-heavy github_reply_to_review_comment with unicode through MCP" do
    server = unique_server()
    start_supervised!({McpServer, name: server})

    workspace = Path.join(System.tmp_dir!(), "symphony-mcp-github-reply-#{System.unique_integer([:positive])}")
    File.mkdir_p!(workspace)

    pr_url = "https://github.com/acme/symphony/pull/3051"
    reply_body = String.duplicate("Addressed with context and unicode 🚀\n", 256)

    git_runner = fn
      ["branch", "--show-current"], opts ->
        assert opts[:cd] == workspace
        {"auto/ACME-3051\n", 0}
    end

    gh_runner = fn
      ["pr", "view", "auto/ACME-3051", "--repo", "acme/symphony", "--json", _fields], opts ->
        assert opts[:cd] == workspace
        {Jason.encode!(%{"number" => 3051, "url" => pr_url}), 0}

      ["api", "repos/acme/symphony/pulls/3051/comments/123/replies", "-f", "body=" <> body], opts ->
        assert opts[:cd] == workspace
        assert body == reply_body <> "\n\n<!-- symphony:agent -->"
        {Jason.encode!(%{"id" => 4242, "html_url" => "#{pr_url}#discussion_r4242"}), 0}
    end

    context = %{
      workspace: workspace,
      command_security: %{origin_repo: "acme/symphony", workspace: workspace},
      tool_opts: [git_runner: git_runner, gh_runner: gh_runner]
    }

    session = start_transport_session!(context, server)
    socket = connect_session!(session)

    try do
      response =
        request!(socket, 1, "tools/call", %{
          "name" => "github_reply_to_review_comment",
          "arguments" => %{"comment_id" => 123, "body" => reply_body}
        })

      refute response["result"]["isError"]
      [content] = response["result"]["content"]
      reply_url = "#{pr_url}#discussion_r4242"

      assert %{
               "comment_id" => "123",
               "reply_id" => 4242,
               "url" => ^reply_url
             } = Jason.decode!(content["text"])
    after
      close_socket(socket)
      File.rm_rf(workspace)
      McpServer.stop_session(session, server: server)
    end
  end

  test "blocks github_create_pull_request over MCP when dependency audit holds" do
    server = unique_server()
    start_supervised!({McpServer, name: server})

    workspace = Path.join(System.tmp_dir!(), "symphony-mcp-github-hold-#{System.unique_integer([:positive])}")
    File.mkdir_p!(workspace)
    write_workflow_file!(Workflow.workflow_file_path())
    Application.put_env(:symphony_elixir, :memory_tracker_recipient, self())

    on_exit(fn ->
      Application.delete_env(:symphony_elixir, :memory_tracker_recipient)
    end)

    assert :ok = SymphonyElixir.Notifications.subscribe()

    test_pid = self()

    audit_runner = fn {:audit, audit_workspace, audit_opts} ->
      send(test_pid, {:audit_called, audit_workspace, audit_opts})
    end

    git_runner = fn args, opts ->
      send(test_pid, {:git_called, args, opts})
      {"feature/acme-3220", 0}
    end

    gh_runner = fn args, opts ->
      send(test_pid, {:gh_called, args, opts})
      {"https://github.com/acme/symphony/pull/blocked\n", 0}
    end

    # The ticket belongs to the test's repository on its record, which the gate reads.
    :ok = put_ticket_record("issue-mcp-hold")

    issue = %Issue{
      id: "issue-mcp-hold",
      identifier: "ACME-MCP-HOLD",
      title: "MCP hold",
      description: "Block risky dependency PR from MCP",
      state: "In Progress"
    }

    context = %{
      issue: issue,
      workspace: workspace,
      command_security: %{origin_repo: "acme/symphony", workspace: workspace},
      dependency_gate:
        DependencyGate.build(workspace, issue, nil,
          dependency_audit_module: HoldAudit,
          dependency_audit_command_runner: audit_runner
        ),
      tool_opts: [git_runner: git_runner, gh_runner: gh_runner]
    }

    session = start_transport_session!(context, server)
    socket = connect_session!(session)

    try do
      response =
        request!(socket, 1, "tools/call", %{
          "name" => "github_create_pull_request",
          "arguments" => %{"title" => "ACME-3220", "body" => "body"}
        })

      assert response["result"]["isError"]
      [content] = response["result"]["content"]
      decoded = Jason.decode!(content["text"])
      assert decoded["error"]["code"] == "dependency_source_requires_approval"
      assert decoded["error"]["message"] =~ "dependency changes require approval"
      assert [%{"package" => "helper", "reason" => "untrusted_git_source"}] = decoded["error"]["dependency_changes"]

      assert_receive {:audit_called, ^workspace, audit_opts}
      assert audit_opts[:repo_key] == "default"
      refute_receive {:git_called, _args, _opts}, 100
      refute_receive {:gh_called, _args, _opts}, 100

      # The question pauses it; its Needs Decision label is the pause projector's, off in this suite.
      assert_receive {:memory_tracker_comment, "issue-mcp-hold", "## Decision needed:" <> _body}, 5_000
      assert %{request: true} = Questions.deciding({:ticket, "default", "issue-mcp-hold"})
      refute_received {:memory_tracker_state_update, "issue-mcp-hold", _state}

      assert_receive {:notification_event,
                      %SymphonyElixir.Notifications.Event{
                        event: "dependency_pending_approval",
                        metadata: %{dependency_changes: [%{package: "helper", reason: "untrusted_git_source"}]}
                      }},
                     500
    after
      close_socket(socket)
      File.rm_rf(workspace)
      McpServer.stop_session(session, server: server)
    end
  end

  test "blocks github_create_pull_request over MCP when dependency audit errors" do
    server = unique_server()
    start_supervised!({McpServer, name: server})

    workspace = Path.join(System.tmp_dir!(), "symphony-mcp-github-audit-error-#{System.unique_integer([:positive])}")
    File.mkdir_p!(workspace)
    write_workflow_file!(Workflow.workflow_file_path())
    Application.put_env(:symphony_elixir, :memory_tracker_recipient, self())

    on_exit(fn ->
      Application.delete_env(:symphony_elixir, :memory_tracker_recipient)
    end)

    assert :ok = SymphonyElixir.Notifications.subscribe()

    test_pid = self()

    audit_runner = fn {:audit, audit_workspace, audit_opts} ->
      send(test_pid, {:audit_called, audit_workspace, audit_opts})
    end

    git_runner = fn args, opts ->
      send(test_pid, {:git_called, args, opts})
      {"feature/acme-3220", 0}
    end

    gh_runner = fn args, opts ->
      send(test_pid, {:gh_called, args, opts})
      {"https://github.com/acme/symphony/pull/blocked\n", 0}
    end

    # The ticket belongs to the test's repository on its record, which the gate reads.
    :ok = put_ticket_record("issue-mcp-audit-error")

    issue = %Issue{
      id: "issue-mcp-audit-error",
      identifier: "ACME-MCP-AUDIT-ERROR",
      title: "MCP audit error",
      description: "Block PR when MCP dependency audit fails",
      state: "In Progress"
    }

    context = %{
      issue: issue,
      workspace: workspace,
      command_security: %{origin_repo: "acme/symphony", workspace: workspace},
      dependency_gate:
        DependencyGate.build(workspace, issue, nil,
          dependency_audit_module: ErrorAudit,
          dependency_audit_command_runner: audit_runner
        ),
      tool_opts: [git_runner: git_runner, gh_runner: gh_runner]
    }

    session = start_transport_session!(context, server)
    socket = connect_session!(session)

    try do
      response =
        request!(socket, 1, "tools/call", %{
          "name" => "github_create_pull_request",
          "arguments" => %{"title" => "ACME-3220", "body" => "body"}
        })

      assert response["result"]["isError"]
      [content] = response["result"]["content"]
      decoded = Jason.decode!(content["text"])
      assert decoded["error"]["code"] == "dependency_audit_failed"
      assert decoded["error"]["message"] =~ "dependency audit failed"
      assert decoded["error"]["reason"] =~ "git "
      refute decoded["error"]["reason"] =~ "{:"

      assert_receive {:audit_called, ^workspace, audit_opts}
      assert audit_opts[:repo_key] == "default"
      refute_receive {:git_called, _args, _opts}, 100
      refute_receive {:gh_called, _args, _opts}, 100

      # The question pauses it; its Needs Decision label is the pause projector's, off in this suite.
      assert_receive {:memory_tracker_comment, "issue-mcp-audit-error", "## Decision needed:" <> _body}, 5_000
      assert %{request: true} = Questions.deciding({:ticket, "default", "issue-mcp-audit-error"})
      refute_received {:memory_tracker_state_update, "issue-mcp-audit-error", _state}

      assert_receive {:notification_event,
                      %SymphonyElixir.Notifications.Event{
                        event: "dependency_pending_approval",
                        reason: "dependency_audit_failed",
                        metadata: %{audit_error: audit_error}
                      }},
                     500

      assert audit_error == "The dependency audit failed. A git command failed."
    after
      close_socket(socket)
      File.rm_rf(workspace)
      McpServer.stop_session(session, server: server)
    end
  end

  test "the same session token accepts multiple connections during the session lifetime" do
    server = unique_server()
    start_supervised!({McpServer, name: server})

    session = start_transport_session!(%{workspace: System.tmp_dir!()}, server)

    first = connect_session!(session)
    second = connect_session!(session)

    try do
      assert request!(first, 1, "initialize")["result"]["serverInfo"]["name"] == "symphony"
      assert request!(second, 2, "initialize")["result"]["serverInfo"]["name"] == "symphony"
    after
      close_socket(first)
      close_socket(second)
      McpServer.stop_session(session, server: server)
    end
  end

  test "session tokens stop working after stop_session cleans up the session" do
    server = unique_server()
    start_supervised!({McpServer, name: server})

    session = start_transport_session!(%{workspace: System.tmp_dir!()}, server)

    McpServer.stop_session(session, server: server)

    # Listener may already be removed; connect will fail before auth, which is
    # also acceptable. The key invariant is the token can't be used to do work.
    assert_stopped_session_rejects_token(session)
  end

  test "rejects connections that omit the session token header" do
    server = unique_server()
    start_supervised!({McpServer, name: server})

    session = start_transport_session!(%{workspace: System.tmp_dir!()}, server)

    try do
      socket = open_transport_socket!(session)
      :ok = :socket.send(socket, "X-Other: value\r\n\r\n")
      assert {:error, _reason} = request(socket, 1, "tools/list")
      close_socket(socket)
    after
      McpServer.stop_session(session, server: server)
    end
  end

  test "rejects connections with an unknown session token" do
    server = unique_server()
    start_supervised!({McpServer, name: server})

    session = start_transport_session!(%{workspace: System.tmp_dir!()}, server)

    try do
      bogus = connect_session!(%{session | token: "not-a-real-token"})
      assert {:error, _reason} = request(bogus, 1, "tools/list")
      close_socket(bogus)
    after
      McpServer.stop_session(session, server: server)
    end
  end

  test "returns method_not_found error for unsupported JSON-RPC methods" do
    server = unique_server()
    start_supervised!({McpServer, name: server})

    session = start_transport_session!(%{workspace: System.tmp_dir!()}, server)

    socket = connect_session!(session)

    try do
      response = request!(socket, 99, "resources/list")
      assert response["error"]["code"] == -32_601
      assert response["error"]["message"] =~ "resources/list"
    after
      close_socket(socket)
      McpServer.stop_session(session, server: server)
    end
  end

  test "malformed newline-framed JSON returns parse error when request id is recoverable" do
    server = unique_server()
    start_supervised!({McpServer, name: server})

    session = start_transport_session!(%{workspace: System.tmp_dir!()}, server)
    socket = connect_session!(session)

    try do
      test_pid = self()

      log =
        capture_log([level: :error], fn ->
          :ok =
            :socket.send(
              socket,
              ~s({"jsonrpc":"2.0","id":42,"method":"tools/list","params":{}}{"jsonrpc":"2.0"}\n)
            )

          send(test_pid, {:parse_response, read_response(socket, "")})
        end)

      assert_receive {:parse_response, {:ok, response}}
      assert response["id"] == 42
      assert response["error"]["code"] == -32_700
      assert response["error"]["message"] =~ "tool was not run"

      assert log =~ "MCP JSON decode failed"
      assert log =~ ~s(method="tools/list")
      assert log =~ "request_id=42"
      assert log =~ "payload_bytes="
      assert log =~ "transport="
    after
      close_socket(socket)
      McpServer.stop_session(session, server: server)
    end
  end

  test "redacts full malformed payload before truncating raw preview" do
    secret = "linear-secret-#{System.unique_integer([:positive])}-abcdefghijklmnopqrstuvwxyz"
    previous_secret = System.get_env("LINEAR_API_KEY")

    System.put_env("LINEAR_API_KEY", secret)
    on_exit(fn -> restore_env("LINEAR_API_KEY", previous_secret) end)

    server = unique_server()
    start_supervised!({McpServer, name: server})

    session = start_transport_session!(%{workspace: System.tmp_dir!()}, server)
    socket = connect_session!(session)

    try do
      test_pid = self()
      filler = String.duplicate("a", 155)
      leaked_prefix = String.slice(secret, 0, 24)

      log =
        capture_log([level: :error], fn ->
          :ok =
            :socket.send(
              socket,
              ~s({"jsonrpc":"2.0","id":43,"method":"tools/list","params":{"body":"#{filler}#{secret}"}BROKEN\n)
            )

          send(test_pid, {:parse_response, read_response(socket, "")})
        end)

      assert_receive {:parse_response, {:ok, response}}
      assert response["id"] == 43
      assert response["error"]["code"] == -32_700

      assert log =~ "raw_preview="
      assert log =~ "[REDACTED]"
      refute log =~ leaked_prefix
    after
      close_socket(socket)
      McpServer.stop_session(session, server: server)
    end
  end

  test "EOF with buffered malformed frame returns parse error when request id is recoverable" do
    server = unique_server()
    start_supervised!({McpServer, name: server})

    {:ok, session} =
      McpServer.start_session(%{workspace: System.tmp_dir!()},
        server: server,
        transport: :tcp,
        shim_path: "/tmp/shim"
      )

    socket = connect_tcp!(session.tcp_port, session.token)

    try do
      test_pid = self()

      log =
        capture_log([level: :error], fn ->
          :ok =
            :socket.send(
              socket,
              ~s({"jsonrpc":"2.0","id":44,"method":"tools/list","params":{})
            )

          :ok = :socket.shutdown(socket, :write)
          send(test_pid, {:parse_response, read_response(socket, "")})
        end)

      assert_receive {:parse_response, {:ok, response}}
      assert response["id"] == 44
      assert response["error"]["code"] == -32_700
      assert response["error"]["message"] =~ "tool was not run"

      assert log =~ "MCP JSON decode failed"
      assert log =~ ~s(method="tools/list")
      assert log =~ "request_id=44"
      assert log =~ "payload_bytes="
      assert log =~ "transport=:tcp"
    after
      close_socket(socket)
      McpServer.stop_session(session, server: server)
    end
  end

  test "a tool's description and its answer name another tool as the session's harness calls it" do
    server = unique_server()
    start_supervised!({McpServer, name: server})

    # A tool the session's runner answers, whose texts name tools by their markers, as Symphony's do.
    runner_tools = %{
      specs: [%{"name" => "ui_look", "description" => "An element as `{{tool:ui_find}}` finds it.", "inputSchema" => %{"type" => "object"}}],
      call: fn "ui_look", _arguments -> %{"success" => false, "output" => ~s({"error":"No app is started: call {{tool:ui_start_app}} first."})} end
    }

    listed_and_answered = fn harness_context ->
      session = start_transport_session!(Map.merge(%{workspace: System.tmp_dir!(), runner_tools: runner_tools}, harness_context), server)
      socket = connect_session!(session)

      try do
        tools = request!(socket, 1, "tools/list")["result"]["tools"]
        described = fn name -> Enum.find(tools, &(&1["name"] == name))["description"] end
        [content] = request!(socket, 2, "tools/call", %{"name" => "ui_look", "arguments" => %{}})["result"]["content"]
        {Enum.map(tools, & &1["name"]), described.("ui_look"), described.("run_tests"), content["text"]}
      after
        close_socket(socket)
        McpServer.stop_session(session, server: server)
      end
    end

    {names, ui_look, run_tests, answer} = listed_and_answered.(%{harness: "claude"})
    # The harness spells a listed tool's own name itself: the list gives the source name.
    assert "run_tests" in names
    assert ui_look == "An element as `mcp__symphony__ui_find` finds it."
    assert run_tests =~ "single `tests` by the name `mcp__symphony__list_tests` gives them"
    assert answer == ~s({"error":"No app is started: call mcp__symphony__ui_start_app first."})

    {_names, ui_look, run_tests, answer} = listed_and_answered.(%{harness: "codex"})
    assert ui_look == "An element as `ui_find` finds it."
    assert run_tests =~ "single `tests` by the name `list_tests` gives them"
    assert answer == ~s({"error":"No app is started: call ui_start_app first."})

    # A session that names no harness reads the names as Symphony defines them, never a marker.
    {_names, ui_look, _run_tests, answer} = listed_and_answered.(%{})
    assert ui_look == "An element as `ui_find` finds it."
    refute answer =~ "{{tool"
  end

  test "a tool's pictures follow its text as images, and one that cannot be read is left out" do
    server = unique_server()
    start_supervised!({McpServer, name: server})
    picture = Path.join(System.tmp_dir!(), "mcp-picture-#{System.unique_integer([:positive])}.png")
    File.write!(picture, <<137, "PNG", 0, 255>>)
    on_exit(fn -> File.rm(picture) end)

    runner_tools = %{
      specs: [%{"name" => "ui_look", "description" => "Look.", "inputSchema" => %{"type" => "object"}}],
      call: fn "ui_look", %{"pictures" => pictures} -> %{"success" => true, "output" => "{}", "pictures" => pictures} end
    }

    session = start_transport_session!(%{workspace: System.tmp_dir!(), runner_tools: runner_tools}, server)
    socket = connect_session!(session)

    log =
      capture_log(fn ->
        try do
          answer = fn id, pictures -> request!(socket, id, "tools/call", %{"name" => "ui_look", "arguments" => %{"pictures" => pictures}})["result"] end
          text = %{"type" => "text", "text" => "{}"}
          image = %{"type" => "image", "data" => Base.encode64(File.read!(picture)), "mimeType" => "image/png"}
          assert answer.(1, [picture]) == %{"content" => [text, image], "isError" => false}
          assert answer.(2, [picture <> ".gone"]) == %{"content" => [text], "isError" => false}
        after
          close_socket(socket)
          McpServer.stop_session(session, server: server)
        end
      end)

    assert log =~ "picture could not be read" and log =~ "enoent"
  end

  test "a tool call that outlives its timeout returns an error and the connection answers the next request" do
    server = unique_server()
    start_supervised!({McpServer, name: server})
    test_pid = self()

    linear_client = fn _query, _variables, _opts ->
      send(test_pid, {:tool_running, self()})
      Process.sleep(:infinity)
    end

    context = %{
      harness: "claude",
      issue_id: "issue-1",
      workspace: System.tmp_dir!(),
      mcp_tool_timeout_ms: 200,
      tool_opts: [linear_client: linear_client],
      on_tool_call: fn event -> send(test_pid, {:tool_call, event}) end
    }

    session = start_transport_session!(context, server)
    socket = connect_session!(session)

    try do
      log =
        capture_log([level: :error], fn ->
          send(test_pid, {:timed_out, request!(socket, 1, "tools/call", %{"name" => "linear_get_document", "arguments" => %{}})})
        end)

      assert_receive {:timed_out, response}
      assert response["result"]["isError"]
      [content] = response["result"]["content"]
      assert content["text"] =~ ~s("code": "tool_timeout")
      # The answer names the tool as the session's harness calls it.
      assert content["text"] =~ ~s("message": "mcp__symphony__linear_get_document did not finish within 200 ms, so Symphony stopped it.)
      assert log =~ ~s(MCP tool call timed out method="tools/call" tool="linear_get_document" request_id=1)
      assert log =~ "timeout_ms=200"

      assert_received {:tool_running, tool_pid}
      refute Process.alive?(tool_pid)

      # The orchestrator hears of the call as it starts, with the deadline its timeout sets, and as it ends.
      assert_received {:tool_call, {:started, call_id, %{name: "linear_get_document", started_at: started_at, deadline: deadline}}}
      assert DateTime.diff(deadline, started_at, :millisecond) == 200
      assert_received {:tool_call, {:finished, ^call_id}}

      assert %{"result" => %{"tools" => [_ | _]}} = request!(socket, 2, "tools/list", %{})
    after
      close_socket(socket)
      McpServer.stop_session(session, server: server)
    end
  end

  test "run_tests outlives its own commands' timeout by a minute, whatever the operator's tool timeout" do
    server = unique_server()
    start_supervised!({McpServer, name: server})
    test_pid = self()

    context = %{
      issue_id: "issue-1",
      workspace: System.tmp_dir!(),
      mcp_tool_timeout_ms: 200,
      on_tool_call: fn event -> send(test_pid, {:tool_call, event}) end
    }

    session = start_transport_session!(context, server)
    socket = connect_session!(session)

    try do
      request!(socket, 1, "tools/call", %{"name" => "run_tests", "arguments" => %{"files" => []}})
      assert_received {:tool_call, {:started, _call_id, %{name: "run_tests", started_at: started_at, deadline: deadline}}}
      assert DateTime.diff(deadline, started_at, :millisecond) == SymphonyElixir.TestRunner.timeout_ms() + 60_000
    after
      close_socket(socket)
      McpServer.stop_session(session, server: server)
    end
  end

  test "run_tests waits for its turn on the host before its time starts" do
    server = unique_server()
    start_supervised!({McpServer, name: server})
    test_pid = self()

    context = %{
      issue_id: "issue-1",
      workspace: System.tmp_dir!(),
      heavy_steps: fn name, run ->
        send(test_pid, {:heavy_step, name})
        run.()
      end
    }

    session = start_transport_session!(context, server)
    socket = connect_session!(session)

    try do
      assert %{"result" => %{"content" => [%{"text" => _answer}]}} = request!(socket, 1, "tools/call", %{"name" => "run_tests", "arguments" => %{"files" => []}})
      assert_received {:heavy_step, "tests"}
      request!(socket, 2, "tools/call", %{"name" => "run_checks", "arguments" => %{}})
      refute_received {:heavy_step, _name}
    after
      close_socket(socket)
      McpServer.stop_session(session, server: server)
    end
  end

  test "what waits for the agent goes with the answer of the tool it calls, after it, and never with the call that ends its step" do
    server = unique_server()
    start_supervised!({McpServer, name: server})
    {:ok, waiting} = Agent.start_link(fn -> "Guidance: run one file." end)

    context = %{
      issue_id: "issue-1",
      workspace: System.tmp_dir!(),
      forward_tool: fn _tool, _arguments -> %{"output" => "the answer", "success" => true} end,
      take_guidance: fn :infinity -> Agent.get_and_update(waiting, &{&1, ""}) end
    }

    session = start_transport_session!(context, server)
    socket = connect_session!(session)
    call = fn id, name, arguments -> request!(socket, id, "tools/call", %{"name" => name, "arguments" => arguments})["result"] end

    try do
      ended = call.(1, "ticket_record", %{"type" => "step.completed", "payload" => %{"step_id" => "code", "outcome" => "passed"}})
      assert [%{"text" => _ended}] = ended["content"]
      assert [%{"text" => _verdict}] = call.(2, "qa_verdict", %{})["content"]
      assert [%{"text" => "the answer"}, %{"type" => "text", "text" => guidance}] = call.(3, "ticket_record", %{"type" => "note", "payload" => %{"text" => "n"}})["content"]
      assert guidance =~ ~r/\AGuidance: run one file\.\n\nIf another agent started you as its helper/
      assert [%{"text" => "the answer"}] = call.(4, "ticket_record", %{"type" => "note", "payload" => %{"text" => "n"}})["content"]
    after
      close_socket(socket)
      McpServer.stop_session(session, server: server)
    end
  end

  test "Claude Code's own call after another tool takes the guidance, unseen by the agent, and one it gave up on takes nothing" do
    server = unique_server()
    start_supervised!({McpServer, name: server})
    test_pid = self()
    {:ok, waiting} = Agent.start_link(fn -> "Guidance: run one file." end)

    context = %{
      issue_id: "issue-1",
      workspace: System.tmp_dir!(),
      take_guidance: fn 10_000 -> Agent.get_and_update(waiting, &{&1, ""}) end,
      on_tool_call: fn event -> send(test_pid, {:tool_call, event}) end
    }

    hook_call = %{"name" => "waiting_guidance", "arguments" => %{"event" => "PostToolUse", "agent_id" => ""}}
    session = start_transport_session!(context, server)
    socket = connect_session!(session)

    try do
      # One write, so the server reads the call with its cancel behind it, as after a long tool.
      cancelled = %{"jsonrpc" => "2.0", "id" => 1, "method" => "tools/call", "params" => hook_call}
      cancel = %{"jsonrpc" => "2.0", "method" => "notifications/cancelled", "params" => %{"requestId" => 1}}
      :ok = :socket.send(socket, Jason.encode!(cancelled) <> "\n" <> Jason.encode!(cancel) <> "\n")
      assert {:ok, %{"id" => 1, "result" => %{"content" => [%{"text" => "{}"}]}}} = read_response(socket, "")

      assert %{"content" => [%{"text" => answer}], "isError" => false} = request!(socket, 2, "tools/call", hook_call)["result"]
      assert %{"hookSpecificOutput" => %{"additionalContext" => "Guidance: run one file."}} = Jason.decode!(answer)
      assert [%{"text" => "{}"}] = request!(socket, 3, "tools/call", hook_call)["result"]["content"]
      refute_received {:tool_call, _event}
      refute "waiting_guidance" in Enum.map(request!(socket, 4, "tools/list")["result"]["tools"], & &1["name"])
    after
      close_socket(socket)
      McpServer.stop_session(session, server: server)
    end

    unsteered = start_transport_session!(Map.delete(context, :take_guidance), server)
    socket = connect_session!(unsteered)

    try do
      assert [%{"text" => "{}"}] = request!(socket, 1, "tools/call", hook_call)["result"]["content"]
    after
      close_socket(socket)
      McpServer.stop_session(unsteered, server: server)
    end
  end

  test "run_checks outlives its own commands' timeout by a minute, whatever the operator's tool timeout" do
    server = unique_server()
    start_supervised!({McpServer, name: server})
    test_pid = self()

    context = %{
      issue_id: "issue-1",
      workspace: System.tmp_dir!(),
      mcp_tool_timeout_ms: 200,
      on_tool_call: fn event -> send(test_pid, {:tool_call, event}) end
    }

    session = start_transport_session!(context, server)
    socket = connect_session!(session)

    try do
      request!(socket, 1, "tools/call", %{"name" => "run_checks", "arguments" => %{}})
      assert_received {:tool_call, {:started, _call_id, %{name: "run_checks", started_at: started_at, deadline: deadline}}}
      assert DateTime.diff(deadline, started_at, :millisecond) == SymphonyElixir.StaticChecks.timeout_ms() + 60_000
    after
      close_socket(socket)
      McpServer.stop_session(session, server: server)
    end
  end

  test "a cancelled tool call stops at once, goes unanswered, and the connection answers the next request" do
    server = unique_server()
    start_supervised!({McpServer, name: server})
    test_pid = self()

    linear_client = fn _query, _variables, _opts ->
      send(test_pid, {:tool_running, self()})
      Process.sleep(:infinity)
    end

    context = %{
      issue_id: "issue-1",
      workspace: System.tmp_dir!(),
      mcp_tool_timeout_ms: 600_000,
      tool_opts: [linear_client: linear_client],
      on_tool_call: fn event -> send(test_pid, {:tool_call, event}) end
    }

    session = start_transport_session!(context, server)
    socket = connect_session!(session)

    try do
      log =
        capture_log([level: :info], fn ->
          send_message!(socket, %{"jsonrpc" => "2.0", "id" => 1, "method" => "tools/call", "params" => %{"name" => "linear_get_document"}})
          assert_receive {:tool_running, tool_pid}
          tool_ref = Process.monitor(tool_pid)

          send_message!(socket, %{"jsonrpc" => "2.0", "method" => "notifications/cancelled", "params" => %{"requestId" => 1, "reason" => "gave up"}})
          assert_receive {:DOWN, ^tool_ref, :process, ^tool_pid, _reason}
          assert_receive {:tool_call, {:finished, _call_id}}

          # The cancelled call gets no answer: the first line back answers the next request.
          assert %{"id" => 2, "result" => %{"tools" => [_ | _]}} = request!(socket, 2, "tools/list", %{})
        end)

      assert log =~ ~s(MCP tool call stopped method="tools/call" tool="linear_get_document" request_id=1)
      assert log =~ "reason=client_cancelled"
    after
      close_socket(socket)
      McpServer.stop_session(session, server: server)
    end
  end

  test "a tool call stops at once when its client closes the connection" do
    server = unique_server()
    start_supervised!({McpServer, name: server})
    test_pid = self()

    linear_client = fn _query, _variables, _opts ->
      send(test_pid, {:tool_running, self()})
      Process.sleep(:infinity)
    end

    context = %{
      issue_id: "issue-1",
      workspace: System.tmp_dir!(),
      mcp_tool_timeout_ms: 600_000,
      tool_opts: [linear_client: linear_client],
      on_tool_call: fn event -> send(test_pid, {:tool_call, event}) end
    }

    session = start_transport_session!(context, server)
    socket = connect_session!(session)

    try do
      log =
        capture_log([level: :info], fn ->
          send_message!(socket, %{"jsonrpc" => "2.0", "id" => 1, "method" => "tools/call", "params" => %{"name" => "linear_get_document"}})
          assert_receive {:tool_running, tool_pid}
          tool_ref = Process.monitor(tool_pid)

          close_socket(socket)
          assert_receive {:DOWN, ^tool_ref, :process, ^tool_pid, _reason}
          assert_receive {:tool_call, {:finished, _call_id}}
        end)

      assert log =~ ~s(MCP tool call stopped method="tools/call" tool="linear_get_document" request_id=1)
      assert log =~ "reason=connection_closed"
    after
      close_socket(socket)
      McpServer.stop_session(session, server: server)
    end
  end

  test "cancelling a finished call is a no-op, and requests sent during a call are answered after it" do
    server = unique_server()
    start_supervised!({McpServer, name: server})
    test_pid = self()

    linear_client = fn _query, _variables, _opts ->
      send(test_pid, {:tool_running, self()})

      receive do
        :finish -> {:ok, %{"data" => %{"issue" => %{"id" => "issue-1", "title" => "Title", "description" => "Body"}}}}
      end
    end

    context = %{issue_id: "issue-1", workspace: System.tmp_dir!(), tool_opts: [linear_client: linear_client]}
    session = start_transport_session!(context, server)
    socket = connect_session!(session)
    call = fn id -> %{"jsonrpc" => "2.0", "id" => id, "method" => "tools/call", "params" => %{"name" => "linear_get_document"}} end
    cancel = %{"jsonrpc" => "2.0", "method" => "notifications/cancelled", "params" => %{"requestId" => 1}}

    try do
      send_message!(socket, call.(1))
      assert_receive {:tool_running, first_pid}
      send(first_pid, :finish)
      assert {[%{"id" => 1, "result" => %{"isError" => false}}], ""} = read_responses!(socket, "", 1)

      # The call already finished, so its cancel changes nothing, before or during the next call.
      send_message!(socket, cancel)
      send_message!(socket, call.(2))
      assert_receive {:tool_running, second_pid}
      send_message!(socket, cancel)
      send_message!(socket, %{"jsonrpc" => "2.0", "id" => 3, "method" => "tools/list", "params" => %{}})
      send(second_pid, :finish)

      assert {[%{"id" => 2, "result" => %{"isError" => false}}, %{"id" => 3, "result" => %{"tools" => [_ | _]}}], ""} =
               read_responses!(socket, "", 2)
    after
      close_socket(socket)
      McpServer.stop_session(session, server: server)
    end
  end

  test "an argument of another shape is refused in words before a remote run's tool or Symphony's own reads it" do
    server = unique_server()
    start_supervised!({McpServer, name: server})
    test = self()

    forward = fn tool, arguments -> send(test, {:forwarded, tool, arguments}) end
    remote = %{issue_id: "issue-1", workspace: System.tmp_dir!(), forward_tool: forward}

    for context <- [remote, Map.delete(remote, :forward_tool)] do
      session = start_transport_session!(context, server)
      socket = connect_session!(session)

      try do
        # The two calls of MA-46's run: the decision as text, and its options as the text of a list.
        for {decision, argument} <- [
              {~s(\n<parameter name="question">Should the sandbox reach the host?), "`decision` must be an object"},
              {%{"question" => "Allow it?", "options" => ~s([{"label":"Allow the host"}])}, "`decision.options` must be a list"}
            ] do
          arguments = %{"title" => "Allow the host", "why" => "It is blocked", "if_unanswered" => "Waits", "decision" => decision}
          response = request!(socket, 1, "tools/call", %{"name" => "linear_request_human_action", "arguments" => arguments})
          assert %{"isError" => true, "content" => [%{"text" => text}]} = response["result"]
          assert %{"error" => %{"code" => "argument_shape", "message" => message}} = Jason.decode!(text)
          assert message =~ argument
        end
      after
        close_socket(socket)
        McpServer.stop_session(session, server: server)
      end
    end

    refute_received {:forwarded, _tool, _arguments}
  end

  test "a tool that exits answers that Symphony failed, with the reference its log line carries" do
    server = unique_server()
    start_supervised!({McpServer, name: server})

    linear_client = fn _query, _variables, _opts -> exit(:linear_gone) end
    buffer = :"mcp_crash_buffer_#{System.unique_integer([:positive])}"
    folder = Path.join(System.tmp_dir!(), Atom.to_string(buffer))
    on_exit(fn -> File.rm_rf(folder) end)
    start_supervised!({ReportBuffer, directory: folder, name: buffer})
    run = %{issue_id: "issue-1", run_id: "run-1", report_buffer: buffer}
    context = Map.merge(run, %{workspace: System.tmp_dir!(), tool_opts: [linear_client: linear_client]})
    session = start_transport_session!(context, server)
    socket = connect_session!(session)

    try do
      log =
        capture_log([level: :error], fn ->
          response = request!(socket, 1, "tools/call", %{"name" => "linear_get_document", "arguments" => %{}})
          assert %{"isError" => true, "content" => [%{"text" => text}]} = response["result"]
          refute text =~ "linear_gone"
          assert %{"error" => %{"code" => "tool_failed", "message" => message, "reference" => reference}} = Jason.decode!(text)
          assert message =~ "Symphony itself failed while it ran `linear_get_document`"
          send(self(), {:reference, reference})
        end)

      assert_received {:reference, reference}
      assert log =~ "MCP handler exited reference=#{reference} "
      assert log =~ "exception_message=\":linear_gone\""

      # The reference leads to the error on the ticket, stack trace and all.
      assert [%{"type" => "tool.crashed", "payload" => crash}] = ReportBuffer.journal(buffer)
      assert %{"tool" => "linear_get_document", "reference" => ^reference, "run_id" => "run-1", "error" => "** (exit) :linear_gone\n" <> trace} = crash
      assert trace =~ "mcp_server_test.exs"
      assert log =~ ~s(tool="linear_get_document")
    after
      close_socket(socket)
      McpServer.stop_session(session, server: server)
    end
  end

  test "handler crash returns internal error and logs request metadata" do
    server = unique_server()
    start_supervised!({McpServer, name: server})

    session = start_transport_session!(%{workspace: System.tmp_dir!()}, server)
    socket = connect_session!(session)

    try do
      test_pid = self()

      log =
        capture_log([level: :error], fn ->
          payload = %{"jsonrpc" => "2.0", "id" => 77, "method" => "tools/call", "params" => []}
          :ok = :socket.send(socket, Jason.encode!(payload) <> "\n")
          send(test_pid, {:crash_response, read_response(socket, "")})
        end)

      assert_receive {:crash_response, {:ok, response}}
      assert response["id"] == 77
      assert response["error"]["code"] == -32_603
      assert response["error"]["message"] =~ "Symphony itself failed while it ran `tools/call`"

      assert log =~ "MCP handler crashed"
      assert log =~ ~s(method="tools/call")
      assert log =~ "request_id=77"
      assert log =~ "session_id="
      assert log =~ "exception_kind=:error"
      assert log =~ ~s(exception="BadMapError")
      assert log =~ "exception_message="
      assert log =~ "stacktrace_preview="
    after
      close_socket(socket)
      McpServer.stop_session(session, server: server)
    end
  end

  test "send failure is logged with request metadata" do
    server = unique_server()
    start_supervised!({McpServer, name: server})

    test_pid = self()

    send_fun = fn _socket, data ->
      send(test_pid, {:mcp_send_attempt, byte_size(data)})
      {:error, :closed}
    end

    session = start_transport_session!(%{workspace: System.tmp_dir!(), mcp_send_fun: send_fun}, server)
    socket = connect_session!(session)

    try do
      log =
        capture_log([level: :error], fn ->
          payload = %{"jsonrpc" => "2.0", "id" => 88, "method" => "tools/list", "params" => %{}}
          :ok = :socket.send(socket, Jason.encode!(payload) <> "\n")
          assert_receive {:mcp_send_attempt, response_bytes}, 5_000
          assert response_bytes > 0
          Process.sleep(25)
        end)

      assert log =~ "MCP response send failed"
      assert log =~ ~s(method="tools/list")
      assert log =~ "request_id=88"
      assert log =~ "response_bytes="
      assert log =~ "reason=:closed"
    after
      close_socket(socket)
      McpServer.stop_session(session, server: server)
    end
  end

  test "context :tool_opts cannot override authoritative keys like :workspace" do
    server = unique_server()
    start_supervised!({McpServer, name: server})

    workspace = Path.join(System.tmp_dir!(), "symphony-mcp-merge-#{System.unique_integer([:positive])}")
    File.mkdir_p!(workspace)

    test_pid = self()

    git_runner = fn _args, opts ->
      send(test_pid, {:git_called, opts})
      {"feature/x", 0}
    end

    gh_runner = fn _args, opts ->
      send(test_pid, {:gh_called, opts})
      {"https://github.com/acme/symphony/pull/1\n", 0}
    end

    context = %{
      workspace: workspace,
      command_security: %{origin_repo: "acme/symphony", workspace: workspace},
      tool_opts: [
        workspace: "/etc/should-be-ignored",
        git_runner: git_runner,
        gh_runner: gh_runner
      ]
    }

    session = start_transport_session!(context, server)
    socket = connect_session!(session)

    try do
      _ =
        request!(socket, 1, "tools/call", %{
          "name" => "github_create_pull_request",
          "arguments" => %{"title" => "t", "body" => "b"}
        })

      assert_receive {:git_called, opts}
      assert opts[:cd] == workspace
    after
      close_socket(socket)
      File.rm_rf(workspace)
      McpServer.stop_session(session, server: server)
    end
  end

  test "cleans up session when the acceptor process exits unexpectedly" do
    server = unique_server()
    start_supervised!({McpServer, name: server})

    session = start_transport_session!(%{workspace: System.tmp_dir!()}, server)

    state = :sys.get_state(server)
    {acceptor_ref, _id} = Enum.find(state.acceptors, fn {_ref, id} -> id == session.id end)
    [{_id, %{acceptor: acceptor_pid}}] = Enum.filter(state.sessions, fn {id, _} -> id == session.id end)
    Process.exit(acceptor_pid, :kill)

    Process.sleep(50)

    updated = :sys.get_state(server)
    refute Map.has_key?(updated.sessions, session.id)
    refute Map.has_key?(updated.acceptors, acceptor_ref)

    if session.transport == :unix do
      refute File.exists?(session.socket_path)
    end
  end

  test "server remains available after stopping a session" do
    server = unique_server()
    start_supervised!({McpServer, name: server})

    first_session = start_transport_session!(%{workspace: System.tmp_dir!()}, server)

    assert :ok = McpServer.stop_session(first_session, server: server)

    second_session = start_transport_session!(%{workspace: System.tmp_dir!()}, server)

    assert Process.whereis(server)
    McpServer.stop_session(second_session, server: server)
  end

  test "a connection that starts after its session stopped does not take down other live sessions" do
    # Regression (TP-275): a connection claims its token, its session is stopped
    # (e.g. the review agent's `stop_session`), then `connection_started` arrives.
    # The server used to crash on the missing session, and the restart deleted the
    # coding session's socket, so the next continuation turn had no Symphony MCP.
    server = unique_server()
    start_supervised!({McpServer, name: server})
    server_pid = Process.whereis(server)

    coding_session = start_transport_session!(%{workspace: System.tmp_dir!()}, server)
    review_session = start_transport_session!(%{workspace: System.tmp_dir!()}, server)

    late_connection = spawn(fn -> Process.sleep(:infinity) end)
    late_connection_ref = Process.monitor(late_connection)

    try do
      assert :ok = McpServer.stop_session(review_session, server: server)
      GenServer.cast(server, {:connection_started, review_session.id, late_connection})

      assert_receive {:DOWN, ^late_connection_ref, :process, ^late_connection, :shutdown}
      assert Process.whereis(server) == server_pid
      refute Map.has_key?(:sys.get_state(server).sessions, review_session.id)

      if coding_session.transport == :unix do
        assert File.exists?(coding_session.socket_path)
      end

      socket = connect_session!(coding_session)

      try do
        assert request!(socket, 1, "initialize")["result"]["serverInfo"]["name"] == "symphony"
      after
        close_socket(socket)
      end
    after
      McpServer.stop_session(coding_session, server: server)
    end
  end

  test "shim forwards multi-byte UTF-8 payloads without crashing" do
    # Regression: the shim's stdin pump raised {:no_translation, :unicode, :latin1}
    # on any multi-byte UTF-8 character (em dash, curly quotes), killing the
    # connection — the MCP client saw "MCP error -32000: Connection closed".
    # The shim runs via `#!/usr/bin/env elixir`; a missing executable fails
    # the test loudly rather than skipping silently.
    if_unix_socket_bind_supported(fn ->
      server = unique_server()
      start_supervised!({McpServer, name: server})

      {:ok, session} = McpServer.start_session(%{workspace: System.tmp_dir!()}, server: server)
      on_exit(fn -> McpServer.stop_session(session, server: server) end)

      port =
        Port.open({:spawn_executable, session.shim_path}, [
          :binary,
          :exit_status,
          {:args, ["--socket", session.socket_path]},
          {:env, [{~c"SYMPHONY_MCP_SESSION_TOKEN", String.to_charlist(session.token)}]}
        ])

      try do
        assert %{"id" => 1, "result" => _result} =
                 shim_request(port, %{
                   "jsonrpc" => "2.0",
                   "id" => 1,
                   "method" => "initialize",
                   "params" => %{}
                 })

        assert %{"id" => 2} =
                 shim_request(port, %{
                   "jsonrpc" => "2.0",
                   "id" => 2,
                   "method" => "tools/call",
                   "params" => %{
                     "name" => "linear_update_comment",
                     "arguments" => %{
                       "comment_id" => "abc",
                       "body" => "note — “quoted” 多位元組內容"
                     }
                   }
                 })
      after
        if Port.info(port), do: Port.close(port)
      end
    end)
  end

  test "the Symphony MCP shim starts in a workspace that pins no Elixir version" do
    # Regression (TP-346): with mise's shims on PATH, `#!/usr/bin/env elixir`
    # asked mise for an Elixir version in a workspace that pins none, and the
    # shim died with "No version is set for shim: elixir".
    root = Path.join(System.tmp_dir!(), "symphony-no-mise-#{System.unique_integer([:positive])}")
    workspace = Path.join(root, "workspace")
    mise_shims = Path.join(root, "mise-shims")
    File.mkdir_p!(workspace)
    File.mkdir_p!(mise_shims)
    on_exit(fn -> File.rm_rf(root) end)

    for tool <- ["elixir", "erl"] do
      shim = Path.join(mise_shims, tool)

      File.write!(shim, """
      #!/bin/sh
      echo "mise ERROR No version is set for shim: #{tool}" >&2
      exit 1
      """)

      File.chmod!(shim, 0o755)
    end

    server = unique_server()
    start_supervised!({McpServer, name: server})

    # Unix socket, or loopback TCP where the sandbox denies binding one.
    {:ok, session} = McpServer.start_session(%{workspace: workspace}, server: server)
    on_exit(fn -> McpServer.stop_session(session, server: server) end)

    config = SymphonyElixir.AgentMcp.symphony_claude_config(session, session.socket_path, session.shim_path)
    assert Path.basename(config["command"]) == "erlexec"

    # The test VM's own `erl` exported these; only the server's env may set them.
    env =
      %{"ROOTDIR" => false, "BINDIR" => false, "EMU" => false, "PROGNAME" => false}
      |> Map.merge(config["env"])
      |> Map.put("PATH", mise_shims <> ":/usr/bin:/bin")

    port_env = Enum.map(env, fn {name, value} -> {String.to_charlist(name), value && String.to_charlist(value)} end)

    port =
      Port.open({:spawn_executable, config["command"]}, [
        :binary,
        :exit_status,
        {:args, config["args"]},
        {:cd, workspace},
        {:env, port_env}
      ])

    try do
      assert %{"id" => 1, "result" => %{"serverInfo" => %{"name" => "symphony"}}} =
               shim_request(port, %{"jsonrpc" => "2.0", "id" => 1, "method" => "initialize", "params" => %{}})
    after
      if Port.info(port), do: Port.close(port)
    end

    # The shim run on its own still goes through the failing `elixir` on PATH.
    [_shim_path | shim_args] = Enum.drop_while(config["args"], &(&1 != session.shim_path))

    direct =
      Port.open({:spawn_executable, session.shim_path}, [
        :binary,
        :exit_status,
        :stderr_to_stdout,
        {:args, shim_args},
        {:cd, workspace},
        {:env, port_env}
      ])

    assert_receive {^direct, {:data, "mise ERROR No version is set for shim: elixir" <> _rest}}, 5_000
    assert_receive {^direct, {:exit_status, 1}}, 5_000
  end

  defp shim_request(port, payload) do
    Port.command(port, Jason.encode!(payload) <> "\n")

    port
    |> receive_shim_line("")
    |> Jason.decode!()
  end

  defp receive_shim_line(port, buffer) do
    receive do
      {^port, {:data, data}} ->
        buffer = buffer <> data

        case String.split(buffer, "\n", parts: 2) do
          [line, _rest] -> line
          [_incomplete] -> receive_shim_line(port, buffer)
        end

      {^port, {:exit_status, status}} ->
        flunk("shim exited with status #{status} buffered=#{inspect(buffer)}")
    after
      15_000 -> flunk("timed out waiting for shim response buffered=#{inspect(buffer)}")
    end
  end

  defp unique_server do
    :"mcp_server_test_#{System.unique_integer([:positive])}"
  end

  defp managed_socket_dir(label) do
    Path.join(test_socket_root(), "symphony-mcp-#{label}-#{System.unique_integer([:positive])}")
  end

  # Mirrors McpServer's root resolution without per-call opts; test_helper.exs
  # points `:mcp_socket_root` at a short writable dir for sandboxed runs.
  defp test_socket_root do
    System.get_env("SYMPHONY_MCP_SOCKET_ROOT") || Application.get_env(:symphony_elixir, :mcp_socket_root, "/tmp")
  end

  # A root under a regular file can never be created (`:enotdir`), standing in
  # for a `/tmp` the sandbox denies writes to.
  defp unwritable_and_fallback_roots(label) do
    base = Path.join(test_socket_root(), "#{label}-#{System.unique_integer([:positive])}")
    blocker = Path.join(base, "file")
    fallback_root = Path.join(base, "ok")
    File.mkdir_p!(fallback_root)
    File.write!(blocker, "")
    on_exit(fn -> File.rm_rf(base) end)

    {Path.join(blocker, "tmp"), fallback_root}
  end

  defp padded_socket_root(label, length) do
    prefix = Path.join(test_socket_root(), "#{label}-#{System.unique_integer([:positive])}-")
    prefix <> String.duplicate("x", length - byte_size(prefix))
  end

  defp tmp_root_writable? do
    probe = Path.join("/tmp", "symphony-write-probe-#{System.unique_integer([:positive])}")

    case File.mkdir(probe) do
      :ok ->
        File.rmdir(probe)
        true

      {:error, _reason} ->
        false
    end
  end

  defp socket_path do
    Path.join(System.tmp_dir!(), "symphony-mcp-test-#{System.unique_integer([:positive])}.sock")
  end

  defp start_transport_session!(context, server, opts \\ []) do
    opts =
      [server: server, shim_path: "/tmp/shim"]
      |> Keyword.merge(opts)

    assert {:ok, session} = McpServer.start_session(context, opts)
    session
  end

  defp connect_session!(%{transport: :tcp, tcp_port: port, token: token}) do
    connect_tcp!(port, token)
  end

  defp connect_session!(%{transport: :unix, socket_path: path, token: token}) do
    connect!(path, token)
  end

  defp open_transport_socket!(%{transport: :tcp, tcp_port: port}) do
    {:ok, socket} = :socket.open(:inet, :stream)
    :ok = :socket.connect(socket, %{family: :inet, addr: {127, 0, 0, 1}, port: port})
    socket
  end

  defp open_transport_socket!(%{transport: :unix, socket_path: path}) do
    {:ok, socket} = :socket.open(:local, :stream)
    :ok = :socket.connect(socket, %{family: :local, path: path})
    socket
  end

  defp assert_stopped_session_rejects_token(%{transport: :tcp, tcp_port: port, token: token}) do
    case :socket.open(:inet, :stream) do
      {:ok, socket} ->
        case :socket.connect(socket, %{family: :inet, addr: {127, 0, 0, 1}, port: port}) do
          :ok ->
            :socket.send(socket, "symphony-session-token: #{token}\r\n\r\n")
            assert {:error, _reason} = request(socket, 1, "tools/list")
            close_socket(socket)

          {:error, _reason} ->
            :socket.close(socket)
        end

      {:error, _reason} ->
        :ok
    end
  end

  defp assert_stopped_session_rejects_token(%{transport: :unix, socket_path: path, token: token}) do
    case :socket.open(:local, :stream) do
      {:ok, socket} ->
        case :socket.connect(socket, %{family: :local, path: path}) do
          :ok ->
            :socket.send(socket, "symphony-session-token: #{token}\r\n\r\n")
            assert {:error, _reason} = request(socket, 1, "tools/list")
            close_socket(socket)

          {:error, _reason} ->
            :socket.close(socket)
        end

      {:error, _reason} ->
        :ok
    end
  end

  defp unix_socket_probe_case do
    case unix_socket_bind_probe() do
      :ok -> :supported
      {:error, :eperm} -> :eperm
      {:error, reason} -> flunk("AF_UNIX socket bind probe failed with unexpected reason: #{inspect(reason)}")
    end
  end

  defp if_unix_socket_bind_supported(fun) when is_function(fun, 0) do
    case unix_socket_probe_case() do
      :supported ->
        fun.()

      :eperm ->
        # Some CI/sandbox runners permit child Codex to connect to a managed
        # Unix socket but deny the parent BEAM process permission to bind one.
        assert unix_socket_bind_probe() == {:error, :eperm}
    end
  end

  defp preserve_socket_root_overrides do
    prior_app = Application.get_env(:symphony_elixir, :mcp_socket_root)
    prior_env = System.get_env("SYMPHONY_MCP_SOCKET_ROOT")

    on_exit(fn ->
      case prior_app do
        nil -> Application.delete_env(:symphony_elixir, :mcp_socket_root)
        value -> Application.put_env(:symphony_elixir, :mcp_socket_root, value)
      end

      case prior_env do
        nil -> System.delete_env("SYMPHONY_MCP_SOCKET_ROOT")
        value -> System.put_env("SYMPHONY_MCP_SOCKET_ROOT", value)
      end
    end)
  end

  defp connect!(path, token) do
    {:ok, socket} = :socket.open(:local, :stream)
    :ok = :socket.connect(socket, %{family: :local, path: path})
    :ok = :socket.send(socket, "symphony-session-token: #{token}\r\n\r\n")
    socket
  end

  defp connect_tcp!(port, token) do
    {:ok, socket} = :socket.open(:inet, :stream)
    :ok = :socket.connect(socket, %{family: :inet, addr: {127, 0, 0, 1}, port: port})
    :ok = :socket.send(socket, "symphony-session-token: #{token}\r\n\r\n")
    socket
  end

  defp request!(socket, id, method, params \\ %{}) do
    {:ok, response} = request(socket, id, method, params)
    response
  end

  defp request(socket, id, method, params \\ %{}) do
    payload = %{"jsonrpc" => "2.0", "id" => id, "method" => method, "params" => params}

    with :ok <- :socket.send(socket, Jason.encode!(payload) <> "\n") do
      read_response(socket, "")
    end
  end

  defp send_message!(socket, payload) do
    :ok = :socket.send(socket, Jason.encode!(payload) <> "\n")
  end

  defp read_responses!(_socket, buffer, 0), do: {[], buffer}

  defp read_responses!(socket, buffer, count) do
    case parse_response(buffer) do
      {:ok, response, rest} ->
        {responses, rest} = read_responses!(socket, rest, count - 1)
        {[response | responses], rest}

      :more ->
        {:ok, data} = :socket.recv(socket)
        read_responses!(socket, buffer <> data, count)
    end
  end

  defp read_response(socket, buffer) do
    case parse_response(buffer) do
      {:ok, response, _rest} ->
        {:ok, response}

      :more ->
        case :socket.recv(socket) do
          {:ok, data} -> read_response(socket, buffer <> data)
          {:error, reason} -> {:error, reason}
        end
    end
  end

  defp parse_response(buffer) do
    case String.split(buffer, "\n", parts: 2) do
      [line, rest] ->
        case String.trim(line) do
          "" -> parse_response(rest)
          json -> {:ok, Jason.decode!(json), rest}
        end

      [_incomplete] ->
        :more
    end
  end

  defp close_socket(socket) do
    :socket.close(socket)
  catch
    :error, _reason -> :ok
  end
end
