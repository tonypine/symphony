defmodule SymphonyElixir.QaPolicy do
  @moduledoc """
  The QA state's skip rule: which changes need a QA run, and which skip it.

  The rule is hybrid, as the design says. A deterministic rule reads the change's reach on the
  repository's architecture map (`SymphonyElixir.QaAgent.Selection`, `SymphonyElixir.RepoManifest.Reach`):
  QA runs one pass per client and platform the change reaches, and skips a change that reaches no
  client (docs, tests, `auto_review.skip_globs` paths, a backend nothing connects to, a catalog
  alone). A head that changes no paths at all is neither: there is nothing to
  verify, and the ticket is held rather than skipped (`SymphonyElixir.ClosedPullRequest`). The Code
  Review verdict carries the decision — `SymphonyElixir.CodeReview` asks this module at approve time
  and records the outcome with its reason — and the QA state's own run re-checks it
  (`SymphonyElixir.QaVerification`), so a skipped ticket never starts an agent and every skip is
  auditable in the ticket's ledger.

  A pass is kept across a later push unless that push reaches the product: `fix_decision/3` reads the
  push's own paths by the same decision, so a fix to a test or a CI file starts no second pass.

  A groomed ticket's plan can ask for QA itself: while a check only QA proves (`proof: qa` or
  `design`) is open, a `qa:skip` label or a docs-only diff does not skip the run
  (`SymphonyElixir.TicketJourney.owed_by_qa/1`); every enabled playbook runs then.

  A groomed ticket's plan can also spare the pass: when it says nothing on screen changes (its layers
  hold neither `screen` nor `gallery`), holds no check QA proves and the pass is not asked live, a
  reach alone does not start the `macos_app` pass (a Swift file that draws nothing). The
  decision is a skip with the reason; a `qa:macos_app` label still runs it, and another selected
  playbook runs alone. A ticket with no plan is decided by its reach.

  A run can have nothing on screen to judge: a `macos_app` pass selected although the change reaches
  no macOS client (a `qa:macos_app` label on a backend change, say) and the ticket has no
  `## User walkthrough`. Its `macos_app` playbook is then marked `scope: :none`, so
  the QA agent is told up front that building and launching the app are the whole check, and the
  merge stays gated on the app starting (`SymphonyElixir.QaVerification`).

  A `macos_app` playbook whose app the repository's manifest at the head gives a server to start
  first (`app.needs`, `SymphonyElixir.RepoManifest.macos_app_needs_server?/1`, carried as
  `live_server: true`) is marked `live: true` when the ticket's plan asks for the live server (`SymphonyElixir.QaAgent.Selection.live/1`):
  it sets a QA check QA still walks on the live server. The plan decides, never the words of a step
  or the changed paths; a plan with no setting on its QA checks, and a ticket with no plan, get
  fixtures only. A `qa:live` label marks it live and a `qa:fixture` label never does. The same rule
  selects the playbook for a diff outside its paths. The mark is a fact the pass's prompt and plan
  checks read (`SymphonyElixir.QaAgent.PlanCheck`). Either way the playbook keeps the reason as `live_reason`, which the
  QA report's header states. A `macos_app` playbook without `live_server` is never live: when the
  plan asks for the server it keeps that reason too.
  """

  require Logger

  alias SymphonyElixir.Config
  alias SymphonyElixir.Linear.Issue
  alias SymphonyElixir.QaAgent.Selection
  alias SymphonyElixir.RepoManifest
  alias SymphonyElixir.TicketEvents
  alias SymphonyElixir.TicketJourney
  alias SymphonyElixir.Verification
  alias SymphonyElixir.Workspace

  @plan_spares_macos_app "the plan says nothing on screen changes and has no QA or design check, so there is nothing for QA to judge"

  @typedoc """
  Whether the change needs a QA run — and with which playbooks — or skips it, with the recorded
  reason. `:nothing_to_verify` is a head that changes no files: not a docs-only change but no change
  at all (a workspace built from the base branch, a branch whose work already landed), so the
  callers hold the ticket instead of landing it.
  """
  @type decision :: {:run, [Selection.playbook()], String.t()} | {:skip, String.t()} | {:nothing_to_verify, String.t()}

  @doc """
  The decision for `issue`'s change: the paths `sha` (default `HEAD`) changes against the merge
  base of `origin/<base>` in `workspace`. A diff that cannot be read runs QA rather than skipping
  it, so a broken read never smuggles a change past verification. Whether the app has a live
  server, and the map the change's reach is read on, from the repository's manifest at `sha`
  (`opts[:read_manifest]`, default `SymphonyElixir.RepoManifest.read/2`). The reach is recorded on
  the ticket with the decision (`reach.traced`, once per head and decision).
  """
  @spec decide(Issue.t(), map(), keyword()) :: decision()
  def decide(%Issue{} = issue, settings, opts) do
    workspace = Keyword.fetch!(opts, :workspace)
    repo_key = Keyword.get(opts, :repo_key) || Map.get(issue, :repo_key)
    sha = Keyword.get(opts, :sha) || "HEAD"
    manifest = manifest(workspace, sha, Keyword.get(opts, :read_manifest, &RepoManifest.read/2))
    selection = [live_server?: manifest != nil and RepoManifest.macos_app_needs_server?(manifest), manifest: manifest]

    changed = changed_paths(workspace, repo_key, sha, opts)

    decision =
      case changed do
        {:ok, paths} ->
          decision(issue, settings, paths, selection)

        {:error, reason} ->
          {:run, Selection.unplaced(enabled_playbooks(settings, selection)), "the changed paths could not be read (#{format_reason(reason)})"}
      end

    log_selection(issue, sha, decision, settings, selection)
    record_reach(issue, repo_key, {changed, sha}, decision, {settings, manifest})
    decision
  end

  @doc """
  Whether a QA pass on `opts[:passed_head]` still covers the head `opts[:sha]`, for the pushes made in
  between: `{:keep, reason}` when what they changed reaches no client QA walks, by the same decision
  that sends a change to QA (`SymphonyElixir.QaAgent.Selection.decide_by_paths/4`), and
  `{:walk, reason}` when it does or cannot be read. `opts` are those of `decide/3`.
  """
  @spec fix_decision(Issue.t(), map(), keyword()) :: {:keep, String.t()} | {:walk, String.t()}
  def fix_decision(%Issue{} = issue, settings, opts) do
    workspace = Keyword.fetch!(opts, :workspace)
    sha = Keyword.fetch!(opts, :sha)
    manifest = manifest(workspace, sha, Keyword.get(opts, :read_manifest, &RepoManifest.read/2))
    selection = [live_server?: manifest != nil and RepoManifest.macos_app_needs_server?(manifest), manifest: manifest]

    case fix_paths(workspace, Keyword.get(opts, :repo_key), {Keyword.fetch!(opts, :passed_head), sha}, opts) do
      {:ok, []} ->
        {:keep, "the pushes since changed nothing of their own"}

      {:ok, paths} ->
        case Selection.decide_by_paths(issue, paths, settings.auto_review, selection_opts(settings, selection)) do
          {:skip, reason} -> {:keep, reason}
          {:run, playbooks} -> {:walk, reached_reason(playbooks)}
          {:run, _playbooks, reason} -> {:walk, reason}
        end

      {:error, reason} ->
        {:walk, "the paths changed since QA's pass could not be read (#{format_reason(reason)})"}
    end
  end

  # The paths the pushes between `passed_head` and `sha` changed themselves. The base branch may have
  # been merged in between, whose changes are not the fix's: git merges the base commit `sha` holds into
  # `passed_head` in memory, and what `sha` differs in from that is the fix's own. A file that merge
  # conflicts in always differs, so a conflict's resolution counts as changed. `merge-tree` exits 1 on a
  # conflict and names the tree on its first line either way.
  defp fix_paths(workspace, repo_key, {passed_head, sha}, opts) do
    git = Keyword.get(opts, :git, &default_git/2)
    base = "origin/" <> Config.base_branch(repo_key)

    with {merge_base, 0} <- git.(["merge-base", base, sha], workspace),
         {merged, status} when status in [0, 1] <- git.(["merge-tree", "--write-tree", passed_head, String.trim(merge_base)], workspace),
         tree = merged |> String.split("\n") |> hd() |> String.trim(),
         {output, 0} <- git.(["diff", "--name-only", "--no-renames", tree, sha], workspace) do
      {:ok, output |> String.split("\n", trim: true) |> Enum.map(&String.trim/1)}
    else
      {output, status} -> {:error, {:git_failed, status, to_string(output)}}
    end
  end

  # The reach the decision read, kept on the ticket (`reach.traced`) for the later stages and the
  # person, at the head it was read at; a change whose paths could not be read, a repository with no
  # manifest, or a head known only as `HEAD`, has none.
  defp record_reach(issue, repo_key, {{:ok, paths}, sha}, decision, {settings, %RepoManifest{} = manifest}) do
    with head when head != "HEAD" <- sha do
      reach = Selection.trace_reach(paths, settings.auto_review, manifest)
      {verdict, reason} = verdict_of(decision)

      payload = %{
        head: head,
        parts: reach.parts,
        catalogs: reach.catalogs,
        passes: Enum.map(reach.qa_passes, &%{part: &1.part, platform: &1.platform && Atom.to_string(&1.platform), catalogs: &1.catalogs}),
        decision: verdict,
        reason: reason
      }

      case TicketEvents.record(repo_key, issue.id, "reach.traced", payload) do
        {:ok, _event} -> :ok
        {:error, error} -> Logger.warning("Failed to record the change's reach for #{issue.identifier}: #{inspect(error)}")
      end
    end

    :ok
  end

  defp record_reach(_issue, _repo_key, _changed, _decision, _manifest), do: :ok

  defp verdict_of({:run, _playbooks, reason}), do: {"run", reason}
  defp verdict_of({verdict, reason}), do: {Atom.to_string(verdict), reason}

  # A manifest that cannot be read is none: the app has no live server and the map no reach.
  defp manifest(workspace, sha, read_manifest) do
    case read_manifest.(workspace, sha) do
      {:ok, manifest} -> manifest
      {:error, _reason} -> nil
    end
  end

  # One line per decision: the playbooks it runs, and why each other one does not run, which names
  # the setting an off playbook needs (`verification.enabled` or `verification.dev_server`, say).
  defp log_selection(issue, sha, decision, settings, selection) do
    {verdict, selected} =
      case decision do
        {:run, playbooks, _reason} -> {"run", Enum.map(playbooks, & &1.kind)}
        {verdict, reason} -> {"#{verdict} reason=#{inspect(reason)}", []}
      end

    opts = selection_opts(settings, selection)
    untriggered = for %{kind: kind} <- Selection.playbooks(settings.auto_review, opts), kind not in selected, do: "#{kind}: not triggered"
    off = for {kind, why} <- Selection.unavailable(settings.auto_review, opts), do: "#{kind}: #{why}"

    Logger.info(
      "QA selection issue_id=#{issue.id} issue_identifier=#{issue.identifier} sha=#{sha} decision=#{verdict} " <>
        "playbooks=#{Enum.join(selected, ",")} not_selected=#{inspect(Enum.join(untriggered ++ off, "; "))}"
    )
  end

  def decision(issue, settings, paths, selection \\ [])

  @doc """
  The decision for an already-listed set of changed paths. No changed path is nothing to verify,
  whatever the labels say: an empty diff never skips QA into `Merging`. `selection` adds to the
  settings' selection options (`live_server?: true` when the app has a live server).
  """
  @spec decision(Issue.t(), map(), [String.t()], keyword()) :: decision()
  def decision(%Issue{}, _settings, [], _selection), do: {:nothing_to_verify, "the head changes no files against its base branch"}

  def decision(%Issue{} = issue, settings, paths, selection) when is_list(paths) do
    case Selection.decide(issue, paths, settings.auto_review, selection_opts(settings, selection)) do
      {:skip, reason} -> skip(issue, settings, reason, selection)
      {:run, playbooks} -> run(issue, playbooks)
      {:run, playbooks, reason} -> run_unplaced(issue, playbooks, reason)
    end
  end

  defp selection_opts(settings, selection), do: Verification.selection_opts(settings) ++ selection

  # A groomed ticket whose plan holds an open check only QA proves is never skipped: the plan asked
  # for the pass, whatever a label or the diff says. With no playbook on, nothing can run it.
  defp skip(issue, settings, reason, selection) do
    case {TicketJourney.owed_by_qa(issue), enabled_playbooks(settings, selection)} do
      {[_ | _] = checks, [_ | _] = playbooks} ->
        ids = Enum.map_join(checks, ", ", & &1.id)
        {playbooks, live_note} = mark_live(issue, playbooks)
        {:run, playbooks, "the plan has open checks only QA proves (#{ids}), so QA is not skipped though #{reason}" <> live_note}

      _nothing_owed_or_no_playbook ->
        {:skip, reason}
    end
  end

  defp run(issue, playbooks) do
    case spare_macos_app(issue, playbooks) do
      {:spared, []} -> {:skip, @plan_spares_macos_app}
      {:spared, rest} -> run_selected(issue, rest)
      :kept -> run_selected(issue, playbooks)
    end
  end

  # The map could not place the change: every enabled playbook runs, and the reason says why.
  defp run_unplaced(issue, playbooks, reason) do
    {playbooks, live_note} = mark_live(issue, playbooks)
    {:run, playbooks, reason <> live_note}
  end

  # A groomed ticket's plan spares the `macos_app` pass the reach started: it says nothing on
  # screen changes, holds no check QA proves, and the pass is not asked live. A `qa:macos_app`
  # label still wins.
  defp spare_macos_app(issue, playbooks) do
    {macos_app, rest} = Enum.split_with(playbooks, &(&1.kind == "macos_app"))

    if macos_app != [] and TicketJourney.groomed?(issue) and not Selection.labelled?(issue, "macos_app") and
         not TicketJourney.on_screen?(issue) and not TicketJourney.qa_checks?(issue) and not elem(Selection.live(issue), 0) do
      {:spared, rest}
    else
      :kept
    end
  end

  defp run_selected(issue, playbooks) do
    {playbooks, live_note} = mark_live(issue, playbooks)

    if nothing_on_screen?(issue, playbooks) do
      {:run, Enum.map(playbooks, &scope_none/1),
       "nothing on screen to judge: the change reaches no client the selected playbooks drive and the ticket has no `## User walkthrough`, " <>
         "so building and launching the app are the whole check" <> live_note}
    else
      {:run, playbooks, reached_reason(playbooks) <> live_note}
    end
  end

  defp reached_reason(playbooks) do
    case Enum.flat_map(playbooks, &Map.get(&1, :passes, [])) do
      [] -> "the ticket asks for the pass"
      passes -> "the change reaches " <> Enum.map_join(passes, ", ", &pass_with_catalogs/1)
    end
  end

  defp pass_with_catalogs(%{catalogs: []} = pass), do: Selection.pass_name(pass)
  defp pass_with_catalogs(pass), do: "#{Selection.pass_name(pass)} (shown in #{Enum.join(pass.catalogs, ", ")})"

  # Marks the `macos_app` playbook live when the plan asks for the live server, which the manifest's
  # server for the app gives, and says why in the reason.
  defp mark_live(issue, playbooks) do
    Enum.map_reduce(playbooks, "", fn
      %{kind: "macos_app", live_server: _live_server} = playbook, note ->
        case Selection.live(issue) do
          {true, why} -> {Map.merge(playbook, %{live: true, live_reason: why}), note <> "; the app gets a live server: " <> why}
          {false, why} -> {Map.put(playbook, :live_reason, why), note <> "; the app reads fixtures only: " <> why}
        end

      %{kind: "macos_app"} = playbook, note ->
        case Selection.live(issue) do
          {true, why} ->
            why = "the repository's manifest gives the app no server to start (no connection to a part with an app environment), though #{why}"
            {Map.put(playbook, :live_reason, why), note <> "; the app reads fixtures only: " <> why}

          {false, _why} ->
            {playbook, note}
        end

      playbook, note ->
        {playbook, note}
    end)
  end

  # A groomed ticket whose plan's layers hold `screen` or `gallery` always has something on screen.
  defp nothing_on_screen?(issue, playbooks) do
    Enum.any?(playbooks, &(&1.kind == "macos_app")) and not Selection.user_walkthrough?(issue) and
      not TicketJourney.on_screen?(issue) and Enum.all?(playbooks, &(Map.get(&1, :passes, []) == []))
  end

  defp scope_none(%{kind: "macos_app"} = playbook), do: Map.put(playbook, :scope, :none)
  defp scope_none(playbook), do: playbook

  @doc """
  Every enabled playbook, the broad set a run falls back to when the diff cannot be read.
  `selection` adds to the settings' selection options, as in `decision/4`: the repository's
  `manifest:` says which app playbooks it has.
  """
  @spec enabled_playbooks(map(), keyword()) :: [Selection.playbook()]
  def enabled_playbooks(settings, selection \\ []), do: Selection.playbooks(settings.auto_review, selection_opts(settings, selection))

  @doc """
  The kinds of the enabled playbooks a run did not select: the `macos_app` playbook on a server-only
  diff, say. A walkthrough step only one of them could show is `unprovable` on that run
  (`SymphonyElixir.QaVerification`), and a `qa:<kind>` label on the ticket selects it.
  """
  @spec unselected_playbooks(map(), [Selection.playbook()], keyword()) :: [String.t()]
  def unselected_playbooks(settings, selected, selection \\ []) do
    kinds = Enum.map(selected, & &1.kind)
    for %{kind: kind} <- enabled_playbooks(settings, selection), kind not in kinds, do: kind
  end

  @doc """
  The paths `sha` changes against the merge base of `origin/<base>` in `workspace`. `opts[:git]`
  overrides the git runner (tests); it is called as `git.(args, cwd)` and returns `{output, status}`.
  """
  @spec changed_paths(Path.t(), String.t() | nil, String.t(), keyword()) ::
          {:ok, [String.t()]} | {:error, term()}
  def changed_paths(workspace, repo_key, sha, opts) when is_binary(workspace) do
    git = Keyword.get(opts, :git, &default_git/2)
    base = "origin/" <> Config.base_branch(repo_key)

    with {merge_base, 0} <- git.(["merge-base", base, sha], workspace),
         {output, 0} <- git.(["diff", "--name-only", String.trim(merge_base), sha], workspace) do
      {:ok, output |> String.split("\n", trim: true) |> Enum.map(&String.trim/1)}
    else
      {output, status} -> {:error, {:git_failed, status, to_string(output)}}
    end
  end

  defp default_git(args, cwd), do: Workspace.safe_git(["-C", cwd | args], stderr_to_stdout: true)

  # `changed_paths/4` is the only producer of a reason here, and it always names a git failure.
  defp format_reason({:git_failed, status, output}), do: trim_output(status, output)

  defp trim_output(status, output) do
    trimmed = output |> to_string() |> String.trim()
    if trimmed == "", do: "git exited #{status}", else: "git exited #{status}: #{trimmed}"
  end
end
