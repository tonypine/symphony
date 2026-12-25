defmodule SymphonyElixir.RemoteRuns.HostRunPushTest do
  # A host run from its dispatch to GitHub taking its push, through the real parts: the dispatcher,
  # the runner's preparation and walk, its reports and git over HTTP to Symphony's endpoint, and the
  # push gate. Only the agent's turns are scripted, and a bare repository stands in for GitHub. The
  # repository has a push check, as Symphony's own has, and the sandbox is kept between runs.
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.{BuildInfo, Infrastructure, ManagedClone, Questions, TicketEvents, WorkflowSource}
  alias SymphonyElixir.ClaudeCode.Release
  alias SymphonyElixir.Infrastructure.{CommandStream, RunnerTarball}
  alias SymphonyElixir.RemoteRuns.{Dispatcher, RunQuestions}
  alias SymphonyElixir.Runner.{Answers, ReportBuffer, RunApiClient, Steers, Walk}
  alias SymphonyElixirWeb.Endpoint

  @issue_id "issue-1"
  @ticket %{repo_key: "web", issue_id: @issue_id, identifier: "SY-1"}
  @branch "auto/SY-1"
  @app_env [Endpoint, :managed_clone_url_base, :remote_runs_github_git_runner, :host_agent, :host_dispatcher]
  @manifest """
  version: 7
  status: empty
  toolchain:
    lint:
      - {check: test -e README.md, files: ["**/*.ex"], cost: fast, tool: other, source: README.md}
  shared:
    - {paths: ["**/*"], reaches: []}
  """

  # An agent of the test's: each turn calls the script with the step and the workspace.
  defmodule ScriptedHarness do
    def start_session(workspace, options), do: {:ok, %{workspace: workspace, options: options}}

    def run_turn(session, prompt, _issue, _turn_options) do
      [_turn, step] = Regex.run(~r/This turn is the `([a-z0-9_]+)` step/, prompt)
      send(session.options[:test], {:turn, step, prompt})
      session.options[:script].(step, session.workspace)
      payload = %{step_id: step, mode: "delegated", title: step, outcome: "passed"}
      %{"success" => true} = session.options[:forward_tool].("ticket_record", %{"type" => "step.completed", "payload" => payload})
      {:ok, %{}}
    end

    def stop_session(_session), do: :ok
  end

  setup do
    :ok = RunStore.clear()
    root = Path.join(System.tmp_dir!(), "symphony-host-run-push-#{System.unique_integer([:positive])}")
    previous = Map.new(@app_env, &{&1, Application.get_env(:symphony_elixir, &1)})
    Application.delete_env(:symphony_elixir, :host_dispatcher)
    Application.put_env(:symphony_elixir, :managed_clone_url_base, Path.join(root, "remotes") <> "/")
    Application.put_env(:symphony_elixir, :remote_runs_github_git_runner, &Workspace.safe_git/2)

    runners = Path.join(root, "runners")
    File.mkdir_p!(runners)
    for platform <- RunnerTarball.platforms(), do: File.write!(Path.join(runners, RunnerTarball.file_name(BuildInfo.runner_tree(), platform)), "runner")
    Application.put_env(:symphony_elixir, :host_agent, Keyword.put(previous.host_agent || [], :runner_dir, runners))
    :ok = Infrastructure.put_image_pull_credential("puller", "fake-pull-token")

    server = [server: true, http: [ip: {127, 0, 0, 1}, port: 0], secret_key_base: String.duplicate("s", 64)]
    Application.put_env(:symphony_elixir, Endpoint, Keyword.merge(previous[Endpoint] || [], server))
    start_supervised!({Endpoint, []})
    {:ok, {_ip, port}} = Bandit.PhoenixAdapter.server_info(Endpoint, :http)

    on_exit(fn ->
      Enum.each(previous, fn
        {key, nil} -> Application.delete_env(:symphony_elixir, key)
        {key, value} -> Application.put_env(:symphony_elixir, key, value)
      end)

      RunStore.clear()
      File.rm_rf(root)
    end)

    github = github!(root)
    write_symphony!(root)
    :ok = ManagedClone.sync("web", "acme/web", Path.join([root, "clones", "acme/web"]))
    {:ok, system_config} = Config.system()
    :ok = WorkflowSource.refresh_all(system_config)
    :ok = put_ticket_record(@issue_id, "web")
    {:ok, _pending} = CommandStream.connect(host!(), nil)

    %{root: root, port: port, github: github, workspace: Path.join(root, "workspace"), person: Path.join(root, "seed")}
  end

  test "a later run in a kept sandbox pushes, with main merged in on GitHub since and no check for its change", context do
    assert run!(context, "run-1", commits("notes.txt")) == {:done, :handed_off}
    assert_pushed(context)

    update_branch_on_github!(context, "from_main.ex")
    assert run!(context, "run-2", commits("more.txt")) == {:done, :handed_off}
    assert_pushed(context)
    assert files(context) |> Enum.filter(&(&1 in ["notes.txt", "from_main.ex", "more.txt"])) == ["from_main.ex", "more.txt", "notes.txt"]
    assert refusals() == []
  end

  test "an unformatted file is formatted and committed by Symphony, the agent told only of the finding no tool fixes, and the branch pushed", context do
    # A formatter in the shape a manifest declares: its check names the files with a double space, its fix takes it out.
    toolchain = ~S"""
      format:
        - name: fmt
          check: |-
            perl -ne 'die "$ARGV:$.: not formatted\n" if /  /' {files}
          fix: perl -pi -e 's/  / /g' {files}
          files: ["**/*.ex"]
          cost: fast
          tool: other
          source: README.md
      lint:
        - name: words
          check: |-
            perl -ne 'die "$ARGV:$.: a TODO\n" if /TODO/' {files}
          files: ["**/*.ex"]
          cost: fast
          tool: other
          source: README.md
    """

    declare_toolchain!(context, toolchain)

    script = fn
      "code", workspace ->
        if File.exists?(Path.join(workspace, "notes.ex")) do
          commit!(workspace, "todo.ex", "done\n")
        else
          File.write!(Path.join(workspace, "todo.ex"), "TODO\n")
          commit!(workspace, "notes.ex", "two  spaces\n")
        end

      _step, _workspace ->
        :ok
    end

    assert run!(context, "run-1", script) == {:done, :handed_off}
    assert_pushed(context)
    assert git!(context.github, ["show", "#{@branch}:notes.ex"]) == "two spaces\n"
    commits = context.github |> git!(["log", "--format=%s", @branch]) |> String.split("\n")
    assert Enum.count(commits, &(&1 == "style: apply the repository's format and lint fixes")) == 1

    events = TicketEvents.query(@issue_id, types: ["step.completed"], limit: :all)
    ends = for %{payload: %{step_id: "fast_checks"} = payload} <- events, do: payload
    assert [failed, %{outcome: "passed"}] = Enum.sort_by(ends, & &1.outcome)
    assert %{reason: "1 words issue in todo.ex", signal_details: %{"formatted_files" => ["notes.ex"]}} = failed
    assert [_first, told] = turns("code")
    assert told =~ "Applied the repository's fixes to 1 file and committed: notes.ex"
    assert told =~ ~r{words: todo.ex:\d+: a TODO}

    # With nothing left to find, the agent is not woken at all.
    script = fn step, workspace -> if step == "code", do: commit!(workspace, "more.ex", "more  spaces\n") end
    assert run!(context, "run-2", script) == {:done, :handed_off}
    assert_pushed(context)
    assert git!(context.github, ["show", "#{@branch}:more.ex"]) == "more spaces\n"
    assert length(turns("code")) == 1
    assert refusals() == []
  end

  # `toolchain` in place of the manifest's own, on GitHub's main and in Symphony's clone.
  defp declare_toolchain!(context, toolchain) do
    [head, rest] = String.split(@manifest, "toolchain:\n")
    [_lint, shared] = String.split(rest, "shared:")
    move_main_on_github!(context, ".symphony/manifest.yml", head <> "toolchain:\n" <> toolchain <> "shared:" <> shared)
    :ok = ManagedClone.sync("web", "acme/web", clone(context))
    {:ok, system_config} = Config.system()
    :ok = WorkflowSource.refresh_all(system_config)
  end

  test "a branch that moves on GitHub while the run works is taken in and checked again before the push", context do
    assert run!(context, "run-1", commits("notes.txt")) == {:done, :handed_off}

    script = fn
      "code", workspace ->
        commit!(workspace, "more.txt")
        update_branch_on_github!(context, "from_main.ex")
        # The base branch moves on past what GitHub merged into the ticket's branch.
        move_main_on_github!(context, "later_on_main.ex", "x\n")

      _step, _workspace ->
        :ok
    end

    assert run!(context, "run-2", script) == {:done, :handed_off}
    assert_pushed(context)
    assert "from_main.ex" in files(context)
    assert "later_on_main.ex" in files(context)
    assert refusals() == []
    # The agent wrote its code once: nothing about the move was its to fix.
    assert length(turns("code")) == 2
  end

  test "a base branch, then a branch on GitHub, in conflict with the run's work goes to the agent, named, and the work is pushed once merged", context do
    # Another ticket's pull request, which touches the same file, merges as this run's agent ends its work: no
    # delivery tells Symphony, and its handoff takes the base branch in before the pull request opens.
    first_script = fn
      "code", workspace ->
        if File.exists?(Path.join(workspace, "notes.txt")) do
          {_output, _conflict} = System.cmd("git", ["merge", "origin/main"], cd: workspace, stderr_to_stdout: true, env: git_env())
          commit!(workspace, "notes.txt", "both tickets'\n")
        else
          commit!(workspace, "notes.txt", "this ticket's\n")
          move_main_on_github!(context, "notes.txt", "the other ticket's\n")
        end

      _step, _workspace ->
        :ok
    end

    assert run!(context, "run-1", first_script) == {:done, :handed_off}
    assert_pushed(context)
    assert git!(context.github, ["merge-base", @branch, "main"]) == git!(context.github, ["rev-parse", "main"])
    assert git!(context.github, ["show", "#{@branch}:notes.txt"]) == "both tickets'\n"
    assert [_first, base_conflict] = turns("code")
    assert base_conflict =~ "main moved while you worked, and the two conflict in notes.txt"
    assert refusals() == []

    script = fn
      "code", workspace ->
        if File.exists?(Path.join(workspace, "more.txt")) do
          {_output, _conflict} = System.cmd("git", ["merge", "origin/#{@branch}"], cd: workspace, stderr_to_stdout: true, env: git_env())
          commit!(workspace, "notes.txt", "both\n")
        else
          commit!(workspace, "more.txt")
          commit!(workspace, "notes.txt", "the run's\n")
          push_on_github!(context, "notes.txt", "a person's\n")
        end

      _step, _workspace ->
        :ok
    end

    assert run!(context, "run-2", script) == {:done, :handed_off}
    assert_pushed(context)
    assert [_second_run, conflict] = turns("code")
    assert conflict =~ "git merge origin/#{@branch}"
    assert conflict =~ "notes.txt"
  end

  test "a conflict GitHub's branch already held when the run started is told to the agent in its first turn", context do
    assert run!(context, "run-1", commits("notes.txt")) == {:done, :handed_off}
    # The stopped run's work, which is in the kept sandbox alone, and a person's on GitHub.
    commit!(context.workspace, "notes.txt", "the run's\n")
    push_on_github!(context, "notes.txt", "a person's\n")

    script = fn
      "code", workspace ->
        {_output, _conflict} = System.cmd("git", ["merge", "origin/#{@branch}"], cd: workspace, stderr_to_stdout: true, env: git_env())
        commit!(workspace, "notes.txt", "both\n")

      _step, _workspace ->
        :ok
    end

    assert run!(context, "run-2", script) == {:done, :handed_off}
    assert_pushed(context)
    assert [_first_run, told] = turns("code")
    assert told =~ "git merge origin/#{@branch}"
    assert refusals() == []
  end

  # SY-97: a push GitHub refused left its commit on Symphony's copy of the branch, known as refused only
  # from the ticket's ledger, and GitHub's branch then got a merge of main. The next run gets GitHub's
  # head before its first turn, and its push is a fast-forward for Symphony and for GitHub.
  test "a refused push's leftover in a person's checkout gives way to GitHub's head, merged in before the first turn", context do
    use_persons_checkout!(context)
    assert_takes_github_head_past_leftover(context, :apart)
  end

  test "a refused push's leftover in Symphony's own clone gives way to GitHub's head, merged in before the first turn", context do
    assert_takes_github_head_past_leftover(context, :apart)
  end

  test "a refused push's leftover ahead of GitHub's head, in a person's checkout, is pushed on top of it", context do
    use_persons_checkout!(context)
    assert_takes_github_head_past_leftover(context, :ahead)
  end

  defp assert_takes_github_head_past_leftover(context, state) do
    assert run!(context, "run-1", commits("notes.txt")) == {:done, :handed_off}

    # The kept sandbox's commit, which Symphony's clone took and GitHub refused, its undo not taken.
    _committed = commit!(context.workspace, "refused.txt")
    leftover = rev!(context.workspace, "HEAD")
    git!(context.workspace, ["push", "-q", clone(context), "HEAD:refs/heads/#{@branch}"])
    refused = %{run_id: "run-1", branch: @branch, head: leftover, error: "non-fast-forward"}
    {:ok, _event} = TicketEvents.record("web", @issue_id, "git.push_failed", refused, run_id: "run-1")
    if state == :apart, do: update_branch_on_github!(context, "from_main.ex")
    github_head = rev!(context.github, "refs/heads/#{@branch}")
    test = self()

    script = fn
      "code", workspace ->
        if not File.exists?(Path.join(workspace, "more.txt")) do
          send(test, {:first_turn, ancestor?(workspace, github_head), sandbox_git(workspace)})
          commit!(workspace, "more.txt")
        end

      _step, _workspace ->
        :ok
    end

    assert run!(context, "run-2", script) == {:done, :handed_off}
    assert_received {:first_turn, true, git_config}
    # The sandbox holds no GitHub credential: origin is Symphony's endpoint, and no helper or token.
    assert git_config.origin == "http://127.0.0.1:#{context.port}/run-api/run-2/git"
    assert git_config.helpers == [""]
    refute git_config.config =~ ~r/bearer|extraheader|token/i

    assert_pushed(context)
    assert ancestor?(context.github, github_head, "refs/heads/#{@branch}")
    assert ancestor?(context.github, leftover, "refs/heads/#{@branch}")
    assert "more.txt" in files(context)
    # No push was refused but the one the ledger held already.
    assert length(TicketEvents.query(@issue_id, types: ["git.push_failed"], limit: :all)) == 1
  end

  defp sandbox_git(workspace) do
    {helpers, _status} = System.cmd("git", ["-C", workspace, "config", "--get-all", "credential.helper"], env: git_env())

    %{
      origin: workspace |> git!(["remote", "get-url", "origin"]) |> String.trim(),
      helpers: String.split(helpers, "\n") |> Enum.drop(-1),
      config: File.read!(Path.join(workspace, ".git/config"))
    }
  end

  defp ancestor?(directory, commit, descendant \\ "HEAD"),
    do: match?({_output, 0}, System.cmd("git", ["-C", directory, "merge-base", "--is-ancestor", commit, descendant], env: git_env()))

  defp clone(context), do: Path.join([context.root, "clones", "acme/web"])

  # The repository as a person's own checkout (`workspace.repo`), as SY-97's is: Symphony's clone
  # stands in for it, its origin GitHub's stand-in.
  defp use_persons_checkout!(context) do
    write_symphony!(context.root, "repo: #{clone(context)}")
    # Symphony reads such a repository's settings beside symphony.yml.
    File.cp!(Path.join(context.person, "WORKFLOW.md"), Path.join(Path.dirname(Workflow.symphony_file_path()), "WORKFLOW.md"))
    {:ok, system_config} = Config.system()
    :ok = WorkflowSource.refresh_all(system_config)
  end

  test "a file the agent left uncommitted is named to it, not a check that did not pass", context do
    script = fn
      "code", workspace ->
        if File.exists?(Path.join(workspace, "left.ex")), do: File.rm!(Path.join(workspace, "left.ex")), else: File.write!(Path.join(workspace, "left.ex"), "x\n")
        commit_tracked!(workspace, "notes.ex")

      _step, _workspace ->
        :ok
    end

    assert run!(context, "run-1", script) == {:done, :handed_off}
    assert_pushed(context)
    assert [_first, told] = turns("code")
    assert told =~ "left.ex"
    refute told =~ "push check"
  end

  test "a line that looks like a secret goes to the agent before a check runs, and its fix is checked once and pushed", context do
    key = "sk-ant-" <> String.duplicate("a", 24)

    script = fn
      "code", workspace -> commit!(workspace, "notes.ex", if(File.exists?(Path.join(workspace, "notes.ex")), do: "a placeholder\n", else: "x\nkey = #{key}\n"))
      _step, _workspace -> :ok
    end

    assert run!(context, "run-1", script) == {:done, :handed_off}
    assert_pushed(context)
    assert [_first, told] = turns("code")
    assert told =~ "it adds a line that looks like a secret: notes.ex line 2"
    refute told =~ key
    # The push had nothing to refuse, and the lint step ran on the fix alone.
    assert refusals() == []
    checked = for %{payload: %{step_id: "fast_checks", outcome: outcome}} <- TicketEvents.query(@issue_id, types: ["step.completed"], limit: :all), do: outcome
    assert checked == ["passed"]
  end

  test "a protected path goes to the agent before a check runs, and the Director's pick lets both the checks and the push through", context do
    script = fn
      "code", workspace ->
        if File.exists?(Path.join(workspace, "mise.toml")), do: allow_path!("run-1", "mise.toml"), else: commit!(workspace, "mise.toml", "[tools]\n")

      _step, _workspace ->
        :ok
    end

    assert run!(context, "run-1", script) == {:done, :handed_off}
    assert_pushed(context)
    assert "mise.toml" in files(context)
    assert [_first, told] = turns("code")
    assert told =~ "it changes protected paths (mise.toml)"
    assert refusals() == []
  end

  test "a push GitHub itself refuses fails the run with GitHub's reason, once the agent changed nothing", context do
    _hook = refuse_pushes!(context, "this repository is read only")

    script = fn
      "code", workspace -> if not File.exists?(Path.join(workspace, "notes.txt")), do: commit!(workspace, "notes.txt")
      _step, _workspace -> :ok
    end

    capture_log(fn ->
      assert {:failed, "handoff", reason} = run!(context, "run-1", script)
      assert reason =~ "this repository is read only"
    end)

    assert length(turns("code")) == 2
  end

  test "a run Symphony's restart cut short after its checks is checked again by the run that resumes it", context do
    hook = refuse_pushes!(context, "GitHub is down")

    capture_log(fn -> assert {:failed, "handoff", _reason} = run!(context, "run-1", commits("notes.ex")) end)

    {:ok, _count} = RunStore.interrupt_running_runs("web", RunStore.restart_error(), [])
    File.rm!(hook)

    _first_run = turns("code")
    assert run!(context, "run-2", commits("unused.ex")) == {:done, :handed_off}
    assert turns("code") == []
    assert_pushed(context)
  end

  defp refuse_pushes!(context, reason) do
    hook = Path.join(context.github, "hooks/pre-receive")
    File.mkdir_p!(Path.dirname(hook))
    File.write!(hook, "#!/bin/sh\necho '#{reason}' >&2\nexit 1\n")
    File.chmod!(hook, 0o755)
    hook
  end

  defp commits(file) do
    fn
      "code", workspace -> commit!(workspace, file)
      _step, _workspace -> :ok
    end
  end

  # Dispatches the run and walks it in the sandbox's workspace, which the ticket's runs share, as the
  # host starts the runner: from the spec it was sent and the run's token.
  defp run!(context, run_id, script) do
    url = "https://127.0.0.1:#{context.port}"
    run = %{repo_key: "web", run_id: run_id, issue_id: @issue_id, issue_identifier: "SY-1"}
    :ok = RunStore.put_run(Map.merge(run, %{state: "In Progress", status: "running", started_at: DateTime.utc_now()}))
    options = [run_id: run_id, phase: "In Progress", prompt: "Do it.", symphony_url: url]
    assert Dispatcher.dispatch(@ticket, :implementation, options) == {:ok, run_id}
    assert_receive {CommandStream, :command, %{type: "run.start", run_id: ^run_id, spec: spec, run_token: token}}
    # The loopback server speaks plain HTTP.
    spec = spec |> Jason.encode!() |> String.replace("https://127.0.0.1", "http://127.0.0.1") |> Jason.decode!()
    names = Map.new([:buffer, :client, :answers, :steers], &{&1, :"push_#{&1}_#{System.unique_integer([:positive])}"})

    start_supervised!({ReportBuffer, directory: Path.join(context.root, run_id), name: names.buffer, on_append: fn -> RunApiClient.flush(names.client) end}, id: names.buffer)
    api = [api_url: spec["api_url"], run_token: fn -> token end, on_stop: fn _reason -> :ok end]
    start_supervised!({RunApiClient, [name: names.client, buffer: names.buffer] ++ api}, id: names.client)
    start_supervised!({Answers, name: names.answers}, id: names.answers)
    start_supervised!({Steers, name: names.steers}, id: names.steers)

    result =
      Walk.run(spec,
        workspace: context.workspace,
        harness: ScriptedHarness,
        session_options: [script: script, test: self()],
        run_token: fn -> token end,
        report_buffer: names.buffer,
        run_api: names.client,
        answers: names.answers,
        steers: names.steers,
        desktop_socket: Path.join(context.root, "desktop.sock")
      )

    _delivered = RunApiClient.await_delivered(names.client, 10_000)
    result
  end

  # The agent's question and the Director's pick of the option that unlocks `path`.
  defp allow_path!(run_id, path) do
    options = [%{"label" => "Allow the change", "effect" => "The file is changed.", "recommended" => true, "unlocks" => [path]}, %{"label" => "Leave it out", "effect" => "The file stays."}]

    body = %{
      "step_id" => "code",
      "title" => "Change the tool versions",
      "question" => "May this ticket change the versions of the tools the repository builds with?",
      "why" => "The ticket asks for a newer version of a tool, and the versions are set in one file.",
      "if_unanswered" => "SY-1 waits on this step and the run keeps its session open.",
      "recommendation_reason" => "The newer version is what the ticket asks for.",
      "options" => options
    }

    {:ok, %{id: question_id}} = RunQuestions.ask(run_id, body)
    {:ok, _answered} = Questions.answer({:ticket, "web", @issue_id}, question_id, "Allow the change")
  end

  defp assert_pushed(context), do: assert(rev!(context.github, "refs/heads/#{@branch}") == rev!(context.workspace, "HEAD"))
  defp files(context), do: context.github |> git!(["ls-tree", "--name-only", @branch]) |> String.split("\n", trim: true)
  defp refusals, do: for(event <- TicketEvents.query(@issue_id, types: ["git.push_failed"], limit: :all), do: event.payload.reason)

  # The prompts of the turns the agent had at `step`, in order.
  defp turns(step) do
    receive do
      {:turn, ^step, prompt} -> [prompt | turns(step)]
    after
      0 -> []
    end
  end

  # GitHub's "Update branch": main moves, and is merged into the pull request's branch there.
  defp update_branch_on_github!(%{person: person, github: github}, file) do
    git!(person, ["checkout", "-q", "main"])
    commit!(person, file)
    git!(person, ["push", "-q", github, "main"])
    git!(person, ["fetch", "-q", github, "+#{@branch}:theirs"])
    git!(person, ["checkout", "-q", "theirs"])
    git!(person, ["merge", "-q", "--no-edit", "main"])
    git!(person, ["push", "-q", github, "theirs:#{@branch}"])
  end

  # Another ticket's pull request merges into main.
  defp move_main_on_github!(%{person: person, github: github}, file, text) do
    git!(person, ["checkout", "-q", "main"])
    commit!(person, file, text)
    git!(person, ["push", "-q", github, "main"])
  end

  defp push_on_github!(%{person: person, github: github}, file, text) do
    git!(person, ["fetch", "-q", github, "+#{@branch}:theirs"])
    git!(person, ["checkout", "-q", "theirs"])
    commit!(person, file, text)
    git!(person, ["push", "-q", github, "theirs:#{@branch}"])
  end

  defp commit!(directory, file, text \\ "x\n") do
    File.write!(Path.join(directory, file), text)
    git!(directory, ["add", "-A"])
    git!(directory, ["commit", "-q", "--allow-empty", "-m", "change #{file}"])
  end

  # Commits `file` alone, whatever else the workspace holds.
  defp commit_tracked!(directory, file) do
    File.write!(Path.join(directory, file), "x\n")
    git!(directory, ["add", file])
    git!(directory, ["commit", "-q", "--allow-empty", "-m", "change #{file}"])
  end

  defp rev!(directory, ref), do: directory |> git!(["rev-parse", ref]) |> String.trim()

  defp git!(directory, args) do
    {output, 0} = System.cmd("git", ["-C", directory | args], env: git_env(), stderr_to_stdout: true)
    output
  end

  defp git_env do
    for(role <- ["AUTHOR", "COMMITTER"], {field, value} <- [{"NAME", "Symphony Test"}, {"EMAIL", "symphony@example.com"}], do: {"GIT_#{role}_#{field}", value}) ++
      [{"GIT_CONFIG_GLOBAL", "/dev/null"}, {"GIT_CONFIG_SYSTEM", "/dev/null"}]
  end

  defp github!(root) do
    github = Path.join([root, "remotes", "acme/web.git"])
    seed = Path.join(root, "seed")
    File.mkdir_p!(Path.dirname(github))
    git!(root, ["init", "-q", "--bare", "-b", "main", github])
    git!(root, ["init", "-q", "-b", "main", seed])
    File.mkdir_p!(Path.join(seed, ".symphony"))
    File.write!(Path.join(seed, ".symphony/manifest.yml"), @manifest)
    File.write!(Path.join(seed, "WORKFLOW.md"), "---\npush_check:\n  command: make check\n  paths: [\"*.ex\"]\n---\nWork the ticket.\n")
    commit!(seed, "README.md")
    git!(seed, ["push", "-q", github, "main"])
    github
  end

  defp host! do
    {:ok, %{token: token}} = Infrastructure.mint_enrolment_token("pac_owned")
    {:ok, %{host: host}} = Infrastructure.enrol_host(token, %{name: "host-#{System.unique_integer([:positive])}", agent_version: "0.1.4"})

    capacity = %{
      host_kind: "linux",
      slots_total: 4,
      slots_used: 0,
      capabilities: %{},
      platform: "linux-arm64",
      run_images: [BuildInfo.run_image()],
      claude_code: %{version: Release.version(), state: "ready"}
    }

    report = %{status: "live", services: %{}, machine: %{}, capacity: capacity, agent_started_at: nil}
    {:ok, _host} = Infrastructure.report_host(host.id, report)
    host.id
  end

  defp write_symphony!(root, workspace \\ "source: git@github.com:acme/web.git") do
    File.write!(Workflow.symphony_file_path(), """
    issues:
      provider: memory
    repositories:
      - key: web
        route:
          projects: [web]
        workspace:
          #{workspace}
    workspaces:
      root: #{Path.join(root, "workspaces")}
      clones_root: #{Path.join(root, "clones")}
    execution:
      harnesses:
        codex:
          command: codex app-server
    runs:
      default: {harness: codex, provider: openai, model: gpt-test}
    """)

    Cache.clear()
  end
end
