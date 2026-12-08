defmodule SymphonyElixir.SelfHeal do
  # The blocked runs one head may spend before a changed failure stops earning a retry: the flow's
  # own bounded retries, the run that files the fix ticket, and a few more once the repair lands.
  @max_blocked_runs 5

  @moduledoc """
  The self-heal lane: a flow blocked by tooling or environment repairs itself
  instead of stopping for a person (`docs/design/state-machine.md`, principle 8 and §Guards
  "Self-heal on environment blocks", "Fix-ticket scope", "Repairs iterate on new information").

  The flow that hit the block retries it boundedly itself; once the bound is used up the block
  reaches this module, which:

    * names the broken **component** and the repo that owns its fix — Symphony for orchestration
      and structural causes, the managed project's repo for its own build/test/run setup
      (`scope/3`);
    * waits on the open ticket the run named as already covering the gap (`covered_by`), or
      files **one** fix ticket per broken component — High, or Urgent for an Urgent affected
      ticket (`SymphonyElixir.SelfHeal.Fixer`) — deduplicated: an open fix ticket for the same
      component and the same failure is reused, not filed again, keeping its priority, and the new
      failure is attached to it as evidence; a terminal one, or one for another failure, is not;
    * files a new fix ticket as a sub-ticket of the affected ticket, so it runs through the slot the
      affected ticket keeps while it waits (`SymphonyElixir.Dispatch.Slots`);
    * pauses the affected ticket on a reason that waits on the fix ticket (no Linear blocker link
      is written) (`SymphonyElixir.Pauses`), which lifts on its own when the fix goes
      terminal (`SymphonyElixir.Pauses.Dependencies`), or, for a fix merged into the repo the
      running Symphony was built from, once the running build includes it — no decision request and
      no check for a person;
    * when a repair has landed and the block recurs, compares the new failure against the last one
      (`compare/2`): a narrowed or otherwise changed failure is progress and earns another attempt,
      and the same failure with no new information escalates to a `Needs Decision` hold, with its
      decision request posted on the ticket. The retries are bounded: a change with
      #{@max_blocked_runs} blocked runs in a row escalates however the failure changed (the QA pass
      counts them across heads, `SymphonyElixir.QaVerification`), so a run that words
      the same block differently each time cannot loop. A block whose fix belongs to another repo
      than the last one's is a new break, filed in its own repo rather than compared.

  A CI check that is itself a protection (`protected-paths-check`, `SymphonyElixir.CiPoller.human_only_check?/1`)
  is never filed either: a fix ticket's goal would invite an agent to weaken the guard, so the lane
  asks a person through the Inbox instead (a `Needs Decision` hold). The PR watcher never names
  such a check as a red head's failure (`SymphonyElixir.PrWatch.Fetch`), so this is the backstop.

  A block only a person can clear (`needs_person`: a missing secret, an account, a device this host
  lacks) never reaches the filing path: the ticket's pause gets an `:environment` reason naming the
  broken component in plain words (`environment_reason/1`: "The QA machine is not reachable"),
  which the Director may release. It clears on `Unblock`, and when a QA pass or an epic review
  reaches a pass or fail verdict, which shows the environment healthy (`healthy/3`).

  The QA state sends only the blocks a fix can repair (`SymphonyElixir.QaVerification`): the ones
  the QA tools raise themselves (a refused or unreachable QA host, a tool it lacks, its host-port
  tunnel, a dev server that fails), the `needs_person` access cases, and the QA agent's structured
  `covered_by` and `needs_dev_server` answers. A `needs_dev_server` answer on a repo whose setup
  rules a dev server out of that pass (`dev_server_ruled_out/2`) is never sent: the steps it
  blocked are unprovable on that pass, not a repair to file. A QA run's own omission (an
  `inconclusive` pass) or any other block names nothing broken, so it goes to a person instead of a
  fix ticket here.

  Every effect is injectable: `opts[:store]` (the run store), `opts[:tracker]` and `opts[:fixer]`
  (the fix-ticket filer) default to the real ones and are fakes in tests.
  """

  require Logger

  alias SymphonyElixir.{
    CiPoller,
    Config,
    DecisionRequest,
    Pauses,
    RuleActions,
    RunStore,
    TicketRecord,
    TicketState,
    Verification
  }

  alias SymphonyElixir.Config.Schema
  alias SymphonyElixir.HumanActions.{PlainWords, Request}
  alias SymphonyElixir.Linear.Issue
  alias SymphonyElixir.Pauses.Dependencies
  alias SymphonyElixir.QaAgent.Selection

  @default_component "qa_environment"
  @ci_prefix "ci:"
  @grant_prefix "qa_grant:"
  @secrets_prefix "qa_secrets:"
  @dev_server "dev_server"
  @worker_host "worker_host"
  @playbook "qa_playbook"

  # The components whose fix belongs to the repo that hit the block, rather than to Symphony: its
  # own build/test/run setup, and each of its CI checks (`ci:<check name>`, the red backstop of the
  # PR and CI watcher). Everything else is structural — orchestration, agent transports, QA
  # coverage — and lands in Symphony (see §Guards "Fix-ticket scope").
  @repo_components [@dev_server]

  @condition_prefix "self_heal:"
  # A backfilled access hold's condition is its reason (`SymphonyElixir.Pauses.Backfill`), which this
  # module worded `QA blocked after <n> attempt(s): ...`.
  @backfilled_access ~r/\AQA blocked after \d+ attempt/

  @typedoc "A blocked run's outcome, as `SymphonyElixir.QaVerification` or `SymphonyElixir.SetupBlock` builds it."
  @type outcome :: map()

  @typedoc "What the self-heal lane did with the block."
  @type action :: :filed | :retry | :held | :escalated

  @doc """
  The broken component an outcome names, the unit a fix ticket is filed per. The causes the flows
  raise today map to a small closed set; anything unrecognized is the flow's own environment. A QA
  run that says the project's own server was missing (`needs_dev_server`) names the `dev_server`,
  which the project's repo sets up.
  """
  @spec component(outcome() | term()) :: String.t()
  def component(%{needs_dev_server: true}), do: @dev_server
  def component(outcome) when is_map(outcome), do: outcome |> cause() |> component_for()
  def component(_outcome), do: @default_component

  @doc """
  Why the repo's own setup rules a dev server out of a QA pass that runs the `selected` playbooks,
  or `nil` when it does not: the `dev_server` repair (turn `verification.enabled` on, set
  `verification.dev_server`) would then run against a decision the repo already made. A repo that
  configures `verification.dev_server` but keeps `verification.enabled` off made it: its server
  exists, and it must not start on this host, where every agent run would start it inside its
  sandbox. So does one whose server's `runs` rule puts it on the QA host (`every_qa_pass`,
  `live_qa_pass`). A selected playbook that runs the server itself (`web`, or a `macos_app` pass
  the rule runs it beside on the QA host) has it, so that pass is never told
  otherwise and its `needs_dev_server` block takes the repair as before. When such a `macos_app`
  playbook is enabled but not selected, the reason names it. A repo without
  `verification.dev_server`, or with verification on, gets the repair as before.
  """
  @spec dev_server_ruled_out(Schema.t(), [Selection.playbook()]) :: String.t() | nil
  def dev_server_ruled_out(%Schema{} = settings, selected) do
    cond do
      Verification.dev_server_configured?(settings) or not Verification.dev_server_command_configured?(settings) ->
        nil

      Enum.any?(selected, &runs_server?/1) ->
        nil

      own_server_playbook?(settings) ->
        "this repo runs its own server only beside the app on the QA host, in the Mac app's QA pass, " <>
          "and keeps its dev server switched off on the Symphony host, so no other pass has the server"

      true ->
        "this repo sets up a dev server but keeps it switched off on the Symphony host, so no QA pass here has the server"
    end
  end

  # The playbooks whose pass starts the project's server (`SymphonyElixir.QaAgent`'s dev server).
  defp runs_server?(playbook) do
    Map.get(playbook, :kind) == "web" or Map.get(playbook, :dev_server) == true or
      (Map.get(playbook, :live_server) == true and Map.get(playbook, :live) == true)
  end

  defp own_server_playbook?(settings) do
    settings.auto_review
    |> Selection.playbooks(Verification.selection_opts(settings))
    |> Enum.any?(&(&1.kind == "macos_app" and (Map.get(&1, :dev_server) == true or Map.get(&1, :live_server) == true)))
  end

  @doc """
  The repo key that owns the fix for `component`, per the design's scope rule: the affected repo
  for its own build/test/run setup, else Symphony's own repo (`opts[:symphony_repo_key]`, default
  the configured primary repo). `nil` when neither can be resolved.
  """
  @spec scope(String.t(), String.t() | nil, keyword()) :: String.t() | nil
  def scope(component, repo_key, opts \\ []) do
    if repo_component?(component), do: repo_key, else: symphony_repo_key(opts)
  end

  defp repo_component?(component), do: component in @repo_components or String.starts_with?(component, @ci_prefix)

  @doc """
  The canonical failure string of an outcome, built from fields that stay put when a run rewords
  the same block: the machine's own `cause` when there is one; else the sorted names of the steps
  the run marked `blocked` and the `covered_by` ticket it named; else, when it gave neither, its
  `reason`. Two blocks with the same signature are the same failure and carry no new information.
  """
  @spec signature(outcome() | term()) :: String.t()
  def signature(outcome) when is_map(outcome) do
    case Map.get(outcome, :cause) do
      nil -> stable_signature(outcome) || signature_for(Map.get(outcome, :reason))
      cause -> signature_for(cause)
    end
  end

  def signature(_outcome), do: ""

  @doc """
  How a new failure compares with the last one recorded for the same ticket: `:first` when there is
  no earlier one, `:same` when nothing changed (no new information), `:narrowed` when the new
  failure is contained in the old (progress), and `:changed` otherwise. Narrowed and changed both
  justify another targeted attempt.
  """
  @spec compare(String.t() | nil, String.t()) :: :first | :narrowed | :changed | :same
  def compare(nil, _new), do: :first

  def compare(old, new) when is_binary(old) and is_binary(new) do
    cond do
      new == "" -> :same
      old == new -> :same
      String.contains?(old, new) -> :narrowed
      true -> :changed
    end
  end

  @doc """
  Heals `issue`'s exhausted block: files or reuses the fix ticket, holds the ticket on it, or — for
  a block a person must clear, or one that recurred with no new information — takes the hold that
  pauses it for that person. Returns the action taken, or `{:error, reason}` when nothing could be
  recorded.

  An outcome whose `covered_by` names an open ticket (one that already tracks the missing
  capability) holds the ticket on that ticket instead, even when an earlier failure was recorded:
  it is the ticket waited on and gets the evidence, and no fix ticket is filed.

  A changed failure retries only while the change has fewer than #{@max_blocked_runs} blocked runs
  in a row (`:attempts`); past that it escalates like an unchanged one.

  `opts` carries `:outcome` (required), `:attempts` (the retries already spent), `:repo_key`, and
  the injectable `:store`, `:tracker`, `:fixer`, `:symphony_repo_key` and `:terminal_states`
  (default the configured ones).
  """
  @spec heal(Issue.t(), keyword()) :: action() | {:error, term()}
  def heal(%Issue{} = issue, opts) do
    outcome = Keyword.fetch!(opts, :outcome)
    repo_key = repo_key(issue, opts)
    attempts = Keyword.get(opts, :attempts, 0)

    if needs_person?(outcome) do
      access_pause(issue, repo_key, attempts, outcome)
    else
      reconcile(issue, repo_key, attempts, outcome, opts)
    end
  end

  def heal(_issue, _opts), do: {:error, :invalid_issue}

  @doc """
  The pause reason of a block on `component` only a person can clear: an `:environment` reason the Director
  may release, whose line names the component in plain words.
  """
  @spec environment_reason(String.t()) :: Pauses.reason_input()
  def environment_reason(component) when is_binary(component) do
    %{
      kind: :environment,
      waits_on: %{condition: @condition_prefix <> component},
      text: environment_text(component),
      releasable: true
    }
  end

  @doc "Whether a pause reason is a live self-heal environment reason (`environment_reason/1`)."
  @spec environment_reason?(Pauses.reason() | term()) :: boolean()
  def environment_reason?(%{kind: :environment, waits_on: %{condition: @condition_prefix <> _component}}), do: true
  def environment_reason?(_reason), do: false

  @doc """
  The ticket's environment was seen working (a QA pass or an epic review reached a verdict), or the
  Director unblocked it: every self-heal environment reason of its pause, live or backfilled from a
  self-heal access hold, is cleared by `by` (default Symphony). Any other reason stays. Best-effort:
  a ticket that can't be read clears nothing.
  """
  @spec healthy(String.t() | nil, String.t(), Pauses.set_by() | nil) :: :ok
  def healthy(repo_key, issue_id, by \\ nil) do
    if repo_key, do: Pauses.clear_reasons({:ticket, repo_key, issue_id}, &owned_environment_reason?/1, clear_opts(by))
    :ok
  end

  defp clear_opts(nil), do: []
  defp clear_opts(by), do: [by: by]

  defp owned_environment_reason?(%{kind: :environment, waits_on: %{condition: condition}} = reason),
    do: environment_reason?(reason) or condition =~ @backfilled_access

  defp owned_environment_reason?(_reason), do: false

  defp environment_text(@worker_host), do: "The QA machine is not reachable"
  defp environment_text(@dev_server), do: "The QA machine cannot start the project's dev server"
  defp environment_text(@playbook), do: "The QA environment has no playbook for this change"
  defp environment_text(@ci_prefix <> check), do: "The QA environment cannot run the #{String.slice(check, 0, 120)} check"
  defp environment_text(@grant_prefix <> grant), do: "The QA machine lacks the #{String.slice(grant, 0, 120)} grant"
  defp environment_text(@secrets_prefix <> secrets), do: "The QA run holds no value for the secrets #{secrets}"
  defp environment_text(_component), do: "The QA environment is not ready"

  defp reconcile(issue, repo_key, attempts, outcome, opts) do
    component = component(outcome)
    scope = scope(component, repo_key, opts)

    if is_nil(scope) do
      {:error, {:self_heal_scope_unknown, component}}
    else
      signature = signature(outcome)
      previous = previous(issue.id, opts)

      ctx = %{
        issue: issue,
        repo_key: repo_key,
        scope: scope,
        component: component,
        signature: signature,
        attempts: attempts,
        previous: previous,
        outcome: outcome,
        opts: opts
      }

      ctx = Map.put(ctx, :covering, covering_ticket(ctx))

      case {protection(component), ctx.covering, compare(previous_signature(previous, component, scope), signature)} do
        {check, _covering, _change} when is_binary(check) -> escalate(ctx, {:protection, check})
        {nil, %{}, _change} -> open(ctx)
        {nil, nil, :first} -> open(ctx)
        {nil, nil, :same} -> escalate(ctx, :unchanged)
        {nil, nil, change} -> revisit(ctx, change)
      end
    end
  end

  # A CI check that is itself a protection (`protected-paths-check`: only a person may allow the files it
  # guards to change) is never a fix ticket's goal: a ticket that asks an agent to make it pass
  # invites weakening the guard. Its name, so the lane asks a person instead; nil for any other.
  defp protection(@ci_prefix <> check), do: if(CiPoller.human_only_check?(%{name: check}), do: check)
  defp protection(_component), do: nil

  # No fix ticket for this component yet, or the run named an open ticket that covers the gap: wait
  # on the covering ticket, else reuse the open one another ticket already filed for the same
  # failure (one fix ticket per break, however many tickets hit it), else file it.
  defp open(ctx) do
    case fix_ticket(ctx) do
      {:ok, %{identifier: identifier}} ->
        record(ctx, %{
          component: ctx.component,
          scope: ctx.scope,
          signature: ctx.signature,
          fix_ticket: identifier,
          attempts: ctx.attempts
        })

        case fix_ticket_hold(ctx, identifier) do
          :ok -> :filed
          {:error, reason} -> {:error, {:self_heal_hold_failed, reason}}
        end

      {:error, reason} ->
        {:error, {:self_heal_fix_ticket_failed, reason}}
    end
  end

  # A repair landed and the block came back different: that is new information, so the flow earns
  # another attempt. The new failure is recorded — so the next identical one escalates — and
  # attached to the fix ticket the repair came from when the record still names one (the lift that
  # cleared that repair's reason dropped the pointer, keeping the signature that proves the change).
  # The attempts are bounded per change: once it has used them up, a changed failure escalates too.
  defp revisit(%{attempts: attempts} = ctx, _change) when attempts >= @max_blocked_runs do
    escalate(ctx, :out_of_attempts)
  end

  defp revisit(ctx, change) do
    record(ctx, %{
      component: ctx.component,
      scope: ctx.scope,
      signature: ctx.signature,
      fix_ticket: ctx.previous && ctx.previous.fix_ticket,
      attempts: ctx.attempts
    })

    attach(ctx.previous, ctx.issue, ctx.signature, ctx.outcome, ctx.opts)
    Logger.info("Self-heal for #{label(ctx.issue)}: the #{ctx.component} failure #{change}; retrying")

    :retry
  end

  # The same failure with no new information, or a head that used up its attempts: there is no next
  # step to try, so only here does the machine ask a person, with the decision structured. It goes
  # through the one writer (`SymphonyElixir.DecisionRequest`), which asks the Question that pauses
  # the ticket and posts the `## Decision needed:` comment next to it.
  defp escalate(ctx, stuck) do
    opts = [repo_key: ctx.repo_key] ++ Keyword.take(ctx.opts, [:tracker])

    case DecisionRequest.ask(ctx.issue, decision(ctx, stuck), opts) do
      :ok ->
        Logger.warning("Self-heal for #{label(ctx.issue)} is stuck on the #{ctx.component} block; Needs Decision set")
        :escalated

      {:error, {:decision_request_failed, reason}} ->
        {:error, {:self_heal_escalation_request_failed, reason}}

      {:error, {_hold_or_check, reason}} ->
        {:error, {:self_heal_escalation_failed, reason}}
    end
  end

  # The block needs a person to hand something over (a secret, an account, a device this host
  # lacks), so no fix ticket is filed: the ticket's pause waits on the broken component
  # (`SymphonyElixir.Pauses`, the one writer) until a person releases it.
  defp access_pause(issue, repo_key, attempts, outcome) do
    reason = environment_reason(component(outcome))

    case Pauses.set({:ticket, repo_key, issue.id}, reason, set_by: Dependencies.setter(:fix_ticket)) do
      {:ok, _pause} ->
        Logger.warning("QA for #{label(issue)} is blocked and needs a person: QA blocked after #{attempts} attempt(s): #{reason(outcome)}")
        :held

      {:error, reason} ->
        {:error, {:self_heal_hold_failed, reason}}
    end
  end

  defp fix_ticket(ctx) do
    case ctx.covering || find_open_fix_ticket(ctx) do
      %{identifier: identifier} = ticket ->
        attach(%{fix_ticket: identifier}, ctx.issue, ctx.signature, ctx.outcome, ctx.opts)
        {:ok, ticket}

      nil ->
        fix = %{
          scope: ctx.scope,
          issue: ctx.issue,
          repo_key: ctx.repo_key,
          component: ctx.component,
          # Filed under the ticket it unblocks, it runs through that ticket's slot
          # (`SymphonyElixir.Dispatch.Slots`), which the ticket keeps while it waits.
          parent_id: ctx.issue.id,
          title: fix_title(ctx.component),
          description: fix_description(ctx.issue, ctx.component, ctx.signature, ctx.outcome)
        }

        filed(fixer(ctx.opts).create(fix, ctx.opts), ctx)
    end
  end

  # A fix ticket the lane filed is the self-heal rule's action on the ticket (`SymphonyElixir.RuleActions`).
  defp filed({:ok, %{identifier: identifier}} = created, ctx) do
    RuleActions.record(ctx.repo_key, ctx.issue.id, "Self-heal", "filed_ticket", "Filed #{identifier} to fix #{ctx.component}", filed: identifier)
    created
  end

  defp filed(other, _ctx), do: other

  # The open ticket the blocked run named as already tracking the missing capability (`covered_by`,
  # say a ticket the acceptance gate filed for the same QA tools): the ticket waits on that one
  # instead of a new fix ticket for the same gap. A ticket that is terminal, unreadable, or the
  # affected ticket itself covers nothing, and the lane files or reuses its own fix ticket.
  defp covering_ticket(%{outcome: %{covered_by: identifier}} = ctx) when is_binary(identifier) do
    case TicketRecord.fetch(identifier, store: store(ctx.opts)) do
      {:ok, %Issue{id: id, state: state}} when id != ctx.issue.id ->
        if terminal?(state, ctx.opts), do: nil, else: %{identifier: identifier}

      _other ->
        Logger.info("Self-heal for #{label(ctx.issue)} cannot wait on #{identifier}: it is not an open ticket of its own")
        nil
    end
  end

  defp covering_ticket(_ctx), do: nil

  # The open fix ticket for this same failure, whichever affected ticket filed it. The fix tickets
  # are found through the tickets' own self-heal records, so no second index is kept. A record is
  # reused only when its failure (`signature/1`) is the new one and its fix ticket is still open:
  # a fix ticket for another failure of the same component, or one already terminal or unreadable,
  # would hold the ticket on a gap it does not track, so a new fix ticket is filed instead. A CI
  # check is the exception: it gets one fix ticket per check per repo, whatever error each ticket
  # hit, and each failure is attached to it.
  defp find_open_fix_ticket(ctx) do
    %{component: component, scope: scope} = ctx

    ctx.opts
    |> ticket_states()
    |> Enum.find_value(fn record ->
      case TicketState.self_heal(record) do
        %{component: ^component, scope: ^scope, fix_ticket: identifier} = previous when is_binary(identifier) ->
          same_break?(component, previous.signature, ctx.signature) && open_fix_ticket(identifier, ctx)

        _none ->
          nil
      end
    end)
  end

  defp same_break?(@ci_prefix <> _check, _signature, _new), do: true
  defp same_break?(_component, signature, new), do: signature == new

  defp open_fix_ticket(identifier, ctx) do
    case TicketRecord.fetch(identifier, store: store(ctx.opts)) do
      {:ok, %Issue{state: state}} ->
        if terminal?(state, ctx.opts), do: nil, else: %{identifier: identifier}

      _other ->
        Logger.info("Self-heal for #{label(ctx.issue)} cannot reuse fix ticket #{identifier}: it could not be read")
        nil
    end
  end

  defp ticket_states(opts) do
    case store(opts).list_all_ticket_states() do
      {:error, reason} ->
        Logger.warning("Self-heal could not read the ticket states to deduplicate a fix ticket: #{inspect(reason)}")
        []

      states when is_list(states) ->
        states
    end
  end

  defp record(ctx, attrs) do
    case store(ctx.opts).record_ticket_self_heal(ctx.repo_key, ctx.issue.id, attrs) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.warning("Self-heal could not record its bookkeeping for #{label(ctx.issue)}: #{inspect(reason)}")
    end
  end

  defp attach(%{fix_ticket: identifier}, issue, signature, outcome, opts) when is_binary(identifier) do
    case fixer(opts).attach(identifier, evidence(issue, signature, outcome), opts) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.warning("Self-heal could not attach the failure evidence to fix ticket #{identifier}: #{inspect(reason)}")
        :ok
    end
  end

  defp attach(_previous, _issue, _signature, _outcome, _opts), do: :ok

  # The ticket's pause waits on the fix ticket (`hold/3`), and `SymphonyElixir.Pauses.Dependencies`
  # lifts it once the fix is terminal.
  defp fix_ticket_hold(ctx, identifier) do
    with :ok <- hold(ctx.repo_key, ctx.issue, identifier) do
      Logger.warning("Self-heal holds #{label(ctx.issue)} on #{identifier} for its #{ctx.component} block: #{summary(ctx)}; the ticket is Blocked")
    end
  end

  @doc """
  Holds `issue` (of `repo_key`) on the ticket named `identifier`: its pause waits on that ticket
  (`SymphonyElixir.Pauses`, the one writer, with a `:fix_ticket` reason), and
  `SymphonyElixir.Pauses.Dependencies` lifts it once that ticket is terminal, or, for a fix merged
  into the repo the running Symphony was built from, once the running build includes it. The one
  hold every ticket Symphony files sets on the ticket it unblocks: the self-heal lane's fix tickets
  and the Conductor's blocking tickets (`file_ticket/3`).
  """
  @spec hold(String.t(), Issue.t(), String.t()) :: :ok | {:error, term()}
  def hold(repo_key, %Issue{id: issue_id}, identifier) when is_binary(identifier) do
    case Pauses.set({:ticket, repo_key, issue_id}, Pauses.ticket_reason(:fix_ticket, identifier), set_by: Dependencies.setter(:fix_ticket)) do
      {:ok, _pause} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Files a ticket for `issue` through the same filer and hold as a fix ticket, which creates it in
  Symphony's record (`SymphonyElixir.TicketCreation.file/2`). `ticket` names the `scope` (the repo key
  the ticket belongs to), the `title`, the `description`, the `relation` (`blocks` or `follow_up`)
  and, optionally, the open ticket that already covers it (`existing`, an identifier), the `labels`
  to set, the id of the ticket it is filed under as a sub-ticket (`parent_id`), the dependencies
  stored with its record (`depends_on`, `{issue_id, kind}` pairs: a sub-ticket to do after its parent
  waits on it this way, from the start), how its ask is recorded (`ask_opts`) and its
  `ticket.filed_from` (`filed_from`, `{payload, opts}`).

  With `existing`, nothing is created; otherwise the ticket is created in Todo, at `opts[:priority]`
  (default as a fix ticket's), in the scope repo's team and project, assigned as a fix ticket is
  (`SymphonyElixir.SelfHeal.Fixer`). Then `blocks` holds `issue` on it (`hold/3`, with no Linear
  blocker link); `follow_up` leaves `issue` as it is, and its Linear copy links the two as related
  (`SymphonyElixir.LinearCopy`). A hold that fails once the ticket exists is
  `{:error, {:hold_failed, reason}, filed}`: the ticket is handed back with the error, so the caller
  still records what it filed. `opts` takes `:repo_key` (`issue`'s repo), and the injectable `:fixer`
  and `:hold` (default `hold/3`).
  """
  @spec file_ticket(Issue.t(), map(), keyword()) ::
          {:ok, map()} | {:error, term()} | {:error, {:hold_failed, term()}, map()}
  def file_ticket(%Issue{} = issue, %{scope: scope, relation: relation} = ticket, opts) when relation in ["blocks", "follow_up"] do
    repo_key = repo_key(issue, opts)

    with {:ok, filed} <- filed_or_existing(issue, repo_key, ticket, opts) do
      case linked(relation, issue, repo_key, filed, opts) do
        :ok ->
          Logger.info("Filed #{filed.identifier} (#{relation}) in #{scope} for #{label(issue)}")
          {:ok, filed}

        {:error, reason} ->
          Logger.warning("Filed #{filed.identifier} (#{relation}) in #{scope} for #{label(issue)}, but could not hold it: #{inspect(reason)}")
          {:error, {:hold_failed, reason}, filed}
      end
    end
  end

  defp filed_or_existing(_issue, _repo_key, %{existing: identifier}, _opts) when is_binary(identifier), do: {:ok, %{identifier: identifier, existing: true}}

  defp filed_or_existing(issue, repo_key, ticket, opts) do
    attrs =
      Map.merge(
        %{scope: ticket.scope, issue: issue, repo_key: repo_key, title: ticket.title, description: ticket.description, team: :scope},
        Map.take(ticket, [:labels, :parent_id, :depends_on, :ask_opts, :filed_from])
      )

    case fixer(opts).create(attrs, opts) do
      {:ok, %{identifier: _identifier} = created} -> {:ok, Map.put(created, :existing, false)}
      {:error, reason} -> {:error, {:file_ticket_failed, reason}}
    end
  end

  defp linked("blocks", issue, repo_key, filed, opts) do
    Keyword.get(opts, :hold, &hold/3).(repo_key, issue, filed.identifier)
  end

  defp linked("follow_up", _issue, _repo_key, _filed, _opts), do: :ok

  # The block in words when the outcome gives them (`SymphonyElixir.SetupBlock`), else its signature.
  defp summary(%{outcome: %{summary: summary}}) when is_binary(summary) and summary != "", do: summary
  defp summary(ctx), do: ctx.signature

  defp previous(issue_id, opts) do
    issue_id
    |> get_ticket_state(opts)
    |> TicketState.self_heal()
  end

  defp get_ticket_state(issue_id, opts) do
    case store(opts).get_ticket_state(issue_id) do
      {:error, _reason} -> TicketState.normalize(nil)
      record -> record
    end
  end

  defp evidence(issue, signature, outcome) do
    """
    Symphony's self-heal lane recorded this from #{label(issue)}: the run is blocked by its environment.

    - Failure: `#{signature}`
    - Reason: #{reason(outcome)}
    #{pull_request_line(outcome)}#{findings(outcome)}
    """
  end

  defp pull_request_line(%{pr_url: pr_url} = outcome) when is_binary(pr_url) do
    "- Pull request: #{pr_url}" <> head_part(Map.get(outcome, :head_sha)) <> "\n"
  end

  defp pull_request_line(_outcome), do: ""

  defp head_part(head) when is_binary(head), do: " at `#{String.slice(head, 0, 7)}`"
  defp head_part(_head), do: ""

  defp pull_request(%{pr_url: pr_url}) when is_binary(pr_url), do: Request.pull_request(pr_url) || pr_url
  defp pull_request(_outcome), do: "the pull request"

  # A block whose fix belongs to another repo than the last one's is a new break: the repair that
  # landed was made where it could not reach this one (a QA run that finds the project's own server
  # missing after a fix to Symphony's QA setup, say), so the new owner gets its own fix ticket.
  # A CI check's failure is compared only with the same check's: a backstop on another check is a
  # new break, filed on its own rather than read as progress on the first.
  defp previous_signature(%{scope: previous}, _component, scope) when is_binary(previous) and previous != scope, do: nil
  defp previous_signature(%{component: component, signature: signature}, component, _scope), do: signature
  defp previous_signature(%{component: @ci_prefix <> _check}, _component, _scope), do: nil
  defp previous_signature(%{signature: _signature}, @ci_prefix <> _check, _scope), do: nil
  defp previous_signature(%{signature: signature}, _component, _scope), do: signature
  defp previous_signature(nil, _component, _scope), do: nil

  defp fix_title(@ci_prefix <> check), do: "Self-heal: CI keeps failing the #{check} check"
  defp fix_title(component), do: "Self-heal: repair the #{component} block"

  defp fix_description(issue, @ci_prefix <> check, signature, outcome) do
    """
    #{evidence(issue, signature, outcome)}
    CI Fix runs could not make the `#{check}` check pass on #{pull_request(outcome)}. The failure may be that pull request's own rather than this repo's CI: compare it with the check on the base branch and on other pull requests before changing the workflow. Fix the check, or the code it tests, in this repo, and every ticket blocked on this one resumes on its own when this ticket goes terminal — no person has to move anything.
    """
  end

  defp fix_description(issue, @dev_server, signature, %{needs_dev_server: true} = outcome) do
    """
    #{evidence(issue, signature, outcome)}
    QA had no running copy of this project's own server: the steps above need it, Symphony started no dev server for the pass, and the QA agent may not stand in for the system under test. That is this repo's own run setup, so the fix belongs here. In this repo's `WORKFLOW.md`, set `verification.enabled: true` and `verification.dev_server` (`build_cmd`, `start_cmd`, `health_check_url`), start any database the server needs from `start_cmd` on a unix socket in the dev server's temp folder, seed the data those steps look at, and set `verification.dev_server.runs` to when it runs (`symphony_host` for a pass on the Symphony host, `every_qa_pass` beside the Mac app on the QA host). Symphony then starts that server outside the QA agent's sandbox for each pass, and every ticket blocked on this one resumes on its own when this ticket goes terminal — no person has to move anything.
    """
  end

  defp fix_description(issue, component, signature, outcome) do
    """
    #{evidence(issue, signature, outcome)}
    This is the #{component} component, so the fix belongs to the repo that owns it. Repair it, and every ticket blocked on this one resumes on its own when this ticket goes terminal — no person has to move anything.
    """
  end

  defp findings(%{findings: findings}) when is_list(findings) do
    case Enum.filter(findings, &is_binary/1) do
      [] -> ""
      lines -> "- Findings:\n" <> Enum.map_join(lines, "\n", &"  - #{&1}") <> "\n"
    end
  end

  defp findings(_outcome), do: ""

  # The component and the failure's signature come from the machine's names and logs, so their code
  # is said in plain words: `qa_environment` reads `qa environment`, `ci:specs` `ci specs`, a file
  # `a file` (`PlainWords.scrub/1`).
  defp plain(text), do: text |> to_string() |> String.replace("_", " ") |> PlainWords.scrub()

  defp plain_component(component), do: component |> String.replace(":", " ") |> plain()

  defp decision(ctx, {:protection, check} = stuck) do
    %{
      title: "Self-heal stopped at the #{plain(check)} guard",
      question: question(ctx, stuck),
      why: why(stuck),
      if_unanswered: "#{label(ctx.issue)} stays where it is and nothing runs on it.",
      recommendation_reason: "The guard is doing its job: it stays red until a person allows the protected files to change.",
      options: [
        %{
          label: "Leave the #{plain(check)} guard as it is",
          effect: "#{label(ctx.issue)} resumes in its phase, and its merge asks you about the protected files it changes",
          recommended: true
        },
        %{
          label: "Drop the change to the protected files",
          effect: "#{label(ctx.issue)} goes back to Rework to take its change to the protected files out"
        }
      ],
      asked_at: DateTime.utc_now()
    }
  end

  defp decision(ctx, stuck) do
    %{
      title: "Self-heal is stuck on the #{plain_component(ctx.component)} block",
      question: question(ctx, stuck),
      why: why(stuck),
      if_unanswered: "#{label(ctx.issue)} stays where it is and nothing runs on it.",
      recommendation_reason: "The machine has no next step left to try, so a person looking at the failure is the quickest way forward.",
      options: [
        %{
          label: "Investigate the #{plain_component(ctx.component)} by hand",
          effect: "the block is cleared by hand and the ticket resumes in its phase",
          recommended: true
        },
        %{
          label: "Drop the check this block comes from",
          effect: "the check is removed from the flow and the ticket goes on without it"
        }
      ],
      asked_at: DateTime.utc_now()
    }
  end

  defp question(ctx, {:protection, check}) do
    "CI keeps failing the #{plain(check)} check on #{label(ctx.issue)}'s pull request, and that check guards files only a person may allow to change. " <>
      "How should it be handled?"
  end

  defp question(ctx, :unchanged) do
    "The #{plain_component(ctx.component)} block on #{label(ctx.issue)} came back unchanged after #{ctx.attempts} " <>
      "attempt(s) and its fix ticket landed: #{plain(ctx.signature)}. How should it be handled?"
  end

  defp question(ctx, :out_of_attempts) do
    "The #{plain_component(ctx.component)} block on #{label(ctx.issue)} kept coming back over #{ctx.attempts} blocked runs " <>
      "of the same change: #{plain(ctx.signature)}. How should it be handled?"
  end

  defp why({:protection, _check}),
    do: "Self-heal files no fix ticket for a guard: the ticket would ask an agent to make the guard pass, which could weaken it."

  defp why(:unchanged),
    do: "Self-heal retries a changed failure on its own, but this one carries no new information, so there is no next step for the machine to try."

  defp why(:out_of_attempts),
    do: "Self-heal retries a changed failure on its own, but only #{@max_blocked_runs} times for one change, so the machine stops retrying it."

  defp cause(outcome) do
    Map.get(outcome, :cause) || Map.get(outcome, :reason)
  end

  defp component_for({:ci_check_failed, check}) when is_binary(check), do: @ci_prefix <> check
  defp component_for({:ci_check_failed, check, _error}) when is_binary(check), do: @ci_prefix <> check
  defp component_for({:qa_dev_server_failed, cause}), do: component_for(cause)
  defp component_for({:qa_dev_server_failed, cause, _log}), do: component_for(cause)
  defp component_for({:verification_failed, cause}), do: component_for(cause)
  defp component_for({:dev_server_exit, _status}), do: @dev_server
  defp component_for({:dev_server_build_failed, _status}), do: @dev_server
  defp component_for({:dev_server_port_busy, _port, _pid, _ticket}), do: @dev_server
  defp component_for({:dev_server_not_on_socket, _socket}), do: @dev_server
  defp component_for({:dev_server_not_configured}), do: @dev_server
  defp component_for(:health_timeout), do: @dev_server
  defp component_for({:remote_worker_unsupported, _host}), do: @worker_host
  # Symphony refused the QA host or could not reach it (`qa_worker_unsafe`, `qa_worker_unreachable`).
  defp component_for({:qa_worker, _code}), do: @worker_host
  # The QA host lacks a tool the playbook needs: Symphony's provisioning script installs it.
  defp component_for({:qa_host_missing_tool, _names}), do: @worker_host
  defp component_for({:qa_host_tool_check_failed, _reason}), do: @worker_host
  defp component_for({:qa_host_desktop_busy, _reason}), do: @worker_host
  # What a QA run's host could not give the pass (`SymphonyElixir.RemoteRuns.HostFaults`): the
  # project's app is its own to fix; the adapter, the services and the host are Symphony's.
  defp component_for({:qa_host_app_failed, _product, _detail}), do: @dev_server
  defp component_for({:qa_host_fault, _kind, _product, _detail}), do: @default_component
  # Only a person gives a grant or a secret: the pause line names what it waits for.
  defp component_for({:qa_host_grant, grant, _product, _detail}), do: @grant_prefix <> grant
  defp component_for({:qa_host_secrets, secrets, _product}), do: @secrets_prefix <> (secrets |> Enum.join(", ") |> String.slice(0, 200))
  defp component_for(reason) when is_binary(reason), do: binary_component(reason)
  defp component_for(_cause), do: @default_component

  defp binary_component(reason) do
    cond do
      String.contains?(reason, "no QA playbook") -> @playbook
      String.contains?(reason, "remote worker") -> @worker_host
      true -> @default_component
    end
  end

  # The steps the run could not take and the ticket it named as covering the gap: the parts of a
  # blocked verdict that stay the same when the run words its reason differently. `nil` when the
  # outcome has neither.
  defp stable_signature(outcome) do
    steps =
      for %{status: "blocked", name: name} when is_binary(name) <- List.wrap(Map.get(outcome, :steps)),
          step = normalize(name),
          step != "",
          uniq: true,
          do: step

    parts =
      [
        steps != [] && "blocked steps: " <> (steps |> Enum.sort() |> Enum.join(", ")),
        is_binary(Map.get(outcome, :covered_by)) && "covered by: " <> Map.get(outcome, :covered_by)
      ]
      |> Enum.filter(&is_binary/1)

    if parts != [], do: Enum.join(parts, "; ")
  end

  defp signature_for(cause) when is_binary(cause), do: normalize(cause)
  # A failed CI check is its name and the first line of its error, as the PR watcher's streak reads it.
  defp signature_for({:ci_check_failed, check, error}) when is_binary(check) and is_binary(error), do: normalize("#{check}: #{error}")
  # A QA-host dev server's log changes from run to run; the failure is its cause. A busy port is the
  # port: the pid holding it changes too.
  defp signature_for({:qa_dev_server_failed, {:dev_server_port_busy, port, _pid, _ticket}, _log}),
    do: signature_for({:qa_dev_server_failed, {:dev_server_port_busy, port}})

  defp signature_for({:qa_dev_server_failed, cause, _log}), do: signature_for({:qa_dev_server_failed, cause})
  # A host app's failure is its words up to the log they end with (`Api: build `make` exited with
  # status 2: <log>`), which changes from run to run.
  defp signature_for({:qa_host_app_failed, _product, detail}) when is_binary(detail),
    do: detail |> String.split(": ", parts: 3) |> Enum.take(2) |> Enum.join(": ") |> normalize()

  defp signature_for(nil), do: ""
  defp signature_for(cause), do: cause |> inspect() |> normalize()

  defp normalize(value) when is_binary(value), do: value |> String.trim() |> String.replace(~r/\s+/, " ")

  defp terminal?(state, opts) when is_binary(state) do
    normalized = normalize_state(state)
    opts |> terminal_states() |> Enum.any?(&(normalize_state(&1) == normalized))
  end

  defp terminal?(_state, _opts), do: false

  defp terminal_states(opts), do: Keyword.get_lazy(opts, :terminal_states, fn -> Config.settings!().tracker.terminal_states end)

  defp normalize_state(state), do: state |> String.trim() |> String.downcase()

  defp needs_person?(%{needs_person: true}), do: true
  defp needs_person?(_outcome), do: false

  # What blocked the run: its own reason first. Its findings are defects in the change, listed apart
  # in the evidence, and stand in only when the run gave no reason.
  defp reason(%{reason: reason}) when is_binary(reason) and reason != "", do: reason
  defp reason(%{findings: [first | _]}) when is_binary(first), do: first
  defp reason(_outcome), do: "the run could not verify the change"

  defp label(%Issue{identifier: identifier}) when is_binary(identifier), do: identifier
  defp label(%Issue{id: id}), do: inspect(id)

  defp repo_key(%Issue{repo_key: repo_key}, opts), do: Keyword.get(opts, :repo_key) || repo_key

  defp symphony_repo_key(opts) do
    case Keyword.fetch(opts, :symphony_repo_key) do
      {:ok, repo_key} -> repo_key
      :error -> Config.repo_key_or_nil()
    end
  end

  defp store(opts), do: Keyword.get(opts, :store, RunStore)

  defp fixer(opts), do: Keyword.get(opts, :fixer, SymphonyElixir.SelfHeal.Fixer)
end
