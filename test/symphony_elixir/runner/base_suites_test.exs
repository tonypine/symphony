defmodule SymphonyElixir.Runner.BaseSuitesTest do
  # A real repository with a branch of its own work, and desktop jobs of the test's.
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias SymphonyElixir.RepoManifest.Product
  alias SymphonyElixir.Runner.{BaseSuites, Prepare}

  @manifest """
  version: 6
  status: mapped
  facts_hash: 0123456789abcdef
  toolchain:
    host: macos
    prepare:
      - {run: sh prepare.sh, source: test}
  products:
    - name: App
      kind: frontend
      platform: macos
      path: macos
      source: Package.swift
      e2e: {tool: xcuitest, run: xcodebuild test -scheme Base, needs: [desktop]}
    - {name: Other, kind: frontend, platform: macos, path: macos, source: Package.swift}
  """

  @e2e %Product.E2e{tool: "xcuitest", run: "xcodebuild test -scheme Ticket", needs: [:desktop]}
  @app %Product{name: "App", kind: :frontend, platform: :macos, path: "macos", e2e: @e2e}

  setup do
    home = Path.join(System.tmp_dir!(), "base suites #{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf(home) end)
    workspace = Path.join(home, "workspace")
    File.mkdir_p!(Path.join(workspace, ".symphony"))
    git!(workspace, ["init", "-q", "-b", "main"])
    File.write!(Path.join(workspace, ".symphony/manifest.yml"), @manifest)
    File.write!(Path.join(workspace, "prepare.sh"), "echo prepared > prepared.txt\n")
    commit!(workspace, "base")
    git!(workspace, ["update-ref", "refs/remotes/origin/main", "HEAD"])
    git!(workspace, ["checkout", "-q", "-b", "ticket"])
    File.write!(Path.join(workspace, "new.txt"), "the ticket's\n")
    commit!(workspace, "ticket")
    # A hook of the repository's that would fail the checkout.
    hook = Path.join(workspace, ".git/hooks/post-checkout")
    File.mkdir_p!(Path.dirname(hook))
    File.write!(hook, "#!/bin/sh\nexit 1\n")
    File.chmod!(hook, 0o755)
    %{workspace: workspace, base: Path.join(home, "base")}
  end

  test "runs the suite of the commit the ticket branched from, prepared, beside the workspace, and leaves nothing", ctx do
    test = self()

    jobs = fn context, [suite], deadline ->
      send(test, {:ran, context.workspace, suite.e2e.run, deadline, File.ls!(context.workspace)})
      {:ok, [{suite, 65, "printed"}], "output"}
    end

    # A worktree a stopped run left there.
    git!(ctx.workspace, ["-c", "core.hooksPath=/dev/null", "worktree", "add", "--detach", "--no-checkout", ctx.base])
    File.write!(Path.join(ctx.base, "left.txt"), "left\n")

    deadline = deadline()
    assert run(ctx, jobs, %{}, deadline) == {:ran, 65, "printed"}
    base = ctx.base
    assert_received {:ran, ^base, "xcodebuild test -scheme Base", ^deadline, files}
    assert "prepared.txt" in files
    refute "new.txt" in files
    refute "left.txt" in files
    gone!(ctx)
  end

  test "a commit with no such suite, no manifest, a prepare that fails or no base commit is not run, saying why", ctx do
    never = fn _context, _products, _deadline -> flunk("a suite ran") end
    assert run(ctx, never, %{product: %{@app | name: "Other"}}) == {:not_run, "it has no such suite"}
    assert {:not_run, "it could not be checked out: exit status 128: " <> _git} = run(ctx, never, %{base_branch: "gone"})

    base!(ctx, "prepare.sh", "echo broken; exit 3\n")
    assert run(ctx, never) == {:not_run, "its `sh prepare.sh` failed: exit status 3: broken"}
    base!(ctx, "prepare.sh", "sleep 5\n")
    assert run(ctx, never, %{}, deadline(1_500)) == {:not_run, "its `sh prepare.sh` failed: no result before the step's timeout"}
    base!(ctx, ".symphony/manifest.yml", "version: 99\n")
    assert run(ctx, never) == {:not_run, "its manifest could not be read"}
    gone!(ctx)
  end

  test "a run with no result or that could not run says why, and the worktree is removed even when it crashes", ctx do
    assert run(ctx, fn _context, _products, _deadline -> {:timeout, ""} end) == {:not_run, "it gave no result before the step's timeout"}
    assert run(ctx, fn _context, _products, _deadline -> {:could_not_run, "the host refused it", ""} end) == {:not_run, "the host refused it"}
    assert_raise RuntimeError, fn -> run(ctx, fn _context, _products, _deadline -> raise "gone" end) end
    gone!(ctx)
  end

  test "a command that cannot start is why it did not run, and a worktree that stays is logged", ctx do
    log =
      capture_log(fn ->
        never = fn _context, _products, _deadline -> flunk("a suite ran") end
        options = [desktop_jobs: never, run_command: fn _line, _directory, _env, _timeout -> {:error, :enoent} end]
        assert BaseSuites.run(%{workspace: ctx.workspace, run_id: "run-1"}, @app, deadline(), options) == {:not_run, "it could not be checked out: :enoent"}
      end)

    assert log =~ "of run run-1 could not be removed: {:error, :enoent}"
  end

  defp run(ctx, jobs, changed \\ %{}, deadline \\ deadline()) do
    {product, changed} = Map.pop(changed, :product, @app)
    context = Map.merge(%{workspace: ctx.workspace, base_branch: "main"}, changed)
    BaseSuites.run(context, product, deadline, desktop_jobs: jobs, run_command: Prepare.command_runner(nil))
  end

  defp deadline(ms \\ 30_000), do: System.monotonic_time(:millisecond) + ms

  defp gone!(ctx) do
    refute File.exists?(ctx.base)
    assert [_the_workspace_alone] = ctx.workspace |> git!(["worktree", "list", "--porcelain"]) |> String.split("\n") |> Enum.filter(&String.starts_with?(&1, "worktree "))
    assert git!(ctx.workspace, ["status", "--porcelain"]) == ""
  end

  # Main's `path` becomes `text`, and the ticket branches from there.
  defp base!(ctx, path, text) do
    File.write!(Path.join(ctx.workspace, path), text)
    commit!(ctx.workspace, "base")
    git!(ctx.workspace, ["update-ref", "refs/remotes/origin/main", "HEAD"])
  end

  defp commit!(directory, message) do
    git!(directory, ["add", "-A"])
    git!(directory, ["-c", "user.email=test@example.com", "-c", "user.name=Test", "commit", "-q", "-m", message])
  end

  defp git!(directory, args) do
    {output, 0} = System.cmd("git", args, cd: directory, stderr_to_stdout: true)
    output
  end
end
