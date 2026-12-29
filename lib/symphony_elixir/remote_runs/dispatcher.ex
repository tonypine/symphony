defmodule SymphonyElixir.RemoteRuns.Dispatcher do
  @moduledoc """
  Sends a ticket's run, or a pull request's (its `subject`, `SymphonyElixir.RemoteRuns.RunSpec`), to
  a host's sandbox, and stops, cancels and cleans up after it. A ticket's runs share the ticket's
  sandbox; a pull request's run gets a sandbox of its own, placed afresh and removed once its end is
  applied (`remove_pull_request_sandbox/1`).

  `dispatch/3` reads the repository's manifest (`.symphony/manifest.yml`) at the base commit of
  Symphony's clone (`origin/<base branch>`; `SymphonyElixir.RemoteRuns.RepoClone`, the checkout
  `workspace.source` or `workspace.repo` names), and settles the tree the run works on: the head of
  the run's branch in the clone (the ticket's branch a run left there, a pull request's head, a QA
  run's `qa.head`), else the base commit. A ticket's branch behind the base gets the base merged in
  by the runner (`repo.merge_base`) when `git merge-tree` merges it cleanly; one whose merge
  conflicts runs as it is, and its prompt tells the agent to merge. A ticket with no branch in the
  clone may have commits it never pushed in its sandbox or its save, so its runner is told to merge
  the base too. The manifest that steers the run is that tree's in what the software is and how it
  starts (its parts and their apps, their services), and the base's in what the run is held to (its
  checks, its secrets), as of the base commit the tree holds (the base commit itself once merged): an
  app the branch adds is one its run starts, no branch turns its checks off, and a branch older than
  the base never runs the base's newer commands on files it does not have
  (`SymphonyElixir.RepoManifest.with_software_of/2`). It picks the host among the places that manifest gives a run
  of its kind, in order (`SymphonyElixir.RepoManifest.placement/2`,
  `SymphonyElixir.RemoteRuns.Placement.pick_in_order/3`: a QA run of an Android product goes where
  an emulator runs), keeps the run's spec (`SymphonyElixir.RunStore.put_run_spec/2`)
  before it mints the run's token (the Run API reads the spec to know the run), records
  `run.dispatched` with the host, and sends `run.start` with the spec, the token, the runner the host
  fetches from Symphony (`runner`: this build's runner tree, the platform the host reported,
  `capacity.platform`, and the SHA-256 of that platform's tarball,
  `SymphonyElixir.Infrastructure.RunnerTarball`) and the Claude Code the host fetches from
  Anthropic (`claude_code`: the pinned version, the platform and its binary's SHA-256) down the
  host's command stream. When the event or the command fails, the spec and the
  token are taken back, so a run no host knows holds no slot and reads no secret. A repository
  whose settings name no clone (`:no_clone`) or whose clone is not on this Mac
  (`{:clone_missing, folder, why}`), a repository without a manifest or whose manifest on the base
  branch Symphony's loader refuses (`{:invalid_manifest, problems}`: no later read of the same commit
  takes it, so it is held, never an error the orchestrator would retry), a kind no host takes,
  a run that needs a capability no host has ("No host with android-emulator"), a kind whose hosts
  are all full, a host whose agent declined a start permanently and no other with room
  (`{:start_refused, host_name, reason}`, until its agent restarts or Symphony runs another build:
  `SymphonyElixir.Infrastructure.run_start_refusal/1`), a host that would take it but updates its agent, or runs
  another build than the one Symphony serves, and no other with room (`{:host_updating, host_name}`, until it reports the
  served build: `SymphonyElixir.Infrastructure.AgentUpdate.updating?/2`), a host that would take it but whose VM takes a
  new size (`{:host_resizing, host_name}`, until it runs with it), a host that reports no platform (`:no_platform`), a runner tarball Symphony does
  not hold for the host's platform (`{:no_runner, platform, build}`, with where Symphony's own build
  of it stands, `SymphonyElixir.Infrastructure.RunnerBuild.request/3`, which starts it), a host that does not yet hold
  the pinned Claude Code (`{:no_claude_code, status}`: the host fetches it ahead of its runs and
  reports how it stands, `capacity.claude_code`; `SymphonyElixir.ClaudeCode.Release`) and a run with a run image
  (any Linux run, whatever images its host reported: it prunes them, so a report can be stale) while
  no image pull credential can be handed over (`:no_pull_credential`: the image is private, and the
  host pulls it with the credential Symphony hands over,
  `SymphonyElixir.Infrastructure.image_pull_credential/2`) or while ghcr refused the one set
  (`:pull_credential_refused`, until a person replaces it) hold the ticket, and so does an
  address of Symphony that is not `https://` (`{:symphony_not_https, url}`: the runner reaches
  Symphony through its sandbox's egress proxy, which tunnels HTTPS only,
  `SymphonyElixir.Runner.EgressProxy`) (`hold/2` reads which, as the dispatch gate does). A run that
  names the Claude token as a credential (`SymphonyElixir.Infrastructure.claude_credential_name/0`)
  is held while Claude is not connected (`:claude_not_connected`) or its connection has expired
  (`:claude_connection_expired`): Connect Claude on Factory › Providers stores it.

  A QA run always goes to a host (a repository with no manifest holds it on `:no_manifest`); its spec carries
  the UI adapters of the manifest's products that have an app environment (none when no product has
  one: the agent then checks the change from the host's shell), a prompt that ends
  with those products, their adapters' gaps and their catalogs (`QaProducts.prompt_section/1`), and
  the pass's context (`qa`), which Symphony applies the verdict with once the run ends
  (`SymphonyElixir.RemoteRuns.QaPass`).

  The spec carries the NAMES of the credentials the run asks for, never a value; the token goes to
  the host in `run.start` and Symphony keeps only its digest. `finish/1`, once the run's
  `run.finished` is applied, revokes the token and forgets the spec, which frees the host's slot,
  and how far the run's reports were applied. A stopped run reports `run.finished` too (outcome
  `stopped`), so a stop ends the run's stay as well; its sandbox stays for the ticket's next run.

  A person's Stop of a ticket reaches its runs on hosts (`stop_ticket/1`). Which sandbox is removed
  from which host, and when, is `SymphonyElixir.RemoteRuns.SandboxRemoval`'s to decide (the ticket's
  end, a removal its host did not carry out; never an open ticket's); its Start over removes it from
  every host (`remove_sandbox/1`). Each removal records `run.removed` (`remove_run_sandbox/3`), after
  which the ticket is placed afresh.
  """

  require Logger

  alias SymphonyElixir.{BuildInfo, Config, GitConfigCommands, RepoManifest, RunKind, RunStore, TicketEvents, Workspace}
  alias SymphonyElixir.ClaudeCode.Release
  alias SymphonyElixir.Infrastructure
  alias SymphonyElixir.Infrastructure.{Address, AgentUpdate, AgentUrl, CommandStream}
  alias SymphonyElixir.Infrastructure.{RunnerBuild, RunnerTarball}
  alias SymphonyElixir.PathUnlock
  alias SymphonyElixir.RemoteRuns.{CodingScope, Control, GitEndpoint, Placement, Places, QaProducts, ReachableHosts}
  alias SymphonyElixir.RemoteRuns.{RepoClone, RunnerLoss, RunSpec, RunToken, SandboxRemoval, SavedWork}
  alias SymphonyElixir.RemoteRuns.{SessionTranscripts, TicketContext}
  alias SymphonyElixir.Repo.Fetcher
  alias SymphonyElixir.RepoManifest.Product
  alias SymphonyElixir.Runner.Mcp, as: RunnerMcp
  alias SymphonyElixir.Runner.PlaywrightBrowser
  alias SymphonyElixir.ToolNames

  # A sandbox's share of its host: a host agent's slot is sized for it.
  @default_limits %{cpus: 2, memory_mb: 4096}
  # The largest ticket context a spec carries (`TicketContext.cap/2`).
  @context_max_bytes 4 * 1024 * 1024
  # How long the poll waits for the repositories' base commits (`read_base_commits/2`).
  @base_commits_wait_ms 10_000
  # How long a read of Symphony's address waits for the Tailscale CLI (`read_symphony_url/1`).
  @symphony_url_wait_ms 5_000
  # The runs that write code: on a web product they may look at what they change (`adapters/3`).
  @coding_kinds [:implementation, :rework]
  # The runs that walk the step list's test steps (`SymphonyElixir.StepList.steps/2`): each runs the repository's
  # own tests, so on a web product each needs a browser for the Playwright ones (`browser_adapter/2`).
  @test_step_kinds [:implementation, :rework, :review_feedback, :ci_fix]
  @look_section """
  ## Look at what you changed

  This repository has a web product, and this run has the same screen tools a QA pass has. Before you hand off, look at what \
  your change shows on screen: start the app with {{tool:ui_start_app}}, open the page you changed with {{tool:ui_open}}, \
  and look at it with {{tool:ui_look}}. The app is built from your workspace as it is, and built again when your code \
  changed since it started. Look once per change, when it is ready, not after every edit, and fix what you see. A failed \
  build or a service that did not start is the tool's answer, with its output: fix it and look again. Stop the app with \
  {{tool:ui_stop_app}} when you are done. Each picture is on the ticket's history as the tool takes it: never record it again.

  These pictures are not a QA result: QA checks the change on its own after the handoff.
  """

  @type ticket :: %{repo_key: String.t(), issue_id: String.t(), identifier: String.t()}
  @typedoc "How the placed host reported it stands with the pinned Claude Code; nil when it reported nothing of it."
  @type claude_code_status :: %{required(String.t()) => String.t()} | nil
  @type hold ::
          :no_clone
          | {:clone_missing, Path.t(), String.t()}
          | :no_manifest
          | {:invalid_manifest, [String.t()]}
          | {:no_host, Placement.host_kind()}
          | {:missing, [String.t()]}
          | Placement.full()
          | {:start_refused, String.t(), String.t()}
          | {:host_stopped, String.t(), String.t()}
          | {:host_updating, String.t()}
          | {:host_resizing, String.t()}
          | :no_platform
          | {:no_runner, String.t(), RunnerBuild.status()}
          | {:no_claude_code, claude_code_status()}
          | :no_pull_credential
          | :pull_credential_refused
          | {:pull_credential_unreadable, String.t()}
          | {:symphony_not_https, String.t()}
          | :claude_not_connected
          | :claude_connection_expired
  @type held ::
          :no_clone
          | {:clone_missing, Path.t(), String.t()}
          | :no_manifest
          | {:invalid_manifest, [String.t()]}
          | :no_host
          | {:missing, [String.t()]}
          | Placement.full()
          | {:start_refused, String.t(), String.t()}
          | {:host_stopped, String.t(), String.t()}
          | {:host_updating, String.t()}
          | {:host_resizing, String.t()}
          | :no_platform
          | {:no_runner, String.t(), RunnerBuild.status()}
          | {:no_claude_code, claude_code_status()}
          | :no_pull_credential
          | :pull_credential_refused
          | {:pull_credential_unreadable, String.t()}
          | {:symphony_not_https, String.t()}
          | :claude_not_connected
          | :claude_connection_expired

  @doc """
  Sends the run `run_id` of `kind` on `ticket` to a host (see the moduledoc). Options: `run_id`
  (required: the run Symphony recorded), `branch` (default `auto/<identifier>`, as a local
  worktree's), `prompt`, `plan`, `agent` (`RunSpec.build/4`), `phase`, `resume_id`, `credentials` (names),
  `egress` (default the repository's allowed domains, `Config.host_run_allowed_domains/1`), `internet_access` (default the repository's, `Config.internet_access/1`), `limits` (the sandbox's, default what the host's places are set to, else #{inspect(@default_limits)}), `image` (for a Linux host, this build's
  run image, `BuildInfo.run_image/0`; none for a macOS host), `qa` (a QA run's pass context,
  `RunSpec.build/4`) and
  `symphony_url`, the address the host reaches Symphony at (default the agent channel's, without
  `/agent`, read as `read_symphony_url/1` reads it), checked before anything else. `{:held, reason}` when the ticket cannot go now; `{:error, reason}` when the repository
  or its manifest cannot be read or the command cannot be kept. A pull request's run (`subject`)
  names its head branch as `branch`: its head is fetched into Symphony's clone first, and
  `{:error, {:pull_request_head_unreachable, branch, output}}`,
  `{:error, {:pull_request_head_moved, branch, expected, found}}`,
  `{:error, {:pull_request_branch_checked_out, branch, worktrees}}`,
  `{:error, {:pull_request_branch_apart, branch, local, head}}` or
  `{:error, :pull_request_head_unnamed}` say why it could not be.
  """
  @spec dispatch(ticket(), RunKind.t(), keyword()) ::
          {:ok, String.t()} | {:held, held()} | {:error, term()}
  def dispatch(ticket, kind, opts) do
    run_id = Keyword.fetch!(opts, :run_id)

    # The pick reserves its host's slot for the run until its spec is kept, or the dispatch gives up.
    try do
      dispatch_placed(ticket, kind, run_id, opts)
    after
      Places.release(run_id)
    end
  end

  defp dispatch_placed(ticket, kind, run_id, opts) do
    place_opts = [kind: kind, clone_if_missing: true, fetch_base: true, reserve_for: run_id] ++ Keyword.take(opts, [:subject, :image, :qa])

    # The address first: a run held for it touches no clone.
    with {:ok, symphony_url} <- symphony_url(opts),
         :ok <- claude_token(opts),
         {:ok, base} <- base(ticket, place_opts),
         :ok <- fetch_pull_request_head(base.clone, ticket, Keyword.get(opts, :subject), opts[:branch]),
         :ok <- catch_up_ticket_branch(base.clone, ticket, kind, opts),
         :ok <- keep_qa_head(base.clone, opts[:qa], opts[:branch]),
         {:ok, place} <- host(ticket, run_tree(base, work_tree(base, ticket, kind, opts)), place_opts) do
      api_url = "#{Address.run_api_base(place.host_id, symphony_url)}/run-api/#{run_id}"
      run_opts = [run_id: run_id, api_url: api_url, git_url: api_url <> "/git"] ++ opts
      spec = ticket |> spec(kind, place, run_opts) |> with_saved_work(ticket, kind, place)
      encoded = RunSpec.encode(spec)
      # A run before it on the branch may have left parts of a push: this one starts without them.
      :ok = GitEndpoint.drop_parts(place.clone, spec.repo.branch)

      start_fields = %{spec: encoded, runner: place.runner, claude_code: place.claude_code}

      with :ok <- RunStore.put_run_spec(run_id, encoded),
           {:ok, ^run_id} <- send_start(ticket, kind, place, run_id, Map.merge(start_fields, limits_field(place.vm_limits))) do
        :ok = record_restored(ticket, spec)
        {:ok, run_id}
      end
    else
      {:held, {:no_host, _host_kind}} -> {:held, :no_host}
      other -> other
    end
  end

  @doc """
  Sends a run that only saves the work in `ticket`'s sandbox on host `host_id` and ends, for the VM's replace
  (`SymphonyElixir.Infrastructure.HostVmReplace`), or before the sandbox of an ended ticket goes with an agent session
  Symphony was never sent (`SymphonyElixir.RemoteRuns.SandboxRemoval`): no placement, since the sandbox is where it is, and no agent. Its
  runner saves the work as a ticket's run does at its end and reports `work.saved` or `work.save_failed`
  (`SymphonyElixir.Runner.SavedWork`); its end is no end of the ticket's runs (`SymphonyElixir.RemoteRuns.Report`).
  `work.save_asked` on the ticket says it was sent. Options: `run_id` (required) and `symphony_url`, as `dispatch/3`'s.
  `{:held, reason}` while the host can't start it, as a run is held: it takes a place like any run, so
  `{:held, :no_free_slot}` (or what else leaves the host none, `t:SymphonyElixir.RemoteRuns.Placement.full/0`) while the
  host has none free for it (`SymphonyElixir.RemoteRuns.Places.free_for/3`), and nothing is sent or recorded.
  """
  @spec save_work(ticket(), String.t(), keyword()) :: {:ok, String.t()} | {:held, held()} | {:error, term()}
  def save_work(%{repo_key: repo_key, issue_id: issue_id} = ticket, host_id, opts) when is_binary(host_id) do
    run_id = Keyword.fetch!(opts, :run_id)
    capacity = Infrastructure.host_capacity(host_id) || %{}
    image = if capacity["host_kind"] == "linux", do: image(:linux), else: image(:macos)

    with :ok <- place_for_save(ticket, host_id),
         {:ok, symphony_url} <- symphony_url(opts),
         {:ok, runner} <- runner(BuildInfo.runner_tree(), capacity, ticket),
         {:ok, claude_code} <- claude_code(runner.platform, capacity),
         :ok <- image_pull(image) do
      vm_limits = Infrastructure.host_limits_for_agent(host_id)
      api_url = "#{Address.run_api_base(host_id, symphony_url)}/run-api/#{run_id}"

      spec_opts = [
        run_id: run_id,
        api_url: api_url,
        base_branch: Config.base_branch(repo_key),
        limits: sandbox_limits(host_id),
        image: image,
        runner_tree: runner.tree,
        claude_code_version: claude_code.version
      ]

      encoded = ticket |> RunSpec.build_save_work(host_id, spec_opts) |> RunSpec.encode()
      start = Map.merge(%{type: "run.start", run_id: run_id, spec: encoded, runner: runner, claude_code: claude_code}, limits_field(vm_limits))

      with :ok <- RunStore.put_run_spec(run_id, encoded),
           {:ok, _event} <- TicketEvents.record(repo_key, issue_id, "work.save_asked", %{run_id: run_id, host_id: host_id}, run_id: run_id),
           {token, _digest} = RunToken.mint(run_id),
           {:ok, _command_id} <- CommandStream.send(host_id, Map.put(start, :run_token, token)) do
        {:ok, run_id}
      else
        error ->
          :ok = finish(run_id)
          error
      end
    end
  end

  # A run that saves a sandbox's work takes a place of its host while it goes, the one its ticket holds there aside.
  # While the hosts or the GitHub runners, which hold places too, can't be read, none is free.
  defp place_for_save(%{repo_key: repo_key, issue_id: issue_id}, host_id) do
    with hosts when is_list(hosts) <- Infrastructure.list_hosts(),
         %{} = host <- Enum.find(hosts, &(&1.id == host_id)),
         {:ok, held} <- Places.fetch_holders() do
      case Places.free_for(host, Places.ticket_sandbox(repo_key, issue_id), held) do
        {0, {:low_memory, free, needed}} -> {:held, {:low_memory, host.name, free, needed}}
        {0, :kept_for_github} -> {:held, {:kept_for_github, host.name}}
        {0, :no_free_slot} -> {:held, :no_free_slot}
        {_free, nil} -> :ok
      end
    else
      _unread_or_gone -> {:held, :no_free_slot}
    end
  end

  # A ticket's run on a VM that does not hold its sandbox, or holds one older than its last save, puts back the work its
  # last run saved, of the same system (`SavedWork.for_run/4`); its agent goes on in the saved session or starts a new
  # one, as `SavedWork.continuation/1` says.
  defp with_saved_work(%RunSpec{subject: {:ticket, _issue_id}} = spec, ticket, kind, place) when kind != :qa do
    case SavedWork.for_run(ticket, Infrastructure.host_capacity(place.host_id), place.host_kind, place.host_id) do
      nil ->
        spec

      saved ->
        session_id = if elem(SavedWork.continuation(saved), 0) == :resume, do: saved["session_id"]
        resume = spec.resume && %{spec.resume | session_id: session_id}
        %{spec | saved_work: saved, session: %{resume_id: session_id}, resume: resume}
    end
  end

  defp with_saved_work(spec, _ticket, _kind, _place), do: spec

  defp record_restored(_ticket, %RunSpec{saved_work: nil}), do: :ok

  defp record_restored(%{repo_key: repo_key, issue_id: issue_id}, %RunSpec{run_id: run_id, saved_work: saved}) do
    {continuation, why} = SavedWork.continuation(saved)
    payload = %{run_id: run_id, saved_by: saved["run_id"], continuation: continuation, why: why}
    {:ok, _event} = TicketEvents.record(repo_key, issue_id, "work.restored", payload, run_id: run_id)
    :ok
  end

  # The limits of the host as they are now: its agent may not have heard of a change of them yet.
  defp limits_field(nil), do: %{}
  defp limits_field(limits), do: %{vm_limits: limits}

  defp send_start(%{repo_key: repo_key, issue_id: issue_id}, kind, place, run_id, start_fields) do
    {token, _digest} = RunToken.mint(run_id)
    payload = %{run_id: run_id, host_id: place.host_id, kind: Atom.to_string(kind)}
    start = Map.merge(%{type: "run.start", run_id: run_id, run_token: token}, start_fields)

    with {:ok, _event} <- TicketEvents.record(repo_key, issue_id, "run.dispatched", payload, run_id: run_id),
         :ok <- record_old_agent(repo_key, issue_id, run_id, place.host_id),
         {:ok, _command_id} <- CommandStream.send(place.host_id, start) do
      # An answer given while the spec was built and before it was kept found no run to go to.
      :ok = Control.send_owed(run_id)
      {:ok, run_id}
    else
      # Neither the ledger nor the host knows the run: nothing of it may stay behind.
      error ->
        :ok = finish(run_id)
        error
    end
  end

  # A host waiting out the backoff after a failed or refused update of its agent takes runs on its old build: the
  # ticket's history says its run went there so.
  defp record_old_agent(repo_key, issue_id, run_id, host_id) do
    with %{} = host <- Enum.find(Infrastructure.list_hosts(), &(&1.id == host_id)),
         %{error: error, retry_at: retry_at} <- AgentUpdate.on_old_build(host) do
      payload = %{run_id: run_id, host_id: host_id, host_name: host.name, error: error, retry_at: retry_at} |> Map.reject(fn {_key, value} -> is_nil(value) end)

      with {:ok, _event} <- TicketEvents.record(repo_key, issue_id, "run.placed_on_old_agent", payload, run_id: run_id), do: :ok
    else
      _on_the_served_build -> :ok
    end
  end

  @doc """
  What holds `ticket` back from a host now, as `dispatch/3` would find it: `:no_clone` (its
  repository's settings name no clone, `SymphonyElixir.RemoteRuns.RepoClone`),
  `{:clone_missing, folder, why}` (the clone they name is not on this Mac), `:no_manifest`,
  `{:invalid_manifest, problems}` (the base branch's manifest is one Symphony's loader refuses, with
  the loader's problems, until the base branch moves),
  `{:no_host, host_kind}` (the kind of the first place the run may go), `{:missing, capabilities}`,
  `:no_free_slot` (or what else keeps a host from taking one more, `t:SymphonyElixir.RemoteRuns.Placement.full/0`), `:no_platform` (the placed host reports none), `{:no_runner, platform, build}` (the
  placed host's platform, whose runner tarball of this build Symphony does not hold, and where
  Symphony's build of it stands: asking starts it, `RunnerBuild.request/3`),
  `{:no_claude_code, status}` (the placed host does not hold the pinned Claude Code yet, and how
  it reported it stands: fetching, retrying, a checksum mismatch, or nothing) or
  `:no_pull_credential` (the run has a run image and no credential to pull it can be handed
  over) `:pull_credential_refused` (ghcr refused the one set) or `{:pull_credential_unreadable, why}` (the secret store can't be read), or
  `:claude_not_connected` or `:claude_connection_expired` once it would go but Symphony has no
  Claude token to hand it, or only an expired one (`SymphonyElixir.Infrastructure.claude_connection/0`), or
  `{:symphony_not_https, url}` once it would go but the address the caller read for the poll
  (option `symphony_url`, `read_symphony_url/1`) is not `https://`; nil when it can go, and when
  the repository cannot be read or no address was read, which its dispatch then reports. The gate
  runs no command of its own for the address: without the option it does not check it. Option `base_commit`: the base commit the caller read for this pass
  (`base_commit/1`), so a gate read for every ticket of a poll runs no git of its own; nil is a base
  it could not read. Without it the base commit is read here. Option `subject`: the run's
  (`dispatch/3`), a ticket's by default. Option `kind`: the run's kind (`:implementation` by
  default). Option `reserve_for`: a run about to start, whose place is reserved for it, by the calling
  process, until that process sends it (`dispatch/3`) or ends.
  """
  @spec hold(ticket(), keyword()) :: hold() | nil
  def hold(ticket, opts \\ []) do
    case place(ticket, opts) do
      {:held, reason} -> reason
      {:ok, _place} -> symphony_url_hold(Keyword.get(opts, :symphony_url)) || claude_token_hold()
      _unreadable -> nil
    end
  end

  @doc """
  The manifest a coding run of `ticket` would go by if it were sent now, read from Symphony's clone
  with no fetch: the ticket's branch says what the software is made of and which services it needs,
  the base branch what the run is held to (see the moduledoc). A ticket with no branch there, or no
  `identifier`, has the base's. Nil when the repository has no clone, or no manifest Symphony takes.
  """
  @spec manifest_for(%{
          repo_key: String.t(),
          issue_id: String.t(),
          identifier: String.t() | nil
        }) :: RepoManifest.t() | nil
  def manifest_for(ticket) do
    case base(ticket, []) do
      {:ok, base} -> run_tree(base, work_tree(base, ticket, :implementation, [])).manifest
      _held_or_unread -> nil
    end
  end

  @typedoc "Where a QA pass reads a pull request's head from: its branch, else `{:pull, number}`."
  @type head_source :: String.t() | {:pull, pos_integer()} | nil

  @doc """
  The head of `ticket`'s pull request in Symphony's clone of the ticket's repository, from
  `head_source`: its branch, fetched from origin into its remote-tracking ref
  (`refs/remotes/origin/<branch>`, never a branch a workspace on this Mac has checked out), or, when
  the branch is not known, `{:pull, number}`, the pull request's own head (`refs/pull/<number>/head`,
  into `refs/remotes/origin/pull/<number>`). A QA pass that goes to a host runs its guards on that
  clone at that head (`SymphonyElixir.QaVerification.run_on_host/2`). `{:error,
  {:qa_head_unreachable, head_source, why}}` when neither is known or the head cannot be fetched.
  A clone that is not there and cannot be made now (its attempt failed, or another clone or fetch
  of it holds its lock) holds the pass as it holds a run's dispatch (`{:error, {:host_held,
  missing}}`, `RepoClone.missing()`): the orchestrator holds the ticket with the reason on its run,
  and the gate keeps it waiting until the clone is there.
  """
  @spec qa_head(ticket(), head_source()) :: {:ok, %{clone: Path.t(), head: String.t()}} | {:error, term()}
  def qa_head(%{repo_key: repo_key}, head_source) do
    with {:ok, clone} <- qa_clone(repo_key),
         {:ok, head} <- fetch_qa_head(clone, head_source) do
      {:ok, %{clone: clone, head: head}}
    end
  end

  defp qa_clone(repo_key) do
    case RepoClone.path(repo_key, clone_if_missing: true) do
      {:ok, clone} -> {:ok, clone}
      {:error, missing} -> {:error, {:host_held, missing}}
    end
  end

  defp fetch_qa_head(_clone, nil), do: {:error, {:qa_head_unreachable, nil, "the pull request's branch is unknown"}}
  defp fetch_qa_head(clone, {:pull, number} = pull), do: fetch_head(clone, pull, "refs/pull/#{number}/head", "refs/remotes/origin/pull/#{number}")
  defp fetch_qa_head(clone, branch), do: fetch_head(clone, branch, "refs/heads/#{branch}", "refs/remotes/origin/#{branch}")

  defp fetch_head(clone, head_source, source, ref) do
    fetch = fn -> Workspace.safe_git(["-C", clone, "fetch", "--quiet", "origin", "+#{source}:#{ref}"]) end

    with {_fetched, 0} <- Fetcher.fetch(clone, fetch),
         {head, 0} <- Workspace.safe_git(["-C", clone, "rev-parse", "--verify", "--quiet", "#{ref}^{commit}"]) do
      {:ok, String.trim(head)}
    else
      {output, status} when is_integer(status) -> {:error, {:qa_head_unreachable, head_source, String.trim(output)}}
    end
  end

  @doc """
  The commit a run of `repo_key` starts from: its base branch as Symphony's clone last fetched it,
  else its local branch. The orchestrator's poll task reads it once per poll for every repository
  and hands it to the dispatch gate (`hold/2`); it makes Symphony's clone when it is missing
  (`RepoClone.path/2`), so the gate never does.
  """
  @spec base_commit(String.t()) :: {:ok, String.t()} | {:error, term()}
  def base_commit(repo_key) when is_binary(repo_key) do
    with {:ok, clone} <- RepoClone.path(repo_key, clone_if_missing: true), do: read_base_commit(clone, Config.base_branch(repo_key))
  end

  @doc """
  The base commit of each of `repo_keys` (`base_commit/1`), nil for one that could not be read, as
  the orchestrator's poll task reads them. Each is read in a task of its own
  (`SymphonyElixir.TaskSupervisor`), at the same time, and the read waits `wait_ms` at most
  (`@base_commits_wait_ms` by default): a repository whose clone Symphony is still making then has
  none this poll, and its clone goes on in its task, so one slow or stuck clone never holds up the
  poll of the others.
  """
  @spec read_base_commits([String.t()], keyword()) :: %{String.t() => String.t() | nil}
  def read_base_commits(repo_keys, opts \\ []) when is_list(repo_keys) do
    tasks = Enum.map(repo_keys, &Task.Supervisor.async_nolink(SymphonyElixir.TaskSupervisor, fn -> base_commit(&1) end))
    replies = Task.yield_many(tasks, Keyword.get(opts, :wait_ms, @base_commits_wait_ms))

    repo_keys
    |> Enum.zip(replies)
    |> Map.new(fn {repo_key, {task, reply}} ->
      case reply do
        {:ok, {:ok, base_commit}} ->
          {repo_key, base_commit}

        nil ->
          Task.ignore(task)
          {repo_key, nil}

        _unread ->
          {repo_key, nil}
      end
    end)
  end

  @doc """
  Stops run `run_id` on its host; its sandbox stays for the ticket's next run. A host silent past
  Placement's window cannot hear it, so the run is ended `stopped` at once
  (`SymphonyElixir.RemoteRuns.RunnerLoss.stop_unheard/3`); the `run.stop` still waits for its agent.
  """
  @spec stop(String.t()) :: :ok | {:error, :unknown_run}
  def stop(run_id) when is_binary(run_id) do
    with {:ok, host_id} <- host_of(run_id) do
      {:ok, _command_id} = CommandStream.send(host_id, %{type: "run.stop", run_id: run_id})
      _ended_or_heard = RunnerLoss.stop_unheard(host_id, run_id)
      :ok
    end
  end

  @doc """
  Stops every run of the ticket (`issue_id`, `identifier`) that is on a host now (`stop/1`); none is
  `:ok` too. It runs in the middle of every stop the orchestrator makes, so a run store it cannot
  read is logged and is `:ok` as well: the rest of the stop goes on.
  """
  @spec stop_ticket(%{issue_id: String.t(), identifier: String.t() | nil}) :: :ok
  def stop_ticket(%{issue_id: issue_id, identifier: identifier}) when is_binary(issue_id) do
    case RunStore.list_run_specs() do
      {:error, reason} ->
        Logger.warning("Remote run stop failed issue_id=#{issue_id} issue_identifier=#{identifier} reason=#{inspect(reason)}")

      specs ->
        for %{run_id: run_id, ticket: %{issue_id: ^issue_id}} <- specs, do: stop(run_id)
    end

    :ok
  end

  @doc """
  Removes the sandbox of `ticket` from every host it is on (`SymphonyElixir.RemoteRuns.SandboxRemoval.remove_from_every_host/1`:
  the hosts its events or their last reports place it): the ticket starts over. A ticket with no sandbox on a host is
  `:ok`. The ticket's saved work (`SymphonyElixir.RemoteRuns.SavedWork`) is removed as well, once every removal was
  sent: nothing goes on from it. A removal that failed keeps it.
  """
  @spec remove_sandbox(%{repo_key: String.t(), issue_id: String.t()}) :: :ok | {:error, term()}
  def remove_sandbox(%{repo_key: repo_key, issue_id: issue_id} = ticket) when is_binary(repo_key) and is_binary(issue_id) do
    # A removal that failed is Start over that did not happen: the save stays until one succeeds.
    with :ok <- SandboxRemoval.remove_from_every_host(ticket), do: SavedWork.forget(repo_key, issue_id)
  end

  @doc """
  Removes the sandbox run `run_id` is the latest of from host `host_id`: sends `run.stop` then `run.remove` for it, records
  `run.removed` on `ticket` and cleans up after that run as `finish/1` does. Which sandbox goes, and when, is
  `SymphonyElixir.RemoteRuns.SandboxRemoval`'s to decide; this is how it goes. Option `reason` is why, kept on
  `run.removed` (`:ticket_ended`, `:start_over`, `:run_ended`, `:vm_deleted`); `record: false` sends the commands again for a removal the
  ticket already holds, and records nothing.

  Once `run.remove` went out the run is over on its host, so the cleanup runs whether or not the ledger takes
  `run.removed`: a token left valid or a slot left held would outlive the sandbox.
  """
  @spec remove_run_sandbox(SandboxRemoval.ticket(), %{run_id: String.t(), host_id: String.t()}, keyword()) :: :ok | {:error, term()}
  def remove_run_sandbox(%{repo_key: repo_key, issue_id: issue_id}, %{run_id: run_id, host_id: host_id}, opts \\ []) do
    with {:ok, _stop} <- CommandStream.send(host_id, %{type: "run.stop", run_id: run_id}),
         {:ok, _remove} <- CommandStream.send(host_id, %{type: "run.remove", run_id: run_id}) do
      recorded =
        if Keyword.get(opts, :record, true),
          do: TicketEvents.record(repo_key, issue_id, "run.removed", removed_payload(run_id, host_id, opts[:reason]), run_id: run_id),
          else: {:ok, :recorded_before}

      :ok = finish(run_id)

      case recorded do
        {:ok, _event} -> :ok
        {:error, _reason} = error -> error
      end
    end
  end

  defp removed_payload(run_id, host_id, nil), do: %{run_id: run_id, host_id: host_id}
  defp removed_payload(run_id, host_id, reason), do: %{run_id: run_id, host_id: host_id, reason: Atom.to_string(reason)}

  @doc """
  Removes the sandbox of a pull request's run, from `spec` as Symphony kept it
  (`SymphonyElixir.RemoteRuns.RunSpec.encode/1`), once the run's end was applied: the sandbox was
  made for that run alone. Sends `run.stop` then `run.remove` to the run's host, records
  `run.removed` and cleans up after the run as `finish/1` does. A spec that names no host is `:ok`. A removal the
  command stream lost before the host acked it is sent again when the host next lists the sandbox
  (`SymphonyElixir.RemoteRuns.SandboxRemoval`).
  """
  @spec remove_pull_request_sandbox(map()) :: :ok | {:error, term()}
  def remove_pull_request_sandbox(%{run_id: run_id, host_id: host_id, ticket: %{repo_key: repo_key, issue_id: issue_id}}) when is_binary(host_id) do
    ticket = %{repo_key: repo_key, issue_id: issue_id}
    removed = remove_run_sandbox(ticket, %{run_id: run_id, host_id: host_id}, reason: :run_ended)
    :ok = SessionTranscripts.tell_lost(ticket, host_id)
    removed
  end

  def remove_pull_request_sandbox(_spec_without_host), do: :ok

  @doc """
  Cleans up after run `run_id` once its `run.finished` was applied: drops a QA run's branch and the
  parts of a push it left (`GitEndpoint.drop_parts/2`) from Symphony's clone, revokes its token, forgets its
  spec (its host's slot is free) and how far its reports were applied, records the steers its
  runner never took as undelivered (`Control.drop_pending_steers/2`), and tells Symphony's address
  the run no longer holds an old address up (`SymphonyElixir.Infrastructure.Address.run_ended/2`). A ticket that ended
  while this run was kept loses its sandboxes and its saved work now (`SymphonyElixir.RemoteRuns.SandboxRemoval.after_ticket_ended/2`).
  When it was the last run on a
  host VM whose machine waits to apply new settings, they are sent
  (`SymphonyElixir.Infrastructure.after_run_finished/1`); that is best effort, logged when it fails,
  so the run's end always goes on to its ticket.
  """
  @spec finish(String.t()) :: :ok
  def finish(run_id) when is_binary(run_id) do
    spec = RunStore.get_run_spec(run_id)
    host_id = finished_run_host(spec)
    :ok = drop_qa_branch(spec)
    :ok = drop_push_parts(spec)
    :ok = RunToken.revoke(run_id)
    :ok = RunStore.delete_run_spec(run_id)
    :ok = RunStore.delete_run_reports(run_id)
    :ok = Control.drop_pending_steers(run_id)
    :ok = Address.run_ended(run_id)
    :ok = after_last_run(spec)
    if host_id, do: send_drained_settings(host_id), else: :ok
  end

  # A ticket that ended while Symphony kept this run kept its sandboxes and its saved work for it: with the run over
  # they go now, when Symphony knows, not at a host's next report. An open ticket's stay.
  defp after_last_run(%{ticket: %{repo_key: repo_key, issue_id: issue_id}}) when is_binary(repo_key) and is_binary(issue_id),
    do: SandboxRemoval.after_ticket_ended(repo_key, issue_id)

  defp after_last_run(_no_spec_or_ticket), do: :ok

  @doc """
  Tells the host of a run whose `run.finished` was applied that the run is over (`run.stop`), from `spec` as Symphony
  kept it. A host's agent counts a run as going, and its place as held, until it reads the runner gone: at its next
  report, or later for a runner that ended within the start's grace. Told, it gives the place back at once, reads the
  runner and reports, so the place is free on the host when it is free for Symphony. The sandbox stays, and a runner
  that ended has nothing to stop. A spec that names no host is `:ok`. Best effort: a command that could not be sent is
  logged with why, the run's end goes on to its ticket, and the host frees the place at its next reading of the runner.
  """
  @spec run_ended_on_host(map() | nil) :: :ok
  def run_ended_on_host(%{run_id: run_id, host_id: host_id}) when is_binary(run_id) and is_binary(host_id) do
    case CommandStream.send(host_id, %{type: "run.stop", run_id: run_id}) do
      {:ok, _command_id} -> :ok
      {:error, reason} -> Logger.warning("Host #{host_id} was not told that its run ended run_id=#{run_id}: #{inspect(reason)}")
    end
  catch
    kind, reason ->
      Logger.warning("Host #{host_id} was not told that its run ended run_id=#{run_id}: #{Exception.format(kind, reason, __STACKTRACE__)}")
  end

  def run_ended_on_host(_spec_without_host), do: :ok

  defp send_drained_settings(host_id) do
    Infrastructure.after_run_finished(host_id)
  catch
    kind, reason ->
      Logger.warning("Host #{host_id}'s machine was not sent its settings after a run ended: #{Exception.format(kind, reason)}")
      :ok
  end

  defp finished_run_host(%{host_id: host_id}) when is_binary(host_id), do: host_id
  defp finished_run_host(_spec), do: nil

  # A QA run's branch (`qa/<identifier>`, `keep_qa_head/3`) is kept in the clone for that run alone,
  # and the clone may be a person's own checkout (`workspace.repo`): it goes with the run.
  defp drop_qa_branch(%{ticket: %{repo_key: repo_key}, repo: %{branch: "qa/" <> _identifier = branch}}) do
    with {:ok, clone} <- RepoClone.path(repo_key) do
      Workspace.safe_git(["-C", clone, "update-ref", "-d", "refs/heads/#{branch}"])
    end

    :ok
  end

  defp drop_qa_branch(_spec), do: :ok

  # The parts of a push the run left (it failed or ended before its branch reached GitHub).
  defp drop_push_parts(%{ticket: %{repo_key: repo_key}, repo: %{branch: branch}}) do
    with {:ok, clone} <- RepoClone.path(repo_key), do: GitEndpoint.drop_parts(clone, branch)
    :ok
  end

  defp drop_push_parts(_spec), do: :ok

  # The gate places a run by the base commit's manifest: it reads no branch.
  defp place(ticket, opts) do
    with {:ok, base} <- base(ticket, opts), do: host(ticket, run_tree(base, {:base, nil}), opts)
  end

  # The repository's clone, its base commit and the base commit's manifest, which holds every run of
  # a repository without one or with one Symphony's loader refuses.
  defp base(%{repo_key: repo_key}, opts) do
    base_branch = Config.base_branch(repo_key)

    with {:ok, clone} <- clone(repo_key, opts),
         {:ok, base_commit} <- given_base_commit(opts, clone, base_branch),
         {:ok, manifest} <- manifest(clone, base_commit) do
      {:ok, %{clone: clone, base_branch: base_branch, base_commit: base_commit, manifest: manifest}}
    end
  end

  # The host for a run on `place`'s tree, picked among the places its manifest gives the run's kind
  # for the change it works on (`RepoManifest.placement/3`): a QA run's passes; a coding run's files
  # changed against the base commit, its plan's parts and the QA passes that failed on its change
  # (`CodingScope`); with none of them the manifest's places for the kind (`placement/2`).
  defp host(ticket, place, opts) do
    kind = Keyword.get(opts, :kind, :implementation)
    change = [files: changed_files(place)] ++ change_scope(ticket, kind, opts)
    entries = RepoManifest.placement(place.manifest, kind, change)

    with {:ok, host_id, host_kind} <- placement(ticket, entries, Keyword.get(opts, :subject), Keyword.get(opts, :reserve_for)),
         capacity = Infrastructure.host_capacity(host_id),
         {:ok, runner} <- runner(BuildInfo.runner_tree(), capacity, ticket),
         {:ok, claude_code} <- claude_code(runner.platform, capacity),
         image = Keyword.get_lazy(opts, :image, fn -> image(host_kind) end),
         :ok <- image_pull(image) do
      vm_limits = Infrastructure.host_limits_for_agent(host_id)
      {:ok, Map.merge(place, %{host_id: host_id, vm_limits: vm_limits, host_kind: host_kind, runner: runner, claude_code: claude_code, image: image})}
    end
  end

  defp branch(ticket, opts), do: Keyword.get(opts, :branch, "auto/#{ticket.identifier}")

  defp changed_files(%{tree_commit: tree, base_commit: base}) when tree == base, do: []

  # A diff git cannot read (it names commits the clone holds) is no change known: `placement/2`.
  defp changed_files(%{clone: clone, tree_commit: tree, base_commit: base}) do
    {output, status} = Workspace.safe_git(["-C", clone, "diff", "--name-only", base, tree])
    if status == 0, do: String.split(output, "\n", trim: true), else: []
  end

  defp change_scope(_ticket, :qa, opts), do: [qa_passes: qa_passes(opts[:qa])]

  defp change_scope(%{issue_id: issue_id}, kind, _opts) do
    if kind in RunKind.coding_kinds(), do: CodingScope.of(issue_id), else: []
  end

  defp qa_passes(%{passes: passes}) when is_list(passes), do: passes
  defp qa_passes(_qa), do: []

  # The tree the run works on is the one the runner has after its checkout
  # (`SymphonyElixir.Runner.Prepare`): a QA run's `qa.head`; else its branch as Symphony's clone
  # holds it (the clone is the runner's origin; a pull request's head was fetched there just
  # before), with the base commit merged in when a ticket's branch is behind it and git merges it
  # cleanly (the tree `git merge-tree` writes, which the runner's merge makes again); else a new
  # branch at the base commit. A branch whose merge conflicts is left as it is, and the agent is told
  # to merge it.
  #
  # The manifest is the base's in what the run is held to (its checks, its secrets), as of the base
  # commit the tree holds (their merge base), so its commands name files the tree has; a tree that
  # holds the base commit takes the base's. When that commit has no manifest Symphony's loader
  # takes, the base commit's stands in. What the software is made of and how it starts is the tree's
  # own to say (`RepoManifest.with_software_of/2`): an app the branch adds is one the run can open.
  defp run_tree(base, {:base, _head}), do: Map.merge(base, %{tree_commit: base.base_commit, behind_base: nil})
  defp run_tree(base, {:merges, tree}), do: Map.merge(base, %{tree_commit: tree, behind_base: :merges, manifest: with_software_at(base, base.manifest, tree)})

  defp run_tree(base, {behind_base, head}),
    do: Map.merge(base, %{tree_commit: head, behind_base: behind_base, manifest: with_software_at(base, held_base_manifest(base, head), head)})

  defp with_software_at(%{base_commit: base_commit}, rules, base_commit), do: rules

  # A tree with no manifest, or one Symphony refuses, says nothing of its software: the base's stands in.
  defp with_software_at(base, rules, tree) do
    with {:ok, branch} <- RepoManifest.read(base.clone, tree),
         {:ok, manifest} <- RepoManifest.with_software_of(rules, branch) do
      manifest
    else
      {:error, :no_manifest} ->
        rules

      {:error, reason} ->
        Logger.warning("What #{tree} in #{base.clone} says of its software could not be read, so the base's manifest stands in: #{inspect(reason)}")
        rules
    end
  end

  defp held_base_manifest(%{clone: clone, base_commit: base_commit} = base, head) do
    case Workspace.safe_git(["-C", clone, "merge-base", head, base_commit]) do
      {merge_base, 0} -> merge_base |> String.trim() |> base_manifest_at(base)
      _unrelated -> base.manifest
    end
  end

  defp base_manifest_at(base_commit, %{base_commit: base_commit} = base), do: base.manifest

  defp base_manifest_at(commit, base) do
    case RepoManifest.read(base.clone, commit) do
      {:ok, manifest} ->
        manifest

      {:error, reason} ->
        Logger.warning("The manifest at #{commit} in #{base.clone} could not be read, so the base commit's stands in: #{inspect(reason)}")
        base.manifest
    end
  end

  defp work_tree(base, _ticket, :qa, opts), do: head_tree(base, get_in(opts, [:qa, :head]))

  defp work_tree(base, ticket, _kind, opts) do
    case {branch_head(base.clone, branch(ticket, opts)), Keyword.get(opts, :subject, {:ticket, ticket.issue_id})} do
      # Symphony's clone knows only what was pushed: the ticket's sandbox, or its save, may hold commits that were not,
      # made on an older base. The runner merges the base into those; a new branch has nothing to merge.
      # A pull request's head was fetched into the clone before, so it has one.
      {nil, _ticket} -> {:merges, base.base_commit}
      {head, {:ticket, _issue_id}} -> ticket_branch_tree(base, head)
      {head, _pull_request} -> head_tree(base, head)
    end
  end

  defp head_tree(base, head) when is_binary(head) and head != base.base_commit, do: {nil, head}
  defp head_tree(_base, _head), do: {:base, nil}

  defp ticket_branch_tree(%{clone: clone, base_commit: base_commit} = base, head) do
    cond do
      head == base_commit -> {:base, nil}
      git_ok?(clone, ["merge-base", "--is-ancestor", base_commit, head]) -> {nil, head}
      true -> merge_tree(base, head)
    end
  end

  defp merge_tree(%{clone: clone, base_commit: base_commit}, head) do
    case Workspace.safe_git(["-C", clone, "merge-tree", "--write-tree", "--no-messages", head, base_commit]) do
      {output, 0} -> {:merges, output |> String.split("\n", trim: true) |> hd()}
      _conflicts -> {:conflicts, head}
    end
  end

  defp branch_head(clone, branch), do: commit_of(clone, "refs/heads/#{branch}")

  defp git_ok?(clone, args), do: match?({_output, 0}, Workspace.safe_git(["-C", clone | args]))

  # What `run.start` names of the runner: its tree, the platform the host reported, and that
  # platform's tarball's SHA-256, which the host checks the tarball it downloads against. A host
  # fetches the runner of this build's tree from Symphony (`GET /agent/runner/:tree/:platform`): a
  # run waits while Symphony does not hold the tarball of its host's platform, rather than reach a
  # host that cannot start it. From a source checkout Symphony builds it (`RunnerBuild`).
  defp runner(runner_tree, capacity, ticket) do
    case capacity do
      %{"platform" => platform} ->
        case RunnerTarball.digest(runner_tree, platform) do
          {:ok, digest} ->
            {:ok, %{tree: runner_tree, platform: platform, sha256: digest}}

          {:error, _not_held} ->
            build = RunnerBuild.request(runner_tree, platform, ticket: build_ticket(ticket))
            {:held, {:no_runner, platform, build}}
        end

      _unreported ->
        {:held, :no_platform}
    end
  end

  # What `run.start` names of Claude Code: the pinned version, the host's platform and that
  # platform's binary's SHA-256 (`SymphonyElixir.ClaudeCode.Release`). The host fetches the pin
  # ahead of its runs (the report's answer names it, `Infrastructure.claude_code_pin/1`) and
  # reports how it stands (`capacity.claude_code`): a run waits until the host reports it ready,
  # with what the host said (fetching, retrying and when, a checksum mismatch) as the reason.
  defp claude_code(platform, capacity) do
    status = Map.get(capacity, "claude_code")

    with %{"version" => version, "state" => "ready"} <- status,
         true <- version == Release.version(),
         {:ok, claude_code} <- Release.for_platform(platform) do
      {:ok, claude_code}
    else
      _not_ready -> {:held, {:no_claude_code, pinned_status(status)}}
    end
  end

  # What the host said of the pinned version; what it said of another one says nothing of it.
  defp pinned_status(%{"version" => version} = status), do: if(version == Release.version(), do: status)
  defp pinned_status(_nothing), do: nil

  # The ticket a runner build's log lines name.
  defp build_ticket(ticket), do: %{issue_id: ticket[:issue_id], identifier: ticket[:identifier]}

  # The run image is private: a host pulls it with the credential Symphony hands over, so every run
  # with a run image waits while none can be handed over, or while the one set is one ghcr refused,
  # until a person replaces it. Even a host that reported holding it: it prunes images after each
  # start, so its last report can be stale by the time the run starts.
  defp image_pull(nil), do: :ok
  defp image_pull(_image), do: pull_credential(Infrastructure.image_pull_credential_state())

  defp pull_credential(:set), do: :ok
  defp pull_credential(:refused), do: {:held, :pull_credential_refused}
  defp pull_credential(:not_set), do: {:held, :no_pull_credential}
  defp pull_credential({:unreadable, sentence}), do: {:held, {:pull_credential_unreadable, sentence}}

  # A repository whose clone is not named, or not on this Mac, holds its runs until it is. Only a
  # dispatch makes a missing clone (`clone_if_missing`); the gate (`hold/2`) runs in the
  # orchestrator, so it only reads whether the clone is there.
  defp clone(repo_key, opts) do
    case RepoClone.path(repo_key, Keyword.take(opts, [:clone_if_missing])) do
      {:ok, clone} ->
        if Keyword.get(opts, :fetch_base, false), do: RepoClone.fetch_base(clone, Config.base_branch(repo_key))
        {:ok, clone}

      {:error, missing} ->
        {:held, missing}
    end
  end

  defp given_base_commit(opts, clone, base_branch) do
    case Keyword.fetch(opts, :base_commit) do
      {:ok, base_commit} when is_binary(base_commit) -> {:ok, base_commit}
      {:ok, nil} -> {:error, {:no_base_commit, base_branch}}
      :error -> read_base_commit(clone, base_branch)
    end
  end

  # The base commit is the base branch as Symphony's clone last fetched it, else its local branch.
  defp read_base_commit(clone, base_branch) do
    Enum.find_value(["refs/remotes/origin/#{base_branch}", "refs/heads/#{base_branch}"], {:error, {:no_base_commit, base_branch}}, fn ref ->
      case System.cmd("git", ["-C", clone | GitConfigCommands.subcommand_args(["rev-parse", "--verify", "--quiet", "#{ref}^{commit}"])], stderr_to_stdout: true) do
        {sha, 0} -> {:ok, String.trim(sha)}
        _missing -> nil
      end
    end)
  end

  # A commit's manifest never changes, and the dispatch gate asks for it at every poll of every
  # ticket: each clone keeps the read of its latest base commit, and reads again when the base moves.
  # A git error is read again next time.
  defp manifest(clone, base_commit) do
    key = {__MODULE__, :manifest, clone}

    case :persistent_term.get(key, nil) do
      {^base_commit, read} -> read
      _other_commit -> clone |> read_manifest(base_commit) |> remember(key, base_commit)
    end
  end

  defp read_manifest(clone, base_commit) do
    case RepoManifest.read(clone, base_commit) do
      {:error, :no_manifest} -> {:held, :no_manifest}
      {:error, {:invalid, problems}} -> {:held, {:invalid_manifest, problems}}
      read -> read
    end
  end

  defp remember(read, key, base_commit) do
    if !match?({:error, {:git, _output}}, read), do: :persistent_term.put(key, {base_commit, read})
    read
  end

  # A pull request's run starts from the pull request's head: GitHub's head branch is fetched into a
  # ref of Symphony's own in the clone (`refs/symphony/pull-heads/<branch>`), never straight into the
  # clone's branch, which may be a person's (`workspace.repo`). The clone's branch, the one the
  # runner clones and checks out (`SymphonyElixir.Runner.Prepare`) and its pushes fast-forward, is
  # then moved to that head: when it is behind it or missing, or, in Symphony's own clone
  # (`workspace.source`), whatever it holds (a force-pushed pull request). It is never moved while a
  # person's worktree has it checked out (`{:pull_request_branch_checked_out, branch, worktrees}`;
  # Symphony's own workspaces of it are detached), nor, in a person's checkout, past commits GitHub's
  # head does not hold (`{:pull_request_branch_apart, branch, local, head}`). It is the ticket
  # branch's rule (`RepoClone.catch_up_branch/3`), but for a person's checkout's refused heads: a pull
  # request's run fails rather than start from a head the person may not have meant. A head GitHub no longer
  # has, or one that moved since the dispatch read it, fails the dispatch: the run never starts from
  # the base in its place.
  defp fetch_pull_request_head(clone, ticket, {:pull_request, %{head_sha: head_sha}}, branch) when is_binary(branch) do
    own = "refs/symphony/pull-heads/#{branch}"
    fetch = fn -> Workspace.safe_git(["-C", clone, "fetch", "--quiet", "origin", "+refs/heads/#{branch}:#{own}"]) end

    with {_output, 0} <- Fetcher.fetch(clone, fetch),
         {:ok, head} <- read_commit(clone, own),
         :ok <- head_unmoved(branch, head_sha, head) do
      take_pull_request_head(clone, ticket.repo_key, branch, head)
    else
      {output, status} when is_integer(status) -> {:error, {:pull_request_head_unreachable, branch, String.trim(output)}}
      {:error, _reason} = error -> error
    end
  end

  defp fetch_pull_request_head(_clone, _ticket, subject, branch), do: fetch_pull_request_head(subject, branch)

  defp head_unmoved(_branch, nil, _head), do: :ok
  defp head_unmoved(_branch, head, head), do: :ok
  defp head_unmoved(branch, head_sha, head), do: {:error, {:pull_request_head_moved, branch, head_sha, head}}

  defp take_pull_request_head(clone, repo_key, branch, head) do
    local = branch_head(clone, branch)

    cond do
      local == head ->
        :ok

      not behind?(clone, local, head) and not RepoClone.managed?(repo_key) ->
        {:error, {:pull_request_branch_apart, branch, local, head}}

      true ->
        case RepoClone.detach_workspaces(clone, "refs/heads/#{branch}") do
          :ok ->
            {_output, 0} = Workspace.safe_git(["-C", clone, "update-ref", "refs/heads/#{branch}", head])
            :ok

          {:checked_out, worktrees} ->
            {:error, {:pull_request_branch_checked_out, branch, worktrees}}
        end
    end
  end

  defp fetch_pull_request_head({:pull_request, _pull_request}, nil), do: {:error, :pull_request_head_unnamed}
  defp fetch_pull_request_head(_ticket_subject, _branch), do: :ok

  # A ticket's branch moves on GitHub too, past Symphony's clone: GitHub's Update branch merges the
  # base into it, a person pushes to it, a landing run on this Mac pushes from its workspace. The
  # clone is the runner's origin and its push's base, so a run that started from the clone's older
  # head would push a branch GitHub refuses as not a fast-forward, and see no way past it (the run
  # sees only the clone's branch). So before a ticket's run, origin's branch is fetched, and the
  # clone's branch moves by one rule (`RepoClone.catch_up_branch/3`): to GitHub's head when it is
  # behind it or missing; when ahead or apart, in Symphony's own clone always, and in a person's
  # checkout only when every commit GitHub lacks came from a push GitHub refused (the ticket's
  # `git.push_failed` heads, `GitEndpoint.refused_heads/2`). A branch a person's own worktree has
  # checked out, one a person's checkout holds apart, or one whose fetch failed stays, and the ticket
  # records why (`GitEndpoint.catch_up/4`); the run is dispatched all the same.
  defp catch_up_ticket_branch(_clone, _ticket, :qa, _opts), do: :ok

  defp catch_up_ticket_branch(clone, ticket, _kind, opts) do
    case Keyword.get(opts, :subject, {:ticket, ticket.issue_id}) do
      {:ticket, _issue_id} ->
        _caught_up = GitEndpoint.catch_up(clone, ticket, branch(ticket, opts), opts[:run_id])
        :ok

      _pull_request ->
        :ok
    end
  end

  defp behind?(_clone, nil, _origin_head), do: true
  defp behind?(clone, local_head, origin_head), do: git_ok?(clone, ["merge-base", "--is-ancestor", local_head, origin_head])

  defp commit_of(clone, ref) do
    case Workspace.safe_git(["-C", clone, "rev-parse", "--verify", "--quiet", "#{ref}^{commit}"]) do
      {sha, 0} -> String.trim(sha)
      _none -> nil
    end
  end

  # A QA run verifies the head its guards read (`qa.head`): the clone keeps it as the run's own
  # branch (`qa/<identifier>`), which the git endpoint serves and the runner checks out at that head
  # (`SymphonyElixir.Runner.Prepare`). A head the clone does not hold yet is fetched with the pull
  # request's branch (`qa.pr_branch`), into its remote-tracking ref: a branch a workspace on this Mac
  # has checked out is never fetched into.
  defp keep_qa_head(clone, %{head: head} = qa, branch) when is_binary(head) and is_binary(branch) do
    with :ok <- hold_commit(clone, head, Map.get(qa, :pr_branch)),
         {_output, 0} <- Workspace.safe_git(["-C", clone, "update-ref", "refs/heads/#{branch}", head]) do
      :ok
    else
      {output, status} when is_integer(status) -> {:error, {:qa_head_unreachable, head, String.trim(output)}}
      {:error, _reason} = error -> error
    end
  end

  defp keep_qa_head(_clone, _qa, _branch), do: :ok

  defp hold_commit(clone, head, pr_branch) do
    cond do
      commit?(clone, head) ->
        :ok

      is_binary(pr_branch) ->
        refspec = "+refs/heads/#{pr_branch}:refs/remotes/origin/#{pr_branch}"
        _fetched = Fetcher.fetch(clone, fn -> Workspace.safe_git(["-C", clone, "fetch", "--quiet", "origin", refspec]) end)
        if commit?(clone, head), do: :ok, else: {:error, {:qa_head_unreachable, head, "origin's #{pr_branch} does not hold it"}}

      true ->
        {:error, {:qa_head_unreachable, head, "the clone does not hold it and the pull request's branch is unknown"}}
    end
  end

  defp commit?(clone, head), do: match?({_output, 0}, Workspace.safe_git(["-C", clone, "cat-file", "-e", "#{head}^{commit}"]))

  defp read_commit(clone, ref) do
    {sha, 0} = System.cmd("git", ["-C", clone | GitConfigCommands.subcommand_args(["rev-parse", "--verify", "#{ref}^{commit}"])], stderr_to_stdout: true)
    {:ok, String.trim(sha)}
  end

  # A pull request's run has a sandbox of its own, so no host to go back to. No host at all names
  # the kind of the first place the run may go.
  defp placement(ticket, [{first_kind, _requirements} | _rest] = entries, subject, reserve_for) do
    own_sandbox = match?({:pull_request, _pull_request}, subject)

    case Placement.pick_in_order(ticket, entries, own_sandbox: own_sandbox, reserve_for: reserve_for) do
      {:ok, host_id, host_kind} -> {:ok, host_id, host_kind}
      {:error, :no_host} -> {:held, {:no_host, first_kind}}
      {:error, {:missing, capabilities}} -> {:held, {:missing, capabilities}}
      {:error, {:refused, host_name, reason}} -> {:held, {:start_refused, host_name, reason}}
      {:error, {:stopped, host_name, who}} -> {:held, {:host_stopped, host_name, who}}
      {:error, {:updating, host_name}} -> {:held, {:host_updating, host_name}}
      {:error, {:resizing, host_name}} -> {:held, {:host_resizing, host_name}}
      {:error, full} -> {:held, full}
    end
  end

  @doc """
  The address hosts reach Symphony at (`SymphonyElixir.Infrastructure.AgentUrl.resolve/1`, which
  may ask the Tailscale CLI), read in a task of its own (`SymphonyElixir.TaskSupervisor`) for
  `wait_ms` at most (#{@symphony_url_wait_ms} ms by default); nil when there is none or the read
  does not answer in time. The orchestrator's poll task reads it once per poll for the dispatch
  gates (`hold/2`'s `symphony_url`); a dispatch reads it when it is not given. Option `resolve`:
  the read, `AgentUrl.resolve/0` by default.
  """
  @spec read_symphony_url(keyword()) :: String.t() | nil
  def read_symphony_url(opts \\ []) do
    task = Task.Supervisor.async_nolink(SymphonyElixir.TaskSupervisor, Keyword.get(opts, :resolve, &AgentUrl.resolve/0))

    case Task.yield(task, Keyword.get(opts, :wait_ms, @symphony_url_wait_ms)) || Task.shutdown(task, :brutal_kill) do
      {:ok, url} when is_binary(url) -> url
      _none_or_late -> nil
    end
  end

  # The address the runner reaches Symphony at. A sandbox reaches it only through its egress proxy,
  # which tunnels HTTPS and nothing else, so an address that is not `https://` holds the run rather
  # than start a runner that could never report.
  defp symphony_url(opts) do
    case Keyword.get_lazy(opts, :symphony_url, fn -> read_symphony_url() end) do
      url when is_binary(url) and url != "" -> https_address(url)
      _none -> {:error, :no_agent_url}
    end
  end

  defp symphony_url_hold(url) when is_binary(url) and url != "" do
    case https_address(url) do
      {:held, reason} -> reason
      {:ok, _https} -> nil
    end
  end

  defp symphony_url_hold(_not_read), do: nil

  # The token Claude Code logs in with in the sandbox is Symphony's own, which Connect Claude stores
  # (`Infrastructure.claude_connection/0`): a run that names it as a credential is held while there
  # is none or it has expired, and the gate holds every run for it.
  defp claude_token(opts) do
    needs_token? = Infrastructure.claude_credential_name() in Keyword.get(opts, :credentials, [])
    hold = needs_token? && claude_token_hold()
    if hold, do: {:held, hold}, else: :ok
  end

  defp claude_token_hold do
    case Infrastructure.claude_connection() do
      %{connected: false} -> :claude_not_connected
      %{expired: true} -> :claude_connection_expired
      _connected -> nil
    end
  end

  # The repository's allowed domains (or `opts`' `egress`), and the host and port of the model's
  # endpoint when the run's agent reaches Claude elsewhere than Anthropic's API
  # (`execution.providers.anthropic.base_url`): the sandbox's proxy lets nothing else out.
  defp egress(ticket, opts) do
    domains = Keyword.get_lazy(opts, :egress, fn -> Config.host_run_allowed_domains(ticket.repo_key) end)

    case opts |> Keyword.get(:agent, %{}) |> Map.get(:base_url) |> model_host() do
      nil -> domains
      host -> Enum.uniq(domains ++ [host])
    end
  end

  defp model_host(url) when is_binary(url) do
    case URI.parse(url) do
      %URI{host: host, port: port} when is_binary(host) and host != "" and is_integer(port) -> "#{host}:#{port}"
      _not_an_address -> nil
    end
  end

  defp model_host(_none), do: nil

  defp https_address(url) do
    url = url |> String.trim_trailing("/") |> String.replace_suffix("/agent", "")
    if URI.parse(url).scheme == "https", do: {:ok, url}, else: {:held, {:symphony_not_https, url}}
  end

  # The run is given the manifest of its host's platform (`RepoManifest.for_platform/2`): the host
  # installs the spec's runtimes and the runner runs its commands, whatever other platforms need.
  defp spec(ticket, kind, place, opts) do
    adapters = adapters(kind, place.manifest, place.host_kind)
    egress = egress(ticket, opts) ++ browser_download_sites(kind, place.manifest, ticket.repo_key)
    internet_access = Keyword.get_lazy(opts, :internet_access, fn -> Config.internet_access(ticket.repo_key) end)
    agent = Keyword.get(opts, :agent, %{})
    reaches = %{hosts: ReachableHosts.named(egress, place.manifest), internet_access: internet_access}

    prompt =
      kind
      |> prompt(opts[:prompt], place.manifest, agent, adapters)
      |> with_reachable_hosts(kind, reaches, agent)
      |> with_protected_paths(kind, agent)
      |> behind_base_note(place)

    ticket
    |> RunSpec.build(kind, RepoManifest.for_platform(place.manifest, place.host_kind),
      run_id: opts[:run_id],
      git_url: opts[:git_url],
      api_url: opts[:api_url],
      base_commit: place.base_commit,
      merge_base: place.behind_base == :merges,
      branch: branch(ticket, opts),
      base_branch: place.base_branch,
      limits: Keyword.get_lazy(opts, :limits, fn -> sandbox_limits(place.host_id) end),
      image: place.image,
      runner_tree: place.runner.tree,
      claude_code_version: place.claude_code.version,
      prompt: prompt,
      plan: opts[:plan],
      agent: agent,
      subject: Keyword.get(opts, :subject, {:ticket, ticket.issue_id}),
      phase: opts[:phase],
      resume_id: opts[:resume_id],
      egress: egress,
      internet_access: internet_access,
      credentials: Keyword.get(opts, :credentials, []),
      adapters: adapters,
      browser_adapter: browser_adapter(kind, place.manifest),
      qa: opts[:qa],
      ci_failure: opts[:ci_failure],
      pr_conflict: opts[:pr_conflict],
      qa_steps: Keyword.get(opts, :qa_steps, []),
      host_id: place.host_id,
      commit_identity: Keyword.get_lazy(opts, :commit_identity, fn -> RunSpec.commit_identity(place.clone) end)
    )
    |> Map.update!(:context, &TicketContext.cap(&1, @context_max_bytes))
  end

  # A sandbox may use every core of its host: the system splits them between the sandboxes that compete.
  # Its memory is the room the host has for its tickets' sandboxes, of which its reserve is guaranteed to it
  # whatever the others use: while several run, the host's agent keeps each one's reserve from the others. An agent that
  # is sent the room of runs and GitHub jobs together (`work_room_mb` of the limits) shares that one instead.
  # On a host nobody set limits on, or whose agent said nothing of its size yet, it gets what the
  # agent's slot is sized for.
  defp sandbox_limits(host_id) do
    room = Infrastructure.host_sandbox_room(host_id)
    cpus = room.cpus || @default_limits.cpus

    case Infrastructure.host_vm_limits(host_id) do
      nil ->
        %{@default_limits | cpus: cpus}

      limits ->
        memory_mb = max(room.memory_mb || limits.place_max_mb, limits.place_reserve_mb)
        %{cpus: cpus, memory_mb: memory_mb, memory_reservation_mb: limits.place_reserve_mb}
    end
  end

  # A Linux host runs the run in this build's run image, base tools only; on a macOS host the host
  # VM's image plays its part. Both start the runner tarball they fetched from Symphony.
  defp image(:linux), do: BuildInfo.run_image()
  defp image(:macos), do: nil

  # A QA run's prompt ends with the products it drives: their adapters, gaps and catalogs.
  # A QA pass's prompt names each tool by its marker: it leaves for the host with the name the
  # harness of the run's agent calls each by (the one the run names, else the runner's own), so the
  # run's spec and whatever shows its prompt hold what the agent read. Its evidence folder stays a
  # marker, which only the runner can fill.
  defp prompt(:qa, prompt, manifest, agent, _adapters) when is_binary(prompt) do
    [String.trim_trailing(prompt), QaProducts.prompt_section(manifest)]
    |> Enum.reject(&(&1 == ""))
    |> Enum.join("\n\n")
    |> ToolNames.fill_markers(Map.get(agent, :harness) || RunnerMcp.runner_harness())
  end

  # A coding run that has the web adapter is told to look at what it changed before it hands off,
  # and what each product's app is started with, each tool named as its agent's harness calls it.
  defp prompt(kind, prompt, manifest, agent, adapters) when kind in @coding_kinds and is_binary(prompt) do
    if QaProducts.web_adapter() in adapters,
      do:
        [String.trim_trailing(prompt), @look_section, QaProducts.opening_section(manifest)]
        |> Enum.reject(&(&1 == ""))
        |> Enum.map_join("\n\n", &String.trim_trailing/1)
        |> ToolNames.fill_markers(Map.get(agent, :harness) || RunnerMcp.runner_harness()),
      else: prompt
  end

  defp prompt(_kind, prompt, _manifest, _agent, _adapters), do: prompt

  # The run is told which hosts its sandbox reaches before it plans on one it doesn't.
  defp with_reachable_hosts(prompt, kind, reaches, agent) when is_binary(prompt) do
    case ReachableHosts.prompt_section(kind, reaches, Map.get(agent, :harness) || RunnerMcp.runner_harness()) do
      "" -> prompt
      section -> String.trim_trailing(prompt) <> "\n\n" <> section
    end
  end

  defp with_reachable_hosts(nil, _kind, _reaches, _agent), do: nil

  # A coding run is told which paths are protected before it edits one: a push that changes one is
  # refused. A QA pass's prompt names them itself (`SymphonyElixir.QaAgent`).
  defp with_protected_paths(prompt, kind, agent) when kind in @coding_kinds and is_binary(prompt),
    do: String.trim_trailing(prompt) <> "\n\n" <> PathUnlock.protected_section(Map.get(agent, :harness) || RunnerMcp.runner_harness())

  defp with_protected_paths(prompt, _kind, _agent), do: prompt

  # A ticket's branch behind the base that git could not merge it with is run as it is: its agent
  # merges the base in and resolves the conflicts.
  defp behind_base_note(prompt, %{behind_base: :conflicts, base_branch: base_branch, base_commit: base_commit}) do
    note = """
    ## The branch is behind #{base_branch}

    This branch does not have #{base_branch}'s latest commit (#{base_commit}), and merging it conflicts, so the \
    workspace holds the branch as it was. Merge it first (`git merge #{base_commit}`), resolve the conflicts, \
    and commit the merge before the rest of the work.
    """

    [prompt, note] |> Enum.reject(&(&1 in [nil, ""])) |> Enum.map_join("\n\n", &String.trim_trailing/1)
  end

  defp behind_base_note(prompt, _place), do: prompt

  # A QA run drives every product with an app environment through its UI adapter: the one its
  # manifest names (`ui.adapter`), else its platform's default.
  defp adapters(:qa, %RepoManifest{products: products}, _host_kind) do
    products
    |> Enum.filter(&match?(%Product{app: %Product.App{}}, &1))
    |> Enum.flat_map(&List.wrap(QaProducts.adapter_name(&1)))
    |> Enum.uniq()
  end

  # A coding run on a Linux host looks at the web products it changes through the web adapter alone:
  # never a desktop or an emulator adapter, and none on a macOS host, which starts no app services.
  defp adapters(kind, %RepoManifest{} = manifest, :linux) when kind in @coding_kinds do
    if QaProducts.web_products(manifest) == [], do: [], else: [QaProducts.web_adapter()]
  end

  defp adapters(_kind, _manifest, _host_kind), do: []

  # A run that walks the test steps on a web product (a coding run, and a CI Fix or Review Feedback run,
  # whose steps run the same tests) runs the repository's Playwright tests with the web adapter's
  # headless Chromium, on any host: the host fetches the adapter and the runner points the run's
  # commands at its browser. It opens no ui_* tool, which only `adapters/3` does.
  defp browser_adapter(kind, %RepoManifest{} = manifest) when kind in @test_step_kinds do
    if QaProducts.web_products(manifest) == [], do: nil, else: QaProducts.web_adapter()
  end

  defp browser_adapter(_kind, _manifest), do: nil

  # A run on a web product also downloads the browsers its repository's own Playwright versions need, unless
  # the repository turned that off (`SymphonyElixir.Config.browser_downloads?/1`).
  defp browser_download_sites(kind, manifest, repo_key) do
    downloads? = browser_adapter(kind, manifest) != nil and Config.browser_downloads?(repo_key)
    if downloads?, do: [PlaywrightBrowser.download_site()], else: []
  end

  defp host_of(run_id) do
    case RunStore.get_run_spec(run_id) do
      %{host_id: host_id} when is_binary(host_id) -> {:ok, host_id}
      _none -> {:error, :unknown_run}
    end
  end
end
