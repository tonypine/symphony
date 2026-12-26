defmodule SymphonyElixir.Runner.GitTest do
  # Pushes in parts are driven against Symphony's git endpoint in
  # `SymphonyElixir.RemoteRuns.GitEndpointTest` ("Cloudflare's limits on a push").
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias SymphonyElixir.Runner.{Git, ReportBuffer, RunApiClient}

  test "the run token is read from the runner's environment, nil when the host agent put none" do
    previous = System.get_env("SYMPHONY_RUN_TOKEN")
    on_exit(fn -> if previous, do: System.put_env("SYMPHONY_RUN_TOKEN", previous), else: System.delete_env("SYMPHONY_RUN_TOKEN") end)

    System.put_env("SYMPHONY_RUN_TOKEN", "token-1")
    assert Git.run_token_from_environment() == "token-1"
    System.delete_env("SYMPHONY_RUN_TOKEN")
    assert Git.run_token_from_environment() == nil
  end

  test "GitHub's branch would be taken only when it has commits the checkout lacks and they merge" do
    root = Path.join(System.tmp_dir!(), "runner-git-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf(root) end)
    File.mkdir_p!(root)
    git!(root, ["init", "-q", "-b", "work"])
    commit!(root, "first")

    commit_file! = fn branch, name, text ->
      git!(root, ["checkout", "-q", branch])
      File.write!(Path.join(root, name), text)
      git!(root, ["add", "."])
      commit!(root, name)
      root |> git!(["rev-parse", "HEAD"]) |> String.trim()
    end

    base = commit_file!.("work", "shared.txt", "base\n")
    git!(root, ["branch", "main"])
    origin_at = &git!(root, ["update-ref", "refs/remotes/origin/main", &1])

    refute Git.takes_origin_branch?(root, "main"), "GitHub has no such branch"
    origin_at.(base)
    refute Git.takes_origin_branch?(root, "main"), "nothing new"

    clean = commit_file!.("main", "new.txt", "new\n")
    conflicting = commit_file!.("main", "shared.txt", "main's\n")
    head = commit_file!.("work", "shared.txt", "the run's\n")
    origin_at.(clean)
    assert Git.takes_origin_branch?(root, "main")
    origin_at.(conflicting)
    refute Git.takes_origin_branch?(root, "main"), "it conflicts"

    # The checkout stays as it was.
    assert root |> git!(["rev-parse", "HEAD"]) |> String.trim() == head
    assert git!(root, ["status", "--porcelain"]) == ""
  end

  describe "the files that conflicted" do
    setup do
      root = Path.join(System.tmp_dir!(), "runner-git-#{System.unique_integer([:positive])}")
      on_exit(fn -> File.rm_rf(root) end)
      File.mkdir_p!(root)
      git!(root, ["init", "-q", "-b", "work"])
      write!(root, %{"a b.txt" => "base\n", "other.txt" => "base\n"})
      git!(root, ["branch", "main"])
      %{root: root, head: write!(root, %{"a b.txt" => "work\n", "mine.txt" => "mine\n"})}
    end

    defp write!(root, files) do
      for {name, text} <- files, do: File.write!(Path.join(root, name), text)
      git!(root, ["add", "."])
      commit!(root, "change")
      root |> git!(["rev-parse", "HEAD"]) |> String.trim()
    end

    defp main_changes!(root, files) do
      git!(root, ["checkout", "-q", "main"])
      write!(root, files)
      git!(root, ["checkout", "-q", "work"])
    end

    # The merge as an agent makes it: its conflicts settled with `files`, then committed.
    defp merge!(root, files) do
      identity = ["-c", "user.name=t", "-c", "user.email=t@example.com"]
      System.cmd("git", identity ++ ["merge", "-q", "--no-edit", "main"], cd: root, stderr_to_stdout: true)
      if files != %{}, do: write!(root, files)
    end

    test "are the ones of every merge made since, whatever they were settled as, and no other file", %{root: root, head: head} do
      main_changes!(root, %{"a b.txt" => "main\n", "other.txt" => "main\n"})
      # Settled as the base branch has it: the branch no longer changes the file.
      merge!(root, %{"a b.txt" => "main\n"})
      assert Git.conflicted_files(root, head) == ["a b.txt"]

      settled = write!(root, %{"other.txt" => "work\n"})
      main_changes!(root, %{"other.txt" => "main again\n"})
      merge!(root, %{"other.txt" => "both\n"})
      assert Enum.sort(Git.conflicted_files(root, head)) == ["a b.txt", "other.txt"]
      assert Git.conflicted_files(root, settled) == ["other.txt"]
    end

    test "are not known with no head to start from, no merge that conflicted, or a branch that was rebased", %{root: root, head: head} do
      assert Git.conflicted_files(root, nil) == nil
      assert Git.conflicted_files(root, head) == nil

      main_changes!(root, %{"new.txt" => "new\n"})
      merge!(root, %{})
      assert Git.conflicted_files(root, head) == nil

      git!(root, ["reset", "-q", "--hard", "main"])
      assert Git.conflicted_files(root, head) == nil
    end

    test "leave out one settled by removing it", %{root: root, head: head} do
      main_changes!(root, %{"a b.txt" => "main\n", "mine.txt" => "main\n"})
      merge!(root, %{"a b.txt" => "both\n", "mine.txt" => "both\n"})
      assert Enum.sort(Git.conflicted_files(root, head)) == ["a b.txt", "mine.txt"]

      File.rm!(Path.join(root, "mine.txt"))
      write!(root, %{})
      assert Git.conflicted_files(root, head) == ["a b.txt"]
    end

    test "are not known when git cannot make a merge again", %{root: root, head: head} do
      git!(root, ["checkout", "-q", "--orphan", "unrelated"])
      git!(root, ["rm", "-rfq", "."])
      write!(root, %{"unrelated.txt" => "x\n"})
      git!(root, ["checkout", "-q", "work"])
      git!(root, ["-c", "user.name=t", "-c", "user.email=t@example.com", "merge", "-q", "--no-edit", "--allow-unrelated-histories", "unrelated"])
      assert Git.conflicted_files(root, head) == nil
    end
  end

  describe "a command that reaches Symphony" do
    setup do
      root = Path.join(System.tmp_dir!(), "runner-git-#{System.unique_integer([:positive])}")
      seed = Path.join(root, "seed")
      File.mkdir_p!(seed)
      on_exit(fn -> File.rm_rf(root) end)

      git!(seed, ["init", "-q", "-b", "main"])
      commit!(seed, "base")
      %{root: root, seed: seed, origin: Path.join(root, "origin.git")}
    end

    defp git!(directory, args) do
      {output, 0} = System.cmd("git", args, cd: directory, stderr_to_stdout: true)
      output
    end

    defp commit!(directory, message),
      do: git!(directory, ["-c", "user.name=t", "-c", "user.email=t@example.com", "commit", "-q", "--allow-empty", "-m", message])

    # A client whose Symphony gives `answers` in turn; `:back` answers, and its git endpoint is there from then on.
    defp start_client(context, answers, options \\ []) do
      {:ok, left} = Agent.start_link(fn -> answers end)
      test = self()

      plug = fn conn ->
        send(test, :asked)
        left |> Agent.get_and_update(fn [next | rest] -> {next, rest} end) |> answer(conn, context)
      end

      start_supervised!({ReportBuffer, directory: Path.join(context.root, "buffer"), on_append: fn -> :ok end})

      client = [
        api_url: "https://symphony.test/run-api/run-1",
        run_token: fn -> "token" end,
        on_stop: fn _reason -> :ok end,
        backoff_ms: {1, 4},
        req_options: [plug: plug]
      ]

      start_supervised!({RunApiClient, client ++ options})
    end

    defp answer(:away, conn, _context), do: Req.Test.transport_error(conn, :econnrefused)
    defp answer(:answers, conn, _context), do: Req.Test.json(conn, %{})

    defp answer(:back, conn, context) do
      git!(context.root, ["clone", "-q", "--bare", context.seed, context.origin])
      Req.Test.json(conn, %{})
    end

    defp clone(context), do: Git.run(["clone", "-q", context.origin, "clone"], context.root, fn -> "token" end)

    test "is run again once a Symphony out of reach answers", context do
      start_client(context, [:away, :away, :back])
      capture_log(fn -> assert {:ok, _output} = clone(context) end)
    end

    test "is run once more when Symphony answers again already, and no more than once", context do
      start_client(context, [:back, :answers, :answers])
      assert {:ok, _output} = clone(context)

      File.rm_rf!(context.origin)
      assert {:error, _output} = Git.run(["fetch", "-q"], Path.join(context.root, "clone"), fn -> "token" end)
      for _asked <- 1..3, do: assert_received(:asked)
      refute_received :asked
    end

    test "ends with git's error when Symphony stays away, and with no client to ask", context do
      assert {:error, _output} = clone(context)

      start_client(context, [:away, :away], unreachable_wait_ms: 0)
      capture_log(fn -> assert {:error, _output} = clone(context) end)
    end

    test "is not run again when Symphony refused it", context do
      start_client(context, [:back, :answers])
      assert {:ok, _output} = clone(context)
      git!(context.seed, ["push", "-q", context.origin, "main"])
      commit!(context.seed, "theirs")
      git!(context.seed, ["push", "-q", context.origin, "main"])

      copy = Path.join(context.root, "clone")
      commit!(copy, "mine")
      assert {:error, output} = Git.run(["push", "origin", "main"], copy, fn -> "token" end)
      assert output =~ "rejected"
      for _asked <- 1..2, do: assert_received(:asked)
      refute_received :asked
    end
  end
end
