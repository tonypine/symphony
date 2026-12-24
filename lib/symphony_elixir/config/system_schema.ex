defmodule SymphonyElixir.Config.SystemSchema do
  @moduledoc false

  use Ecto.Schema

  import Ecto.Changeset

  require Logger

  alias SymphonyElixir.Config.DeprecatedGateSettings
  alias SymphonyElixir.Config.Runs
  alias SymphonyElixir.Config.Schema
  alias SymphonyElixir.ManagedClone
  alias SymphonyElixir.RepoPrefix
  alias SymphonyElixir.Workflow
  alias SymphonyElixir.Workspace

  # `defaults_to_struct: true` bakes each embed's struct into this schema at
  # compile time, but Ecto only records a runtime reference to the embed. The
  # requires make Mix recompile this module when an embed's defaults change,
  # instead of keeping the old default after an incremental build.
  require Schema.Execution
  require Schema.AutoReview
  require Schema.Ci
  require Schema.Conductor
  require Schema.Dependencies
  require Schema.Dispatch
  require Schema.GitHub
  require Schema.HumanActions
  require Schema.Ledger
  require Schema.Learnings
  require Schema.Linear
  require Schema.Notifications
  require Schema.Observability
  require Schema.Phases
  require Schema.Poller
  require Schema.Polling
  require Schema.PrReview
  require Schema.QualityGate
  require Schema.Reports
  require Schema.ReviewAgent
  require Schema.Server
  require Schema.Tickets
  require Schema.Tracker
  require Schema.Verification
  require Schema.Watchdog
  require Schema.Worker
  require Schema.Workspace

  @primary_key false
  @deprecations_key {__MODULE__, :deprecation_warnings}
  # What replaced the retired keys (`drop_retired_key/4`): `dispatch.source` and those of the retired
  # legacy state machine.
  @retired_dispatch_source "the PR and CI pollers read Symphony's ticket records only, so there is no source to choose"
  @retired_state_machine "there is one ticket state machine (`docs/design/state-machine.md`), so no repository picks a version"
  @retired_human_review_state "the Human Review state (`tracker.human_review_state`) is retired; a decision request pauses " <>
                                "the ticket on a Needs Decision hold"
  @allowed_keys ~w(
    auto_review code_review conductor dashboard dependency_audit dispatch execution github human_actions issue_gate issues ledger linear
    notifications phases poller pull_requests reports
    repositories runs tickets verification watchdog workers workspaces
  )

  # `repositories[].acceptance_gate` sets the kill switch, the numbers and extra escalation
  # rules; the gate agent's runtime, model and concurrency stay global.
  @acceptance_gate_keys ~w(mode runtime command model effort max_turns timeout_ms max_concurrent escalate)
  @repo_acceptance_gate_keys ~w(mode max_turns timeout_ms escalate)
  @repo_acceptance_gate_escalate_keys ~w(labels ticket_patterns ticket_patterns_builtin paths diff_patterns dependencies max_changed_lines busy_files inconclusive_limit)
  # What a risk rule's match does (`on_match`) and what the size rule counts (`size_counts`) are set
  # for every repository at once, in the global block.
  @acceptance_gate_escalate_keys @repo_acceptance_gate_escalate_keys ++ ~w(size_counts on_match)
  @acceptance_gate_busy_files_keys ~w(top window_days max_lines)
  @acceptance_gate_on_match_keys ~w(paths diff_patterns dependencies max_changed_lines busy_files)

  # The deprecated acceptance-gate `mode` → the `manual_review` setting, per the design's review-modes
  # table. The three modes a `symphony.yml` may carry today, and the design's names for them.
  @gate_mode_manual_review %{
    "off" => "off",
    "shadow" => "on",
    "enforce" => "off",
    "decide" => "off",
    "advise" => "on",
    "watch" => "off"
  }

  # The keys each section of symphony.yml accepts, by dotted path; `repositories[]` is an item of
  # the `repositories` list. A key that is itself a path here is a nested section. The parser
  # rejects any other key, and `operator_key_paths/0` lists the leaves.
  # `phases.qa` also says whether a QA pass walks a step list (`stepped`) and holds each QA playbook's
  # list (`playbooks`, a free-form map of playbook kinds, one setting).
  @phase_sections Map.new(Schema.Phases.kinds(), &{"phases." <> &1, if(&1 == "qa", do: ~w(steps stepped playbooks), else: ~w(steps))})
  @operator_sections %{
    "issues" => ~w(provider poll_interval_ms linear memory states),
    "issues.memory" => ~w(issues_file),
    "issues.linear" => ~w(endpoint api_key assignee scope),
    "issues.linear.scope" => ~w(project_slug team labels),
    # `human_review` is retired: it still loads, with a deprecation warning, and is dropped
    # (`drop_retired_key/4`).
    "issues.states" => ~w(terminal waiting_on_sub_issues human_review code_review qa epic_review ci_fix),
    "tickets" => ~w(priorities),
    "repositories[]" => ~w(key prefix workflow workflow_source base_branch route workspace default runs acceptance_gate manual_review internet_access browser_downloads),
    "repositories[].route" => ~w(team projects labels assignee),
    "repositories[].workspace" => ~w(strategy repo fetch_before_dispatch source),
    "repositories[].acceptance_gate" => @repo_acceptance_gate_keys,
    "repositories[].acceptance_gate.escalate" => @repo_acceptance_gate_escalate_keys,
    "repositories[].acceptance_gate.escalate.busy_files" => @acceptance_gate_busy_files_keys,
    "workspaces" => ~w(root clones_root strategy repo fetch_before_dispatch git_network_timeout_ms cleanup attachments),
    "workspaces.cleanup" => ~w(enabled max_age_days interval_ms min_free_bytes orphan_action trash_dir),
    "workspaces.attachments" => ~w(allowed_hosts public_upload_extensions),
    # `harnesses` is a map of harness to its `command` and `small_model`, one setting.
    # `providers` holds a section per provider; only a provider whose usage Symphony reads takes one
    # (`SymphonyElixir.Providers.usage_readable/0`), and its `reserve` is where new runs stop.
    # Anthropic's also takes `base_url`, the endpoint claude reaches it at (`ANTHROPIC_BASE_URL`).
    "execution" => ~w(harnesses concurrency limits timeouts prompts permissions mcp usage_limit providers),
    "execution.concurrency" => ~w(max_total),
    "execution.limits" => ~w(max_turns retry_backoff_max_ms tokens_per_issue tokens_per_day max_consecutive_identical_tool_failures),
    "execution.timeouts" => ~w(turn_ms read_ms stall_ms command_ms mcp_tool_ms),
    "execution.prompts" => ~w(include_project_guides project_guide_files codex_stdio_soft_limit_bytes),
    "execution.permissions" => ~w(approval_policy filesystem network outer_sandbox),
    "execution.permissions.filesystem" => ~w(sandbox turn_policy allow_read_paths allow_write_paths),
    "execution.permissions.network" => ~w(mode allowed_domains denied_domains),
    "execution.permissions.outer_sandbox" => ~w(kind command enable_weaker_network_isolation),
    "execution.mcp" => ~w(inherit allowed_servers servers),
    "execution.usage_limit" => ~w(auto_pause resume_margin_seconds unknown_reset_retry_seconds sign_in_ask_after_seconds),
    "execution.providers" => ~w(anthropic opencode-go),
    "execution.providers.anthropic" => ~w(reserve base_url),
    "execution.providers.opencode-go" => ~w(reserve),
    "workers" => ~w(ssh_hosts max_concurrent_agents_per_host),
    "code_review" => ~w(enabled),
    "auto_review" => ~w(enabled state max_turns timeout_ms max_concurrent max_fix_attempts run_on skip_globs playbooks acceptance_gate),
    "auto_review.acceptance_gate" => @acceptance_gate_keys,
    "auto_review.acceptance_gate.escalate" => @acceptance_gate_escalate_keys,
    "auto_review.acceptance_gate.escalate.busy_files" => @acceptance_gate_busy_files_keys,
    "auto_review.acceptance_gate.escalate.on_match" => @acceptance_gate_on_match_keys,
    "pull_requests" => ~w(enabled poll_interval_ms auto_merge review_comments checks learnings),
    "pull_requests.review_comments" => ~w(rework_delay_minutes stale_after_days ignored_reviewers reply_after_addressing request_review_after_push),
    "pull_requests.checks" => ~w(enabled log_excerpt_lines retry_failed_once max_fix_attempts escalate_to_state landing_wait_timeout_ms),
    "pull_requests.learnings" => ~w(enabled provider model max_total_per_repo max_per_run),
    "poller" => ~w(backoff_base_ms max_backoff_ms degraded_threshold),
    "issue_gate" => ~w(enabled provider model pass_threshold clarification_floor max_clarification_rounds on_error),
    "dependency_audit" => ~w(allow_registries allow_git_sources allow_path_sources),
    "human_actions" => ~w(enabled interval_ms min_update_interval_ms),
    "ledger" => ~w(artifact_max_bytes prompt_brief_enabled prompt_brief_max_tokens),
    "reports" => ~w(model cadence triggers),
    "reports.triggers" => ~w(ticket_shipped epic_closed ci_fix_loop self_heal_filed release_installed paused_by_rule),
    "dispatch" => ~w(shadow_window),
    "conductor" => ~w(enabled junctions timeout_ms grooming_timeout_ms final_check_rounds file_tickets max_filed_tickets watch),
    "conductor.watch" => ~w(enabled run_minutes run_tokens min_interval_minutes max_turns_per_run allow_stop),
    # A run kind's step list (`Schema.Phases`); each kind holds one setting, its `steps` list.
    "phases" => Schema.Phases.kinds(),
    "dashboard" => ~w(enabled host port refresh_ms render_interval_ms snapshot_publish_ms transcript_buffer_size)
  }
  @operator_sections Map.merge(@operator_sections, @phase_sections)

  # The sections passed to their `Config.Schema` embed as they are: their keys are its fields.
  @schema_sections %{
    "github" => Schema.GitHub,
    "linear" => Schema.Linear,
    "notifications" => Schema.Notifications,
    "verification" => Schema.Verification,
    "watchdog" => Schema.Watchdog
  }

  # A removed key and what to do instead: a top-level key, or a dotted path to one in a section.
  @removed_keys %{
    "ci" => "use `pull_requests.checks`",
    "dependencies" => "use `dependency_audit`",
    "dispatch.max_concurrent" => "remove it; use `execution.concurrency.max_total`",
    "execution.concurrency.force_label" => "remove it: a ticket with that label is dispatched like any other",
    "execution.concurrency.forced_max" => "remove it: Symphony no longer forces tickets ahead of the queue",
    "execution.concurrency.forced_stale_after_hours" => "remove it: Symphony no longer forces tickets ahead of the queue",
    "execution.usage_limit.headroom_utilization" => "use `execution.providers.anthropic.reserve`",
    "learnings" => "use `pull_requests.learnings`",
    "ledger.artifact_retention_days" => "remove it: Symphony now keeps every screenshot and run transcript",
    "observability" => "use `dashboard`",
    "polling" => "use `issues.poll_interval_ms`",
    "pr_review" => "use `pull_requests.review_comments`",
    "quality_gate" => "use `issue_gate`",
    "repos" => "use `repositories`",
    "review_agent" => "use `code_review`",
    "self_review" => "use `code_review`",
    "server" => "use `dashboard`",
    "token_budget" => "remove it; use `execution.limits.tokens_per_issue` and `execution.limits.tokens_per_day`",
    "tracker" => "use `issues`",
    "worker" => "use `workers`",
    "workspace" => "use `workspaces`"
  }

  @operator_error_paths %{
    "ci" => "pull_requests.checks",
    "dependencies" => "dependency_audit",
    "learnings" => "pull_requests.learnings",
    "observability" => "dashboard",
    "polling" => "issues",
    "pr_review" => "pull_requests",
    "quality_gate" => "issue_gate",
    "review_agent" => "code_review",
    "server" => "dashboard",
    "tracker" => "issues",
    "worker" => "workers",
    "workspace" => "workspaces",
    "execution.max_concurrent_agents" => "execution.concurrency.max_total",
    "execution.max_consecutive_identical_tool_failures" => "execution.limits.max_consecutive_identical_tool_failures",
    "execution.max_retry_backoff_ms" => "execution.limits.retry_backoff_max_ms",
    "execution.max_tokens_per_day" => "execution.limits.tokens_per_day",
    "execution.max_tokens_per_issue" => "execution.limits.tokens_per_issue",
    "execution.max_turns" => "execution.limits.max_turns",
    "execution.network_access" => "execution.permissions.network",
    "execution.network_access.allowed_domains" => "execution.permissions.network.allowed_domains",
    "execution.network_access.denied_domains" => "execution.permissions.network.denied_domains",
    "execution.network_access.mode" => "execution.permissions.network.mode",
    "execution.approval_policy" => "execution.permissions.approval_policy",
    "execution.project_guide_files" => "execution.prompts.project_guide_files",
    "execution.include_project_guides" => "execution.prompts.include_project_guides",
    "execution.read_timeout_ms" => "execution.timeouts.read_ms",
    "execution.sandbox_runtime" => "execution.permissions.outer_sandbox",
    "execution.sandbox_runtime.command" => "execution.permissions.outer_sandbox.command",
    "execution.sandbox_runtime.enable_weaker_network_isolation" => "execution.permissions.outer_sandbox.enable_weaker_network_isolation",
    "execution.sandbox_runtime.kind" => "execution.permissions.outer_sandbox.kind",
    "execution.stall_timeout_ms" => "execution.timeouts.stall_ms",
    "execution.thread_sandbox" => "execution.permissions.filesystem.sandbox",
    "execution.turn_sandbox_policy" => "execution.permissions.filesystem.turn_policy",
    "execution.turn_timeout_ms" => "execution.timeouts.turn_ms",
    "execution.command_timeout_ms" => "execution.timeouts.command_ms",
    "execution.mcp_tool_timeout_ms" => "execution.timeouts.mcp_tool_ms",
    "auto_review.kind" => "auto_review.runtime",
    "auto_review.acceptance_gate.kind" => "auto_review.acceptance_gate.runtime",
    "ci.enabled" => "pull_requests.checks.enabled",
    "ci.escalation_state" => "pull_requests.checks.escalate_to_state",
    "ci.flaky_retry" => "pull_requests.checks.retry_failed_once",
    "ci.log_excerpt_lines" => "pull_requests.checks.log_excerpt_lines",
    "ci.max_retries" => "pull_requests.checks.max_fix_attempts",
    "ci.merging_wait_timeout_ms" => "pull_requests.checks.landing_wait_timeout_ms",
    "ci.poll_interval_ms" => "pull_requests.poll_interval_ms",
    "dependencies.allow_git_sources" => "dependency_audit.allow_git_sources",
    "dependencies.allow_path_sources" => "dependency_audit.allow_path_sources",
    "dependencies.allow_registries" => "dependency_audit.allow_registries",
    "learnings.enabled" => "pull_requests.learnings.enabled",
    "learnings.max_per_run" => "pull_requests.learnings.max_per_run",
    "learnings.max_total_per_repo" => "pull_requests.learnings.max_total_per_repo",
    "learnings.model" => "pull_requests.learnings.model",
    "learnings.provider" => "pull_requests.learnings.provider",
    "observability.dashboard_enabled" => "dashboard.enabled",
    "observability.refresh_ms" => "dashboard.refresh_ms",
    "observability.render_interval_ms" => "dashboard.render_interval_ms",
    "observability.snapshot_publish_ms" => "dashboard.snapshot_publish_ms",
    "observability.transcript_buffer_size" => "dashboard.transcript_buffer_size",
    "polling.interval_ms" => "issues.poll_interval_ms",
    "pr_review.auto_merge" => "pull_requests.auto_merge",
    "pr_review.auto_reply" => "pull_requests.review_comments.reply_after_addressing",
    "pr_review.auto_request_review" => "pull_requests.review_comments.request_review_after_push",
    "pr_review.cooldown_minutes" => "pull_requests.review_comments.rework_delay_minutes",
    "pr_review.ignored_users" => "pull_requests.review_comments.ignored_reviewers",
    "pr_review.mode" => "pull_requests.enabled",
    "pr_review.poll_interval_ms" => "pull_requests.poll_interval_ms",
    "pr_review.stale_days" => "pull_requests.review_comments.stale_after_days",
    "quality_gate.clarification_floor" => "issue_gate.clarification_floor",
    "quality_gate.enabled" => "issue_gate.enabled",
    "quality_gate.max_clarification_rounds" => "issue_gate.max_clarification_rounds",
    "quality_gate.min_score" => "issue_gate.pass_threshold",
    "quality_gate.model" => "issue_gate.model",
    "quality_gate.on_error" => "issue_gate.on_error",
    "quality_gate.pass_threshold" => "issue_gate.pass_threshold",
    "quality_gate.provider" => "issue_gate.provider",
    "repos" => "repositories",
    "repos.assignee" => "repositories.route.assignee",
    "repos.base_branch" => "repositories.base_branch",
    "repos.default" => "repositories.default",
    "repos.labels" => "repositories.route.labels",
    "repos.name" => "repositories.key",
    "repos.projects" => "repositories.route.projects",
    "repos.team" => "repositories.route.team",
    "repos.workflow" => "repositories.workflow",
    "repos.workspace" => "repositories.workspace",
    "repos.workspace.fetch_before_dispatch" => "repositories.workspace.fetch_before_dispatch",
    "repos.workspace.repo" => "repositories.workspace.repo",
    "repos.workspace.strategy" => "repositories.workspace.strategy",
    "review_agent.enabled" => "code_review.enabled",
    "server.host" => "dashboard.host",
    "server.port" => "dashboard.port",
    "tracker.api_key" => "issues.linear.api_key",
    "tracker.assignee" => "issues.linear.assignee",
    "tracker.endpoint" => "issues.linear.endpoint",
    "tracker.kind" => "issues.provider",
    "tracker.labels" => "issues.linear.scope.labels",
    "tracker.project_slug" => "issues.linear.scope.project_slug",
    "tracker.team" => "issues.linear.scope.team",
    "tracker.terminal_states" => "issues.states.terminal",
    "watchdog.no_progress_threshold_ms" => "watchdog.no_progress_threshold_ms",
    "watchdog.tick_interval_ms" => "watchdog.tick_interval_ms",
    "worker.max_concurrent_agents_per_host" => "workers.max_concurrent_agents_per_host",
    "worker.ssh_hosts" => "workers.ssh_hosts",
    "workspace.attachments" => "workspaces.attachments",
    "workspace.attachments.allowed_hosts" => "workspaces.attachments.allowed_hosts",
    "workspace.attachments.public_upload_extensions" => "workspaces.attachments.public_upload_extensions",
    "workspace.fetch_before_dispatch" => "workspaces.fetch_before_dispatch",
    "workspace.git_network_timeout_ms" => "workspaces.git_network_timeout_ms",
    "workspace.lifecycle" => "workspaces.cleanup",
    "workspace.lifecycle.age_gc_enabled" => "workspaces.cleanup.enabled",
    "workspace.lifecycle.gc_interval_ms" => "workspaces.cleanup.interval_ms",
    "workspace.lifecycle.max_age_days" => "workspaces.cleanup.max_age_days",
    "workspace.lifecycle.min_free_bytes" => "workspaces.cleanup.min_free_bytes",
    "workspace.lifecycle.orphan_action" => "workspaces.cleanup.orphan_action",
    "workspace.lifecycle.trash_dir" => "workspaces.cleanup.trash_dir",
    "workspace.repo" => "workspaces.repo",
    "workspace.root" => "workspaces.root",
    "workspace.sandbox" => "execution.permissions.filesystem",
    "workspace.sandbox.allow_read_paths" => "execution.permissions.filesystem.allow_read_paths",
    "workspace.sandbox.allow_write_paths" => "execution.permissions.filesystem.allow_write_paths",
    "workspace.strategy" => "workspaces.strategy"
  }

  @operator_error_message_rewrites [
    {"quality_gate.", "issue_gate."},
    {"quality_gate", "issue_gate"},
    {"review_agent.", "code_review."},
    {"review_agent", "code_review"},
    {"learnings.", "pull_requests.learnings."},
    {"pr_review.", "pull_requests."},
    {"ci.", "pull_requests.checks."},
    {"tracker.", "issues."},
    {"polling.", "issues."},
    {"worker.", "workers."},
    {"workspace.", "workspaces."}
  ]

  defmodule Repo do
    @moduledoc false

    use Ecto.Schema

    import Ecto.Changeset

    @primary_key false
    @fields [
      :name,
      :path,
      :workflow,
      :workflow_source,
      :base_branch,
      :team,
      :labels,
      :projects,
      :assignee,
      :default,
      :runs,
      :acceptance_gate,
      :manual_review,
      :internet_access,
      :browser_downloads,
      :prefix
    ]

    defmodule Workspace do
      @moduledoc false

      use Ecto.Schema

      import Ecto.Changeset

      @primary_key false

      embedded_schema do
        field(:strategy, :string)
        field(:repo, :string)
        field(:fetch_before_dispatch, :boolean)
        # `owner/repo` from `workspace.source`: Symphony clones the repo itself.
        field(:github, :string)
      end

      @type t :: %__MODULE__{}

      @spec changeset(t(), map()) :: Ecto.Changeset.t()
      def changeset(schema, attrs) do
        schema
        |> cast(attrs, [:strategy, :repo, :fetch_before_dispatch, :github], empty_values: [])
        |> validate_inclusion(:strategy, ["clone", "worktree"])
      end
    end

    embedded_schema do
      field(:name, :string)
      field(:path, :string)
      field(:workflow, :string, default: "WORKFLOW.md")
      field(:workflow_source, :string, default: "ref")
      field(:base_branch, :string)
      field(:team, :string)
      field(:labels, {:array, :string}, default: [])
      field(:projects, {:array, :string}, default: [])
      field(:assignee, :string)
      field(:default, :boolean, default: false)
      # The repository's `runs:` block (`SymphonyElixir.Config.Runs`).
      field(:runs, :map)
      # The raw `acceptance_gate` override until `SystemSchema.parse/1` replaces it with the
      # repository's effective `auto_review.acceptance_gate` block, as a string-keyed map.
      field(:acceptance_gate, :map)
      # The repo's manual review setting: `on` or `off`. Absent (nil) means "off", the default, unless
      # the deprecated acceptance-gate mode sets it (`manual_review_for_gate_mode/1`).
      field(:manual_review, :string)
      # What the sandboxes of the repo's remote runs reach through the host agent's egress proxy:
      # `strict`, only the run's egress allow list, or `open`, any host
      # (`SymphonyElixir.Config.internet_access/1`).
      field(:internet_access, :string, default: "strict")
      # Whether the repo's coding runs download the browsers its Playwright versions need: `on` or `off`
      # (`SymphonyElixir.Config.browser_downloads?/1`).
      field(:browser_downloads, :string, default: "on")
      # The repo's identifier prefix (`SymphonyElixir.RepoPrefix`), uppercase; nil when unset, and
      # the repo then has its default one.
      field(:prefix, :string)
      embeds_one(:workspace, Workspace, on_replace: :update)
    end

    @type t :: %__MODULE__{}

    @spec changeset(t(), map()) :: Ecto.Changeset.t()
    def changeset(schema, attrs) do
      schema
      |> cast(attrs, @fields, empty_values: [])
      |> cast_embed(:workspace, with: &Workspace.changeset/2)
      |> Schema.validate_present([:name, :workflow])
      |> validate_string(:name)
      |> validate_optional_string(:path)
      |> validate_string(:workflow)
      |> validate_inclusion(:workflow_source, ["ref", "local"])
      |> validate_optional_string(:base_branch)
      |> validate_inclusion(:manual_review, ["on", "off"])
      |> validate_inclusion(:internet_access, ["strict", "open"])
      |> validate_inclusion(:browser_downloads, ["on", "off"])
      |> validate_string(:team)
      |> normalize_string_list(:labels)
      |> normalize_string_list(:projects)
      |> validate_prefix()
    end

    defp validate_prefix(changeset) do
      changeset
      |> update_change(:prefix, &RepoPrefix.normalize/1)
      |> validate_change(:prefix, fn :prefix, prefix ->
        if RepoPrefix.valid_form?(prefix), do: [], else: [prefix: "#{prefix} #{RepoPrefix.form_reason()}"]
      end)
    end

    defp validate_string(changeset, field) do
      validate_change(changeset, field, fn ^field, value ->
        if is_binary(value) and String.trim(value) != "" do
          []
        else
          [{field, "must be a non-empty string"}]
        end
      end)
    end

    defp validate_optional_string(changeset, field) do
      validate_change(changeset, field, fn ^field, value ->
        cond do
          is_nil(value) ->
            []

          is_binary(value) and String.trim(value) != "" ->
            []

          true ->
            [{field, "must be a non-empty string"}]
        end
      end)
    end

    defp normalize_string_list(changeset, field) do
      update_change(changeset, field, fn
        values when is_list(values) ->
          values
          |> Enum.map(&to_string/1)
          |> Enum.map(&String.trim/1)
          |> Enum.reject(&(&1 == ""))

        nil ->
          []
      end)
    end
  end

  embedded_schema do
    embeds_one(:tracker, Schema.Tracker, on_replace: :update, defaults_to_struct: true)
    embeds_one(:tickets, Schema.Tickets, on_replace: :update, defaults_to_struct: true)
    embeds_one(:polling, Schema.Polling, on_replace: :update, defaults_to_struct: true)
    embeds_one(:poller, Schema.Poller, on_replace: :update, defaults_to_struct: true)
    embeds_one(:watchdog, Schema.Watchdog, on_replace: :update, defaults_to_struct: true)
    embeds_one(:workspace, Schema.Workspace, on_replace: :update, defaults_to_struct: true)
    embeds_one(:worker, Schema.Worker, on_replace: :update, defaults_to_struct: true)
    embeds_one(:github, Schema.GitHub, on_replace: :update, defaults_to_struct: true)
    embeds_one(:linear, Schema.Linear, on_replace: :update, defaults_to_struct: true)
    embeds_one(:execution, Schema.Execution, on_replace: :update, defaults_to_struct: true)
    field(:runs, :map, default: %{})
    embeds_one(:observability, Schema.Observability, on_replace: :update, defaults_to_struct: true)
    embeds_one(:pr_review, Schema.PrReview, on_replace: :update, defaults_to_struct: true)
    embeds_one(:ci, Schema.Ci, on_replace: :update, defaults_to_struct: true)
    embeds_one(:verification, Schema.Verification, on_replace: :update, defaults_to_struct: true)
    embeds_one(:server, Schema.Server, on_replace: :update, defaults_to_struct: true)
    embeds_one(:quality_gate, Schema.QualityGate, on_replace: :update, defaults_to_struct: true)
    embeds_one(:learnings, Schema.Learnings, on_replace: :update, defaults_to_struct: true)
    embeds_one(:review_agent, Schema.ReviewAgent, on_replace: :update, defaults_to_struct: true)
    embeds_one(:auto_review, Schema.AutoReview, on_replace: :update, defaults_to_struct: true)
    embeds_one(:dependencies, Schema.Dependencies, on_replace: :update, defaults_to_struct: true)
    embeds_one(:notifications, Schema.Notifications, on_replace: :update, defaults_to_struct: true)
    embeds_one(:human_actions, Schema.HumanActions, on_replace: :update, defaults_to_struct: true)
    embeds_one(:ledger, Schema.Ledger, on_replace: :update, defaults_to_struct: true)
    embeds_one(:reports, Schema.Reports, on_replace: :update, defaults_to_struct: true)
    embeds_one(:dispatch, Schema.Dispatch, on_replace: :update, defaults_to_struct: true)
    embeds_one(:conductor, Schema.Conductor, on_replace: :update, defaults_to_struct: true)
    embeds_one(:phases, Schema.Phases, on_replace: :update, defaults_to_struct: true)
    embeds_many(:repos, Repo, on_replace: :delete)
  end

  @type t :: %__MODULE__{}

  @typedoc """
  A deprecated or no-op key a `symphony.yml` sets: its dotted `path` (`auto_review.enabled`,
  `repositories[app].state_machine`), what replaced it, the warning logged for it, and whether the
  key still acts (`no_effect?: false`) so removing it would change what Symphony does.
  """
  @type deprecation :: %{path: String.t(), replacement: String.t(), message: String.t(), no_effect?: boolean()}

  @spec parse(map()) :: {:ok, t()} | {:error, {:invalid_symphony_config, String.t()}}
  def parse(config) when is_map(config) do
    {result, deprecations} = parse_collecting(config)
    log_deprecations(deprecations, config)
    result
  end

  @doc """
  The deprecated and no-op keys `config` sets, in the order `parse/1` finds them. Nothing is
  logged: `parse/1` logs each once per config.
  """
  @spec deprecations(map()) :: [deprecation()]
  def deprecations(config) when is_map(config), do: config |> parse_collecting() |> elem(1)

  defp parse_collecting(config) do
    Process.put(@deprecations_key, [])
    result = parse_config(config)
    {result, @deprecations_key |> Process.delete() |> Enum.reverse()}
  end

  defp parse_config(config) do
    config = normalize_keys(config)

    with :ok <- reject_removed_keys(config),
         :ok <- reject_unknown_keys(config),
         {:ok, config} <- normalize_operator_config(config) do
      config
      |> drop_nil_values()
      |> changeset()
      |> apply_action(:validate)
      |> case do
        {:ok, system_config} ->
          finalize(system_config)

        {:error, changeset} ->
          {:error, {:invalid_symphony_config, format_errors(changeset)}}
      end
    end
  end

  # `Config.system/0` parses the cached config on every settings read, many times a second and
  # from many processes at once at startup, so the deprecation warnings collected during a parse
  # are logged once per distinct config on the node: once for `symphony.yml` as loaded, and once
  # more for each reload that changes it. The claim runs under a node-local lock so concurrent
  # first parses of the same config don't each log.
  defp log_deprecations([], _config), do: :ok

  defp log_deprecations(deprecations, config) do
    if claim_deprecations({@deprecations_key, :erlang.phash2(config)}) do
      Enum.each(deprecations, &Logger.warning(&1.message))
    end

    :ok
  end

  defp claim_deprecations(key) do
    not :persistent_term.get(key, false) and
      :global.trans({key, self()}, fn -> claim_deprecations_locked(key) end, [node()])
  end

  defp claim_deprecations_locked(key) do
    if :persistent_term.get(key, false) do
      false
    else
      :persistent_term.put(key, true)
      true
    end
  end

  defp deprecation_warning(path, replacement, message, no_effect? \\ true) do
    deprecation = %{path: path, replacement: replacement, message: message, no_effect?: no_effect?}
    Process.put(@deprecations_key, [deprecation | Process.get(@deprecations_key, [])])
  end

  # The usual warning for a key that does nothing now: what replaced it, and to remove it.
  defp no_effect_warning(path, replacement),
    do: deprecation_warning(path, replacement, "symphony.yml `#{path}` is deprecated and has no effect: #{replacement}. Remove it")

  # A retired key: it still loads, says once per config that it does nothing now, and is dropped
  # before the section's keys are checked.
  defp drop_retired_key(section, key, path, replacement) do
    if Map.has_key?(section, key) do
      no_effect_warning("#{path}.#{key}", replacement)
      Map.delete(section, key)
    else
      section
    end
  end

  defp finalize(system_config) do
    with {:ok, system_config} <- system_config |> finalize_repos() |> validate_runs(),
         :ok <- validate_prefixes(system_config) do
      merge_repo_acceptance_gates(system_config)
    end
  end

  @doc """
  Every setting `symphony.yml` accepts, as a sorted dotted key path such as
  `auto_review.acceptance_gate.mode`. An item of a list adds `[]`: `repositories[].route.team`.
  A key that holds a free-form map (`runs`, `execution.harnesses`) is one setting; `auto_review.playbooks` also
  lists the `macos_app` keys the app's Settings edits.
  """
  @spec operator_key_paths() :: [String.t()]
  def operator_key_paths do
    @allowed_keys |> Enum.flat_map(&operator_key_paths/1) |> Enum.sort()
  end

  @doc """
  The manual review value the deprecated acceptance-gate `mode` maps to, per the design's review-modes
  table (`docs/design/state-machine.md`): the gate modes a `symphony.yml` may still carry — `off`,
  `shadow` and `enforce` — and the design's own names for them.

  `shadow` is `advise`: the gate ran and said what it thought, and a person decided, which is what
  manual review `on` does. `enforce` is `decide` (the design's naming for it) and `off` is no review
  at all, so both map to `off` — the machine moves the ticket on its verdict. `watch` is operator
  monitoring, not a person stopping the ticket, so it is `off` too. An unknown value is `off`, the
  setting's default.
  """
  @spec manual_review_for_gate_mode(String.t() | nil) :: String.t()
  def manual_review_for_gate_mode(mode) do
    @gate_mode_manual_review |> Map.get(normalize_gate_mode(mode), "off")
  end

  defp normalize_gate_mode(mode) when is_binary(mode), do: mode |> String.trim() |> String.downcase()
  defp normalize_gate_mode(_mode), do: ""

  defp operator_key_paths(path) do
    cond do
      Map.has_key?(@operator_sections, path) -> Enum.flat_map(@operator_sections[path], &operator_key_paths("#{path}.#{&1}"))
      Map.has_key?(@operator_sections, path <> "[]") -> operator_key_paths(path <> "[]")
      Map.has_key?(@schema_sections, path) -> schema_key_paths(@schema_sections[path], path)
      true -> [path]
    end
  end

  defp schema_key_paths(schema, path) do
    Enum.flat_map(schema.__schema__(:fields), fn field ->
      case schema.__schema__(:embed, field) do
        nil -> ["#{path}.#{field}"]
        %{cardinality: :one, related: related} -> schema_key_paths(related, "#{path}.#{field}")
        %{cardinality: :many, related: related} -> schema_key_paths(related, "#{path}.#{field}[]")
      end
    end)
  end

  @spec to_config_map(t()) :: map()
  def to_config_map(%__MODULE__{} = system_config) do
    %{
      "tracker" => struct_to_map(system_config.tracker),
      "tickets" => struct_to_map(system_config.tickets),
      "polling" => struct_to_map(system_config.polling),
      "poller" => struct_to_map(system_config.poller),
      "watchdog" => struct_to_map(system_config.watchdog),
      "workspace" => workspace_to_map(system_config.workspace),
      "worker" => struct_to_map(system_config.worker),
      "github" => struct_to_map(system_config.github),
      "linear" => struct_to_map(system_config.linear),
      "execution" => execution_to_map(system_config.execution),
      "runs" => system_config.runs,
      "observability" => struct_to_map(system_config.observability),
      "pr_review" => struct_to_map(system_config.pr_review),
      "ci" => struct_to_map(system_config.ci),
      "verification" => struct_to_map(system_config.verification),
      "server" => struct_to_map(system_config.server),
      "quality_gate" => struct_to_map(system_config.quality_gate),
      "learnings" => struct_to_map(system_config.learnings),
      "review_agent" => struct_to_map(system_config.review_agent),
      "auto_review" => struct_to_map(system_config.auto_review),
      "dependencies" => struct_to_map(system_config.dependencies),
      "notifications" => notifications_to_map(system_config.notifications),
      "human_actions" => struct_to_map(system_config.human_actions)
    }
    |> drop_nil_values()
  end

  @spec primary_repo(t()) :: Repo.t() | nil
  def primary_repo(%__MODULE__{repos: repos}) when is_list(repos) do
    Enum.find(repos, & &1.default) || List.first(repos)
  end

  def primary_repo(%__MODULE__{}), do: nil

  @spec repo_workflow_path(Repo.t() | map()) :: Path.t()
  def repo_workflow_path(%Repo{} = repo) do
    repo
    |> Map.from_struct()
    |> repo_workflow_path()
  end

  def repo_workflow_path(repo) when is_map(repo) do
    path = repo_value(repo, :path)
    workflow = repo_value(repo, :workflow, "WORKFLOW.md")

    cond do
      non_empty_string?(path) and non_empty_string?(workflow) ->
        Workflow.repo_workflow_file_path(%{path: path, workflow: workflow})

      non_empty_string?(workflow) ->
        workflow_path_from_symphony_file(workflow)

      true ->
        raise ArgumentError,
              "repo workflow path requires non-empty `workflow`; got: #{inspect(repo)}"
    end
  end

  def repo_workflow_path(repo) do
    raise ArgumentError,
          "repo workflow path requires a repo map or #{inspect(Repo)} struct; got: #{inspect(repo)}"
  end

  defp changeset(attrs) do
    %__MODULE__{}
    |> cast(attrs, [:runs])
    |> cast_embed(:tracker, with: &Schema.Tracker.changeset/2)
    |> cast_embed(:tickets, with: &Schema.Tickets.changeset/2)
    |> cast_embed(:polling, with: &Schema.Polling.changeset/2)
    |> cast_embed(:poller, with: &Schema.Poller.changeset/2)
    |> cast_embed(:watchdog, with: &Schema.Watchdog.changeset/2)
    |> cast_embed(:workspace, with: &Schema.Workspace.changeset/2)
    |> cast_embed(:worker, with: &Schema.Worker.changeset/2)
    |> cast_embed(:github, with: &Schema.GitHub.changeset/2)
    |> cast_embed(:linear, with: &Schema.Linear.changeset/2)
    |> cast_embed(:execution, with: &Schema.Execution.changeset/2)
    |> cast_embed(:observability, with: &Schema.Observability.changeset/2)
    |> cast_embed(:pr_review, with: &Schema.PrReview.changeset/2)
    |> cast_embed(:ci, with: &Schema.Ci.changeset/2)
    |> cast_embed(:verification, with: &Schema.Verification.changeset/2)
    |> cast_embed(:server, with: &Schema.Server.changeset/2)
    |> cast_embed(:quality_gate, with: &Schema.QualityGate.changeset/2)
    |> cast_embed(:learnings, with: &Schema.Learnings.changeset/2)
    |> cast_embed(:review_agent, with: &Schema.ReviewAgent.changeset/2)
    |> cast_embed(:auto_review, with: &Schema.AutoReview.changeset/2)
    |> cast_embed(:dependencies, with: &Schema.Dependencies.changeset/2)
    |> cast_embed(:notifications, with: &Schema.Notifications.changeset/2)
    |> cast_embed(:human_actions, with: &Schema.HumanActions.changeset/2)
    |> cast_embed(:ledger, with: &Schema.Ledger.changeset/2)
    |> cast_embed(:reports, with: &Schema.Reports.changeset/2)
    |> cast_embed(:dispatch, with: &Schema.Dispatch.changeset/2)
    |> cast_embed(:conductor, with: &Schema.Conductor.changeset/2)
    |> cast_embed(:phases, with: &Schema.Phases.changeset/2)
    |> cast_embed(:repos, with: &Repo.changeset/2, required: true)
    |> validate_length(:repos, min: 1)
    |> validate_unique_repo_names()
    |> validate_unique_repo_workspace_keys()
    |> validate_single_default_repo()
  end

  defp reject_unknown_keys(config) do
    unknown_keys = Map.keys(config) -- @allowed_keys

    case unknown_keys do
      [] -> :ok
      [key | _rest] -> {:error, {:invalid_symphony_config, "unknown symphony.yml key `#{key}`"}}
    end
  end

  defp reject_removed_keys(config) do
    case Enum.find(@removed_keys, fn {key, _reason} -> has_path?(config, String.split(key, ".")) end) do
      nil ->
        :ok

      {key, reason} ->
        {:error, {:invalid_symphony_config, "`#{key}` is not valid; #{reason}"}}
    end
  end

  @doc """
  Every removed or unknown key `config` sets, as dotted paths. `parse/1` stops at the first; this is
  for saying all of them at once.
  """
  @spec refused_keys(map()) :: [String.t()]
  def refused_keys(config) when is_map(config) do
    removed = for {key, _reason} <- @removed_keys, has_path?(config, String.split(key, ".")), do: key
    Enum.sort(Enum.uniq(removed ++ (Map.keys(config) -- @allowed_keys)))
  end

  defp has_path?(config, [key]) when is_map(config), do: Map.has_key?(config, key)
  defp has_path?(config, [key | rest]) when is_map(config), do: has_path?(Map.get(config, key), rest)
  defp has_path?(_value, _path), do: false

  defp normalize_operator_config(config) do
    with {:ok, issue_config} <- normalize_issues(Map.get(config, "issues", %{})),
         {:ok, tickets} <- normalize_tickets(Map.get(config, "tickets", %{})),
         {:ok, repos} <- normalize_repositories(Map.get(config, "repositories")),
         {:ok, workspace} <- normalize_workspaces(Map.get(config, "workspaces", %{})),
         {:ok, execution_config} <- normalize_execution(Map.get(config, "execution", %{})),
         {:ok, runs} <- parse_runs(Map.get(config, "runs"), "runs"),
         {:ok, worker} <- normalize_workers(Map.get(config, "workers", %{})),
         :ok <- reject_managed_sources_on_ssh_workers(repos, worker),
         {:ok, code_review} <- normalize_code_review(Map.get(config, "code_review", %{})),
         {:ok, auto_review} <- normalize_auto_review(Map.get(config, "auto_review", %{})),
         {:ok, pull_requests} <- normalize_pull_requests(Map.get(config, "pull_requests", %{})),
         {:ok, poller} <- normalize_poller(Map.get(config, "poller", %{})),
         {:ok, issue_gate} <- normalize_issue_gate(Map.get(config, "issue_gate", %{})),
         {:ok, dependency_audit} <- normalize_dependency_audit(Map.get(config, "dependency_audit", %{})),
         {:ok, dashboard} <- normalize_dashboard(Map.get(config, "dashboard", %{})),
         {:ok, human_actions} <- normalize_human_actions(Map.get(config, "human_actions", %{})),
         {:ok, ledger} <- normalize_ledger(Map.get(config, "ledger", %{})),
         {:ok, reports} <- normalize_reports(Map.get(config, "reports", %{})),
         {:ok, dispatch} <- normalize_dispatch(Map.get(config, "dispatch", %{})),
         {:ok, conductor} <- normalize_conductor(Map.get(config, "conductor", %{})),
         {:ok, phases} <- normalize_phases(Map.get(config, "phases", %{})) do
      workspace = merge_section(workspace, "sandbox", Map.get(execution_config, "workspace_sandbox"))

      {:ok,
       %{}
       |> merge_sections(issue_config)
       |> maybe_put("tickets", tickets)
       |> maybe_put("repos", repos)
       |> maybe_put("workspace", workspace)
       |> maybe_put("worker", worker)
       |> maybe_put("github", Map.get(config, "github"))
       |> maybe_put("linear", Map.get(config, "linear"))
       |> maybe_put("execution", Map.get(execution_config, "execution"))
       |> maybe_put("runs", runs)
       |> maybe_put("verification", Map.get(config, "verification"))
       |> maybe_put("review_agent", code_review)
       |> maybe_put("auto_review", auto_review)
       |> merge_sections(pull_requests)
       |> maybe_put("poller", poller)
       |> maybe_put("quality_gate", issue_gate)
       |> maybe_put("dependencies", dependency_audit)
       |> maybe_put("watchdog", Map.get(config, "watchdog"))
       |> merge_sections(dashboard)
       |> maybe_put("notifications", Map.get(config, "notifications"))
       |> maybe_put("human_actions", human_actions)
       |> maybe_put("ledger", ledger)
       |> maybe_put("reports", reports)
       |> maybe_put("dispatch", dispatch)
       |> maybe_put("conductor", conductor)
       |> maybe_put("phases", phases)}
    end
  end

  defp normalize_issues(config) do
    with {:ok, config} <- section_map(config, "issues"),
         :ok <- reject_unknown_section_keys(config, section_keys("issues"), "issues"),
         {:ok, linear} <- section_map(Map.get(config, "linear", %{}), "issues.linear"),
         {:ok, memory} <- section_map(Map.get(config, "memory", %{}), "issues.memory"),
         :ok <- reject_unknown_section_keys(memory, section_keys("issues.memory"), "issues.memory"),
         :ok <- reject_unknown_section_keys(linear, section_keys("issues.linear"), "issues.linear"),
         {:ok, scope} <- section_map(Map.get(linear, "scope", %{}), "issues.linear.scope"),
         :ok <- reject_unknown_section_keys(scope, section_keys("issues.linear.scope"), "issues.linear.scope"),
         {:ok, states} <- section_map(Map.get(config, "states", %{}), "issues.states"),
         states = drop_retired_key(states, "human_review", "issues.states", @retired_human_review_state),
         :ok <- reject_unknown_section_keys(states, section_keys("issues.states"), "issues.states") do
      tracker =
        %{}
        |> maybe_put("kind", Map.get(config, "provider"))
        |> maybe_put("endpoint", Map.get(linear, "endpoint"))
        |> maybe_put("api_key", Map.get(linear, "api_key"))
        |> maybe_put("assignee", Map.get(linear, "assignee"))
        |> maybe_put("project_slug", Map.get(scope, "project_slug"))
        |> maybe_put("team", Map.get(scope, "team"))
        |> maybe_put("labels", Map.get(scope, "labels"))
        |> maybe_put("memory_issues_file", memory_issues_file(Map.get(memory, "issues_file")))
        |> maybe_put("terminal_states", Map.get(states, "terminal"))
        |> maybe_put_configured("waiting_on_sub_issues_state", Map.get(states, "waiting_on_sub_issues"), Map.has_key?(states, "waiting_on_sub_issues"))
        |> maybe_put_configured("code_review_state", Map.get(states, "code_review"), Map.has_key?(states, "code_review"))
        |> maybe_put_configured("qa_state", Map.get(states, "qa"), Map.has_key?(states, "qa"))
        |> maybe_put_configured("epic_review_state", Map.get(states, "epic_review"), Map.has_key?(states, "epic_review"))
        |> maybe_put_configured("ci_fix_state", Map.get(states, "ci_fix"), Map.has_key?(states, "ci_fix"))

      polling = %{} |> maybe_put("interval_ms", Map.get(config, "poll_interval_ms"))

      {:ok, %{} |> maybe_put("tracker", tracker) |> maybe_put("polling", polling)}
    end
  end

  defp normalize_tickets(config) do
    with {:ok, config} <- section_map(config, "tickets"),
         :ok <- reject_unknown_section_keys(config, section_keys("tickets"), "tickets") do
      {:ok, %{} |> maybe_put("priorities", stringify_priorities(Map.get(config, "priorities")))}
    end
  end

  # Ecto's `{:array, :string}` rejects Linear's numeric priorities, so numbers become strings here,
  # before `Schema.Tickets.changeset/2` maps every form to a canonical name.
  defp stringify_priorities(values) when is_list(values), do: Enum.map(values, &to_string/1)
  defp stringify_priorities(values), do: values

  # Relative to the folder holding symphony.yml, like a repository's workflow.
  defp memory_issues_file(path) when is_binary(path), do: workflow_path_from_symphony_file(path)
  defp memory_issues_file(value), do: value

  defp normalize_repositories(nil), do: {:ok, nil}

  defp normalize_repositories(repos) when is_list(repos) do
    repos
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, []}, fn {repo, index}, {:ok, acc} ->
      case normalize_repository(repo, index) do
        {:ok, normalized} -> {:cont, {:ok, [normalized | acc]}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, normalized} -> {:ok, Enum.reverse(normalized)}
      {:error, reason} -> {:error, reason}
    end
  end

  defp normalize_repositories(_repos), do: {:error, {:invalid_symphony_config, "`repositories` must be a list"}}

  defp normalize_repository(repo, index) do
    path = "repositories[#{index}]"

    with {:ok, repo} <- section_map(repo, path),
         :ok <- refuse_reserved_repo_key(Map.get(repo, "key"), path),
         repo = drop_retired_key(repo, "state_machine", repo_path(Map.get(repo, "key"), index), @retired_state_machine),
         :ok <- reject_unknown_section_keys(repo, section_keys("repositories[]"), path),
         {:ok, route} <- section_map(Map.get(repo, "route", %{}), path <> ".route"),
         :ok <- reject_unknown_section_keys(route, section_keys("repositories[].route"), path <> ".route"),
         {:ok, workspace} <- optional_section_map(Map.get(repo, "workspace"), path <> ".workspace"),
         :ok <- reject_unknown_section_keys(workspace || %{}, section_keys("repositories[].workspace"), path <> ".workspace"),
         {:ok, workspace} <- normalize_repo_source(repo, workspace, repo_path(Map.get(repo, "key"), index)),
         {:ok, runs} <- parse_runs(Map.get(repo, "runs"), repo_runs_path(Map.get(repo, "key"), index)),
         {:ok, acceptance_gate} <-
           normalize_acceptance_gate(Map.get(repo, "acceptance_gate"), repo_path(Map.get(repo, "key"), index) <> ".acceptance_gate", "repositories[].acceptance_gate") do
      normalized =
        %{}
        |> maybe_put("name", Map.get(repo, "key"))
        |> maybe_put("prefix", prefix_value(Map.get(repo, "prefix")))
        |> maybe_put("workflow", Map.get(repo, "workflow"))
        |> maybe_put("workflow_source", Map.get(repo, "workflow_source"))
        |> maybe_put("base_branch", Map.get(repo, "base_branch"))
        |> maybe_put("default", Map.get(repo, "default"))
        |> maybe_put("team", Map.get(route, "team"))
        |> maybe_put("projects", Map.get(route, "projects"))
        |> maybe_put("labels", Map.get(route, "labels"))
        |> maybe_put("assignee", Map.get(route, "assignee"))
        |> maybe_put("workspace", workspace)
        |> maybe_put("runs", runs)
        |> maybe_put("acceptance_gate", acceptance_gate)
        |> maybe_put("manual_review", Map.get(repo, "manual_review"))
        |> maybe_put("internet_access", Map.get(repo, "internet_access"))
        |> maybe_put("browser_downloads", Map.get(repo, "browser_downloads"))

      {:ok, normalized}
    end
  end

  defp repo_runs_path(key, index), do: repo_path(key, index) <> ".runs"

  # A YAML prefix of digits alone (`prefix: 12`) arrives as a number: kept as text, so the form
  # check refuses it with the reason.
  defp prefix_value(value) when is_integer(value), do: Integer.to_string(value)
  defp prefix_value(value), do: value

  defp parse_runs(raw, path) do
    case Runs.parse(raw, path) do
      {:ok, runs} -> {:ok, runs}
      {:error, errors} -> {:error, {:invalid_symphony_config, Enum.join(errors, ", ")}}
    end
  end

  # A key starting with "@" is a scope of Symphony's own (`@symphony`, whose application secrets every
  # repository's run credentials fall back to), never a repository's.
  defp refuse_reserved_repo_key("@" <> _rest = key, path),
    do: {:error, {:invalid_symphony_config, "`#{path}.key` #{inspect(key)} starts with \"@\", which names Symphony's own scopes, not a repository"}}

  defp refuse_reserved_repo_key(_key, _path), do: :ok

  defp repo_path(key, _index) when is_binary(key) and key != "", do: "repositories[#{key}]"
  defp repo_path(_key, index), do: "repositories[#{index}]"

  # `workspace.source` is kept as `workspace.github` (`owner/repo`); `finalize_repos/1`
  # points the repo at Symphony's clone of it.
  defp normalize_repo_source(repo, %{"source" => source} = workspace, path) do
    with {:ok, github} <- source_github(source, path <> ".workspace.source"),
         :ok <- reject_source_conflicts(repo, workspace, path) do
      {:ok, workspace |> Map.delete("source") |> Map.put("github", github)}
    end
  end

  defp normalize_repo_source(_repo, workspace, _path), do: {:ok, workspace}

  defp source_github(source, path) do
    case ManagedClone.parse_source(source) do
      {:ok, github} ->
        {:ok, github}

      :error ->
        {:error, {:invalid_symphony_config, "`#{path}` must be a GitHub repository, as `owner/repo` or a github.com URL like `https://github.com/owner/repo`, got: #{inspect(source)}"}}
    end
  end

  defp reject_source_conflicts(repo, workspace, path) do
    cond do
      Map.has_key?(workspace, "repo") ->
        {:error, {:invalid_symphony_config, "`#{path}.workspace.source` and `#{path}.workspace.repo` cannot both be set: Symphony clones a `source` itself, `repo` is your own checkout; keep one"}}

      Map.get(workspace, "strategy") not in [nil, "worktree"] ->
        {:error, {:invalid_symphony_config, "`#{path}.workspace.source` needs `strategy: worktree`, the default for a source; remove `#{path}.workspace.strategy`"}}

      Map.get(repo, "workflow_source") == "local" ->
        {:error,
         {:invalid_symphony_config,
          "`#{path}.workflow_source: local` cannot be used with `#{path}.workspace.source`: Symphony's clone has no working tree, so the workflow is read from the fetched ref"}}

      not repo_relative_path?(Map.get(repo, "workflow", "WORKFLOW.md")) ->
        {:error, {:invalid_symphony_config, "`#{path}.workflow` must be a path inside the repository, like `WORKFLOW.md`, when `#{path}.workspace.source` is set"}}

      true ->
        :ok
    end
  end

  defp repo_relative_path?(path) when is_binary(path) do
    Path.type(path) == :relative and not String.starts_with?(path, "~") and ".." not in Path.split(path)
  end

  # A non-string `workflow` is reported by the changeset.
  defp repo_relative_path?(_path), do: true

  defp reject_managed_sources_on_ssh_workers(repos, worker) do
    managed_repos = for %{"workspace" => %{"github" => _github}} = repo <- repos || [], do: Map.get(repo, "name")

    case {managed_repos, Map.get(worker, "ssh_hosts")} do
      {[_ | _], [_ | _]} ->
        {:error,
         {:invalid_symphony_config, "`workers.ssh_hosts` cannot be used with repositories that set `workspace.source` (#{Enum.join(managed_repos, ", ")}): Symphony keeps their clone on this machine"}}

      _other ->
        :ok
    end
  end

  defp normalize_workspaces(config) do
    with {:ok, config} <- section_map(config, "workspaces"),
         :ok <- reject_unknown_section_keys(config, section_keys("workspaces"), "workspaces"),
         {:ok, cleanup} <- section_map(Map.get(config, "cleanup", %{}), "workspaces.cleanup"),
         :ok <- reject_unknown_section_keys(cleanup, section_keys("workspaces.cleanup"), "workspaces.cleanup"),
         {:ok, attachments} <- section_map(Map.get(config, "attachments", %{}), "workspaces.attachments"),
         :ok <- reject_unknown_section_keys(attachments, section_keys("workspaces.attachments"), "workspaces.attachments") do
      lifecycle =
        %{}
        |> maybe_put("age_gc_enabled", Map.get(cleanup, "enabled"))
        |> maybe_put("max_age_days", Map.get(cleanup, "max_age_days"))
        |> maybe_put("gc_interval_ms", Map.get(cleanup, "interval_ms"))
        |> maybe_put("min_free_bytes", Map.get(cleanup, "min_free_bytes"))
        |> maybe_put("orphan_action", Map.get(cleanup, "orphan_action"))
        |> maybe_put("trash_dir", Map.get(cleanup, "trash_dir"))

      workspace =
        %{}
        |> maybe_put("root", Map.get(config, "root"))
        |> maybe_put("clones_root", Map.get(config, "clones_root"))
        |> maybe_put("strategy", Map.get(config, "strategy"))
        |> maybe_put("repo", Map.get(config, "repo"))
        |> maybe_put("fetch_before_dispatch", Map.get(config, "fetch_before_dispatch"))
        |> maybe_put("git_network_timeout_ms", Map.get(config, "git_network_timeout_ms"))
        |> maybe_put("lifecycle", lifecycle)
        |> maybe_put("attachments", attachments)

      {:ok, workspace}
    end
  end

  defp normalize_execution(config) do
    with {:ok, config} <- section_map(config, "execution"),
         :ok <- reject_unknown_section_keys(config, section_keys("execution"), "execution"),
         {:ok, harnesses} <- parse_harnesses(Map.get(config, "harnesses")),
         {:ok, concurrency} <- section_map(Map.get(config, "concurrency", %{}), "execution.concurrency"),
         :ok <- reject_unknown_section_keys(concurrency, section_keys("execution.concurrency"), "execution.concurrency"),
         {:ok, limits} <- section_map(Map.get(config, "limits", %{}), "execution.limits"),
         :ok <-
           reject_unknown_section_keys(limits, section_keys("execution.limits"), "execution.limits"),
         {:ok, timeouts} <- section_map(Map.get(config, "timeouts", %{}), "execution.timeouts"),
         :ok <- reject_unknown_section_keys(timeouts, section_keys("execution.timeouts"), "execution.timeouts"),
         {:ok, prompts} <- section_map(Map.get(config, "prompts", %{}), "execution.prompts"),
         :ok <-
           reject_unknown_section_keys(prompts, section_keys("execution.prompts"), "execution.prompts"),
         {:ok, permissions} <- section_map(Map.get(config, "permissions", %{}), "execution.permissions"),
         :ok <- reject_unknown_section_keys(permissions, section_keys("execution.permissions"), "execution.permissions"),
         {:ok, filesystem} <- section_map(Map.get(permissions, "filesystem", %{}), "execution.permissions.filesystem"),
         :ok <- reject_unknown_section_keys(filesystem, section_keys("execution.permissions.filesystem"), "execution.permissions.filesystem"),
         {:ok, network} <- section_map(Map.get(permissions, "network", %{}), "execution.permissions.network"),
         :ok <- reject_unknown_section_keys(network, section_keys("execution.permissions.network"), "execution.permissions.network"),
         {:ok, outer_sandbox} <- section_map(Map.get(permissions, "outer_sandbox", %{}), "execution.permissions.outer_sandbox"),
         :ok <- reject_unknown_section_keys(outer_sandbox, section_keys("execution.permissions.outer_sandbox"), "execution.permissions.outer_sandbox"),
         {:ok, mcp} <- section_map(Map.get(config, "mcp", %{}), "execution.mcp"),
         :ok <- reject_unknown_section_keys(mcp, section_keys("execution.mcp"), "execution.mcp"),
         {:ok, usage_limit} <- section_map(Map.get(config, "usage_limit", %{}), "execution.usage_limit"),
         :ok <-
           reject_unknown_section_keys(usage_limit, section_keys("execution.usage_limit"), "execution.usage_limit"),
         {:ok, providers} <- normalize_execution_providers(Map.get(config, "providers")) do
      sandbox_runtime =
        %{}
        |> maybe_put("kind", Map.get(outer_sandbox, "kind"))
        |> maybe_put("command", Map.get(outer_sandbox, "command"))
        |> maybe_put("enable_weaker_network_isolation", Map.get(outer_sandbox, "enable_weaker_network_isolation"))

      execution =
        %{}
        |> maybe_put("harnesses", harnesses)
        |> maybe_put("max_concurrent_agents", Map.get(concurrency, "max_total"))
        |> maybe_put("max_turns", Map.get(limits, "max_turns"))
        |> maybe_put("max_retry_backoff_ms", Map.get(limits, "retry_backoff_max_ms"))
        |> maybe_put("max_consecutive_identical_tool_failures", Map.get(limits, "max_consecutive_identical_tool_failures"))
        |> maybe_put_configured("max_tokens_per_issue", Map.get(limits, "tokens_per_issue"), Map.has_key?(limits, "tokens_per_issue"))
        |> maybe_put_configured("max_tokens_per_day", Map.get(limits, "tokens_per_day"), Map.has_key?(limits, "tokens_per_day"))
        |> maybe_put("turn_timeout_ms", Map.get(timeouts, "turn_ms"))
        |> maybe_put("read_timeout_ms", Map.get(timeouts, "read_ms"))
        |> maybe_put("stall_timeout_ms", Map.get(timeouts, "stall_ms"))
        |> maybe_put("command_timeout_ms", Map.get(timeouts, "command_ms"))
        |> maybe_put("mcp_tool_timeout_ms", Map.get(timeouts, "mcp_tool_ms"))
        |> maybe_put("include_project_guides", Map.get(prompts, "include_project_guides"))
        |> maybe_put("project_guide_files", Map.get(prompts, "project_guide_files"))
        |> maybe_put("codex_stdio_prompt_soft_limit", Map.get(prompts, "codex_stdio_soft_limit_bytes"))
        |> maybe_put("approval_policy", Map.get(permissions, "approval_policy"))
        |> maybe_put("thread_sandbox", Map.get(filesystem, "sandbox"))
        |> maybe_put("turn_sandbox_policy", Map.get(filesystem, "turn_policy"))
        |> maybe_put("network_access", network)
        |> maybe_put("sandbox_runtime", sandbox_runtime)
        |> maybe_put("mcp", mcp)
        |> maybe_put("usage_limit", usage_limit)
        |> maybe_put("providers", providers)

      workspace_sandbox =
        %{}
        |> maybe_put("allow_read_paths", Map.get(filesystem, "allow_read_paths"))
        |> maybe_put("allow_write_paths", Map.get(filesystem, "allow_write_paths"))

      {:ok, %{"execution" => execution, "workspace_sandbox" => workspace_sandbox}}
    end
  end

  # `execution.providers`: a section per provider whose usage Symphony reads, holding its `reserve`, a
  # share above 0 and at most 1 (or null, no reserve). A provider whose usage Symphony can't read
  # takes no reserve, and a provider no harness reaches is unknown; each error names its key.
  defp normalize_execution_providers(raw) do
    with {:ok, providers} <- section_map(raw, "execution.providers") do
      Enum.reduce_while(Enum.sort(providers), {:ok, %{}}, fn {provider, section}, {:ok, acc} ->
        put_execution_provider(acc, to_string(provider), section)
      end)
    end
  end

  defp put_execution_provider(acc, provider, section) do
    case normalize_execution_provider(provider, section) do
      {:ok, normalized} when normalized == %{} -> {:cont, {:ok, acc}}
      {:ok, normalized} -> {:cont, {:ok, Map.put(acc, provider, normalized)}}
      error -> {:halt, error}
    end
  end

  defp normalize_execution_provider(provider, section) do
    path = "execution.providers.#{provider}"

    cond do
      provider not in SymphonyElixir.Harnesses.all_providers() ->
        {:error, {:invalid_symphony_config, "unknown symphony.yml key `#{path}`: no harness reaches a provider named #{provider}"}}

      provider not in Map.get(@operator_sections, "execution.providers") ->
        {:error, {:invalid_symphony_config, "`#{path}.reserve` is not accepted: Symphony can't read #{SymphonyElixir.AgentProviders.display_name(provider)}'s usage, so it takes no reserve"}}

      true ->
        with {:ok, section} <- section_map(section, path),
             :ok <- reject_unknown_section_keys(section, section_keys(path), path),
             {:ok, reserve} <- provider_reserve(Map.get(section, "reserve"), path),
             {:ok, base_url} <- provider_base_url(Map.get(section, "base_url"), path) do
          {:ok, %{"reserve" => reserve, "base_url" => base_url} |> Map.reject(fn {_key, value} -> is_nil(value) end)}
        end
    end
  end

  # `base_url`: an `http://` or `https://` address with a host, kept without a trailing slash; null
  # or blank is claude's own endpoint.
  defp provider_base_url(nil, _path), do: {:ok, nil}

  defp provider_base_url(url, path) when is_binary(url) do
    url = url |> String.trim() |> String.trim_trailing("/")

    case URI.new(url) do
      _blank when url == "" -> {:ok, nil}
      {:ok, %URI{scheme: scheme, host: host}} when scheme in ["http", "https"] and host not in [nil, ""] -> {:ok, url}
      _not_an_address -> provider_base_url(:invalid, path)
    end
  end

  defp provider_base_url(_url, path),
    do: {:error, {:invalid_symphony_config, "`#{path}.base_url` must be an http:// or https:// address, such as https://llm-gateway.example.com"}}

  defp provider_reserve(nil, _path), do: {:ok, nil}
  defp provider_reserve(reserve, _path) when is_number(reserve) and reserve > 0 and reserve <= 1, do: {:ok, reserve / 1}

  defp provider_reserve(_reserve, path),
    do: {:error, {:invalid_symphony_config, "`#{path}.reserve` must be a share above 0 and at most 1, such as 0.9"}}

  # A harness's entry is kept with string keys, as the settings map casts it.
  defp parse_harnesses(raw) do
    case Runs.parse_harnesses(raw) do
      {:ok, harnesses} ->
        {:ok, Map.new(harnesses, fn {id, harness} -> {id, %{"command" => harness.command, "small_model" => harness.small_model}} end)}

      {:error, errors} ->
        {:error, {:invalid_symphony_config, Enum.join(errors, ", ")}}
    end
  end

  defp normalize_workers(config) do
    with {:ok, config} <- section_map(config, "workers"),
         :ok <- reject_unknown_section_keys(config, section_keys("workers"), "workers") do
      {:ok, config}
    end
  end

  defp normalize_code_review(config) do
    with {:ok, config} <- section_map(config, "code_review"),
         :ok <- reject_unknown_section_keys(config, section_keys("code_review"), "code_review") do
      {:ok, maybe_put(%{}, "enabled", Map.get(config, "enabled"))}
    end
  end

  defp normalize_auto_review(config) do
    with {:ok, config} <- section_map(config, "auto_review"),
         :ok <-
           reject_unknown_section_keys(config, section_keys("auto_review"), "auto_review"),
         {:ok, acceptance_gate} <- normalize_acceptance_gate(Map.get(config, "acceptance_gate"), "auto_review.acceptance_gate", "auto_review.acceptance_gate") do
      warn_retired_auto_review_keys(config)

      {:ok,
       config
       |> Map.drop(["acceptance_gate", "state"])
       |> maybe_put("acceptance_gate", acceptance_gate)}
    end
  end

  defp normalize_acceptance_gate(nil, _path, _section), do: {:ok, nil}

  # `section` is the block's place in the key catalog (`auto_review.acceptance_gate`, or
  # `repositories[].acceptance_gate`), which names the keys each of its parts allows.
  defp normalize_acceptance_gate(config, path, section) do
    allowed_keys = section_keys(section)

    with {:ok, config} <- section_map(config, path),
         :ok <- reject_acceptance_gate_kind(config, path, allowed_keys),
         :ok <- reject_unknown_section_keys(config, allowed_keys, path),
         {:ok, escalate} <- section_map(Map.get(config, "escalate"), path <> ".escalate"),
         :ok <- reject_unknown_section_keys(escalate, section_keys(section <> ".escalate"), path <> ".escalate"),
         {:ok, busy_files} <- section_map(Map.get(escalate, "busy_files"), path <> ".escalate.busy_files"),
         :ok <- reject_unknown_section_keys(busy_files, @acceptance_gate_busy_files_keys, path <> ".escalate.busy_files"),
         {:ok, on_match} <- section_map(Map.get(escalate, "on_match"), path <> ".escalate.on_match"),
         :ok <- reject_unknown_section_keys(on_match, @acceptance_gate_on_match_keys, path <> ".escalate.on_match") do
      warn_deprecated_gate_mode(Map.get(config, "mode"), path)
      warn_retired_gate_keys(config, escalate, path)

      {:ok,
       config
       |> Map.drop(["runtime", "escalate"])
       |> maybe_put("kind", Map.get(config, "runtime"))
       |> maybe_put("escalate", escalate)}
    end
  end

  # The acceptance gate is being retired in favour of the per-repo `manual_review` setting: a config
  # that still sets a mode loads unchanged and says once per config what its mode now means, and
  # where the setting it maps to lives.
  defp warn_deprecated_gate_mode(mode, path) when is_binary(mode) do
    replacement = "the per-repo `manual_review` setting; `#{mode}` maps to `manual_review: #{manual_review_for_gate_mode(mode)}`"

    deprecation_warning(
      "#{path}.mode",
      replacement,
      "symphony.yml `#{path}.mode` is deprecated and will be removed: review authority is now the per-repo " <>
        "`manual_review` setting. `#{mode}` maps to `manual_review: #{manual_review_for_gate_mode(mode)}` " <>
        "(shadow/advise → on; off/enforce/decide → off; watch is operator monitoring)",
      false
    )
  end

  defp warn_deprecated_gate_mode(_mode, _path), do: :ok

  # Auto Review is retired (`docs/design/state-machine.md` §Retired): its own flow settings load
  # unchanged during the deprecation window and say once per config that they do nothing now, and
  # what replaced them. The QA settings that moved with the QA state (`max_turns`, `timeout_ms`,
  # `skip_globs`, `playbooks`) still act and do not warn.
  @retired_auto_review_keys [
    {"enabled", "QA runs in the QA state"},
    {"state", "`issues.states.qa` names the QA state"},
    {"max_fix_attempts", "a QA fail returns the ticket to Rework on the same pull request"},
    {"run_on", "QA runs on every head that reaches the QA state"},
    {"max_concurrent", "QA runs take agent slots (`execution.concurrency`)"}
  ]

  defp warn_retired_auto_review_keys(config) do
    for {key, replacement} <- @retired_auto_review_keys, Map.has_key?(config, key) do
      no_effect_warning("auto_review.#{key}", "Auto Review is retired; #{replacement}")
    end

    :ok
  end

  # The acceptance gate is retired too. Its agent's run settings do nothing now; its `escalate`
  # rules act in Code Review, read from the same block until the block is removed.
  @retired_gate_keys ~w(runtime command model effort max_turns timeout_ms max_concurrent)

  defp warn_retired_gate_keys(config, escalate, path) do
    for key <- @retired_gate_keys, Map.has_key?(config, key) do
      no_effect_warning(
        "#{path}.#{key}",
        "the acceptance gate is retired, and Code Review judges the pull request with the `code_review` reviewer"
      )
    end

    if Map.has_key?(config, "escalate") do
      deprecation_warning(
        "#{path}.escalate",
        "its rules now act in Code Review",
        "symphony.yml `#{path}.escalate` is deprecated and will move when the acceptance gate's block is removed: its rules now act in " <>
          "Code Review (`labels` and `ticket_patterns` pause the ticket on a Needs Decision hold; `paths`, `diff_patterns`, " <>
          "`dependencies`, `max_changed_lines` and `busy_files` tell the reviewer, or ask a person when `on_match` says `ask`)",
        false
      )
    end

    if Map.has_key?(escalate, "inconclusive_limit") do
      no_effect_warning("#{path}.escalate.inconclusive_limit", "Code Review retries an inconclusive review twice on the same head, then asks a person")
    end

    :ok
  end

  # CI the fix runs could not make green no longer moves to a configured state: it pauses the ticket
  # on a Needs Decision hold.
  defp warn_retired_escalation_state(%{"escalate_to_state" => _state}) do
    no_effect_warning("pull_requests.checks.escalate_to_state", "CI the fix runs could not make green pauses the ticket on a Needs Decision hold")
  end

  defp warn_retired_escalation_state(_checks), do: :ok

  # The other agent sections name their runtime `runtime`; say so instead of "unknown key".
  defp reject_acceptance_gate_kind(%{"kind" => _kind}, path, allowed_keys) do
    if "runtime" in allowed_keys do
      {:error, {:invalid_symphony_config, "`#{path}.kind` is not valid; use `#{path}.runtime`"}}
    else
      :ok
    end
  end

  defp reject_acceptance_gate_kind(_config, _path, _allowed_keys), do: :ok

  defp normalize_pull_requests(config) do
    with {:ok, config} <- section_map(config, "pull_requests"),
         :ok <- reject_unknown_section_keys(config, section_keys("pull_requests"), "pull_requests"),
         {:ok, review_comments} <- section_map(Map.get(config, "review_comments", %{}), "pull_requests.review_comments"),
         :ok <-
           reject_unknown_section_keys(review_comments, section_keys("pull_requests.review_comments"), "pull_requests.review_comments"),
         {:ok, checks} <- section_map(Map.get(config, "checks", %{}), "pull_requests.checks"),
         :ok <- reject_unknown_section_keys(checks, section_keys("pull_requests.checks"), "pull_requests.checks"),
         {:ok, learnings} <- section_map(Map.get(config, "learnings", %{}), "pull_requests.learnings"),
         :ok <- reject_unknown_section_keys(learnings, section_keys("pull_requests.learnings"), "pull_requests.learnings"),
         {:ok, mode} <- pr_review_mode(Map.get(config, "enabled")) do
      pr_enabled = mode

      pr_review =
        %{}
        |> maybe_put("mode", pr_enabled)
        |> maybe_put("poll_interval_ms", Map.get(config, "poll_interval_ms"))
        |> maybe_put("auto_merge", Map.get(config, "auto_merge"))
        |> maybe_put("cooldown_minutes", Map.get(review_comments, "rework_delay_minutes"))
        |> maybe_put("stale_days", Map.get(review_comments, "stale_after_days"))
        |> maybe_put("ignored_users", Map.get(review_comments, "ignored_reviewers"))
        |> maybe_put("auto_reply", Map.get(review_comments, "reply_after_addressing"))
        |> maybe_put("auto_request_review", Map.get(review_comments, "request_review_after_push"))

      ci =
        %{}
        |> maybe_put("enabled", Map.get(checks, "enabled"))
        |> maybe_put("log_excerpt_lines", Map.get(checks, "log_excerpt_lines"))
        |> maybe_put("flaky_retry", Map.get(checks, "retry_failed_once"))
        |> maybe_put("max_retries", Map.get(checks, "max_fix_attempts"))
        |> maybe_put("merging_wait_timeout_ms", Map.get(checks, "landing_wait_timeout_ms"))

      warn_retired_escalation_state(checks)

      {:ok,
       %{}
       |> maybe_put("pr_review", pr_review)
       |> maybe_put("ci", ci)
       |> maybe_put("learnings", learnings)}
    end
  end

  defp pr_review_mode(true), do: {:ok, "polling"}
  defp pr_review_mode(false), do: {:ok, "tracker"}
  defp pr_review_mode(nil), do: {:ok, nil}

  defp pr_review_mode(_invalid),
    do: {:error, {:invalid_symphony_config, "`pull_requests.enabled` must be a boolean"}}

  defp normalize_poller(config) do
    with {:ok, config} <- section_map(config, "poller"),
         :ok <- reject_unknown_section_keys(config, section_keys("poller"), "poller") do
      {:ok, config}
    end
  end

  defp normalize_issue_gate(config) do
    with {:ok, config} <- section_map(config, "issue_gate"),
         :ok <- reject_unknown_section_keys(config, section_keys("issue_gate"), "issue_gate") do
      {:ok, config}
    end
  end

  defp normalize_dependency_audit(config) do
    with {:ok, config} <- section_map(config, "dependency_audit"),
         :ok <- reject_unknown_section_keys(config, section_keys("dependency_audit"), "dependency_audit") do
      {:ok, config}
    end
  end

  defp normalize_human_actions(config) do
    with {:ok, config} <- section_map(config, "human_actions"),
         :ok <- reject_unknown_section_keys(config, section_keys("human_actions"), "human_actions") do
      {:ok, config}
    end
  end

  defp normalize_ledger(config) do
    with {:ok, config} <- section_map(config, "ledger"),
         :ok <- reject_unknown_section_keys(config, section_keys("ledger"), "ledger") do
      {:ok, config}
    end
  end

  defp normalize_reports(config) do
    with {:ok, config} <- section_map(config, "reports"),
         :ok <- reject_unknown_section_keys(config, section_keys("reports"), "reports"),
         {:ok, triggers} <- section_map(Map.get(config, "triggers", %{}), "reports.triggers"),
         :ok <- reject_unknown_section_keys(triggers, section_keys("reports.triggers"), "reports.triggers") do
      {:ok, if(Map.has_key?(config, "triggers"), do: Map.put(config, "triggers", triggers), else: config)}
    end
  end

  defp normalize_dispatch(config) do
    with {:ok, config} <- section_map(config, "dispatch"),
         config = drop_retired_key(config, "source", "dispatch", @retired_dispatch_source),
         :ok <- reject_unknown_section_keys(config, section_keys("dispatch"), "dispatch") do
      {:ok, config}
    end
  end

  defp normalize_conductor(config) do
    with {:ok, config} <- section_map(config, "conductor"),
         :ok <- reject_unknown_section_keys(config, section_keys("conductor"), "conductor"),
         {:ok, watch} <- section_map(Map.get(config, "watch", %{}), "conductor.watch"),
         :ok <- reject_unknown_section_keys(watch, section_keys("conductor.watch"), "conductor.watch") do
      {:ok, config}
    end
  end

  # Each kind under `phases` holds its `steps` list; `Schema.Phases` checks the steps themselves.
  defp normalize_phases(config) do
    with {:ok, config} <- section_map(config, "phases"),
         :ok <- reject_unknown_section_keys(config, section_keys("phases"), "phases") do
      Enum.reduce_while(config, {:ok, %{}}, &normalize_phase/2)
    end
  end

  defp normalize_phase({kind, phase}, {:ok, phases}) do
    path = "phases." <> kind

    with {:ok, phase} <- section_map(phase, path),
         :ok <- reject_unknown_section_keys(phase, section_keys(path), path),
         :ok <- phase_steps(Map.fetch(phase, "steps"), path, qa_settings?(kind, phase)),
         :ok <- qa_playbooks(Map.get(phase, "playbooks"), path) do
      {:cont, {:ok, Map.put(phases, kind, phase)}}
    else
      error -> {:halt, error}
    end
  end

  # `phases.qa` may set only `stepped` or `playbooks`, and then follows the kind's default list.
  defp qa_settings?("qa", phase), do: Map.has_key?(phase, "stepped") or Map.has_key?(phase, "playbooks")
  defp qa_settings?(_kind, _phase), do: false

  defp qa_playbooks(nil, _path), do: :ok

  defp qa_playbooks(playbooks, path) do
    with {:ok, playbooks} <- section_map(playbooks, path <> ".playbooks") do
      Enum.find_value(playbooks, :ok, fn {kind, playbook} -> refused(qa_playbook(playbook, "#{path}.playbooks.#{kind}")) end)
    end
  end

  defp refused(:ok), do: nil
  defp refused(error), do: error

  defp qa_playbook(playbook, path) do
    with {:ok, playbook} <- section_map(playbook, path),
         :ok <- reject_unknown_section_keys(playbook, ~w(steps), path) do
      phase_steps(Map.fetch(playbook, "steps"), path)
    end
  end

  defp phase_steps(fetched, path, optional? \\ false)
  defp phase_steps(:error, _path, true), do: :ok

  defp phase_steps(:error, path, _optional?),
    do: {:error, {:invalid_symphony_config, "`#{path}.steps` is required; remove `#{path}` to follow the default list"}}

  defp phase_steps({:ok, steps}, path, _optional?) do
    if is_list(steps) and Enum.all?(steps, &is_map/1),
      do: :ok,
      else: {:error, {:invalid_symphony_config, "`#{path}.steps` must be a list of steps, each an object"}}
  end

  defp normalize_dashboard(config) do
    with {:ok, config} <- section_map(config, "dashboard"),
         :ok <- reject_unknown_section_keys(config, section_keys("dashboard"), "dashboard") do
      observability =
        %{}
        |> maybe_put("dashboard_enabled", Map.get(config, "enabled"))
        |> maybe_put("refresh_ms", Map.get(config, "refresh_ms"))
        |> maybe_put("render_interval_ms", Map.get(config, "render_interval_ms"))
        |> maybe_put("snapshot_publish_ms", Map.get(config, "snapshot_publish_ms"))
        |> maybe_put("transcript_buffer_size", Map.get(config, "transcript_buffer_size"))

      server =
        %{}
        |> maybe_put("host", Map.get(config, "host"))
        |> maybe_put("port", Map.get(config, "port"))

      {:ok, %{} |> maybe_put("observability", observability) |> maybe_put("server", server)}
    end
  end

  defp section_map(nil, _path), do: {:ok, %{}}
  defp section_map(value, _path) when is_map(value), do: {:ok, value}
  defp section_map(_value, path), do: {:error, {:invalid_symphony_config, "`#{path}` must be an object"}}

  defp optional_section_map(nil, _path), do: {:ok, nil}
  defp optional_section_map(value, path), do: section_map(value, path)

  defp section_keys(path), do: Map.fetch!(@operator_sections, path)

  defp reject_unknown_section_keys(map, allowed_keys, path) do
    unknown_keys = Map.keys(map) -- allowed_keys

    case unknown_keys do
      [] -> :ok
      [key | _rest] -> {:error, {:invalid_symphony_config, "unknown symphony.yml key `#{path}.#{key}`"}}
    end
  end

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, _key, %{} = value) when map_size(value) == 0, do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  defp maybe_put_configured(map, key, value, true), do: Map.put(map, key, value)
  defp maybe_put_configured(map, _key, _value, false), do: map

  defp merge_sections(map, %{} = sections), do: Map.merge(map, sections)

  defp merge_section(map, _key, nil), do: map
  defp merge_section(map, _key, %{} = value) when map_size(value) == 0, do: map
  defp merge_section(map, key, %{} = value), do: Map.update(map, key, value, &Map.merge(&1, value))

  defp validate_unique_repo_names(changeset) do
    duplicate_names =
      changeset
      |> repo_names()
      |> duplicate_values()

    case duplicate_names do
      [] -> changeset
      _duplicates -> add_error(changeset, :repos, "keys must be unique")
    end
  end

  defp validate_unique_repo_workspace_keys(changeset) do
    duplicate_workspace_keys =
      changeset
      |> repo_names()
      |> Enum.map(&repo_workspace_key/1)
      |> duplicate_values()

    case duplicate_workspace_keys do
      [] -> changeset
      _duplicates -> add_error(changeset, :repos, "keys must not collide after workspace normalization")
    end
  end

  defp validate_single_default_repo(changeset) do
    default_count =
      changeset
      |> get_change(:repos, [])
      |> Enum.count(&truthy_change?(&1, :default))

    if default_count <= 1 do
      changeset
    else
      add_error(changeset, :repos, "can include at most one default repo")
    end
  end

  defp truthy_change?(changeset, field), do: get_field(changeset, field) == true

  # Mirror the real workspace path normalization so validation predicts the same
  # collisions that Workspace.safe_identifier/1 would produce on disk.
  defp repo_workspace_key(name), do: Workspace.safe_identifier(name)

  defp repo_names(changeset) do
    changeset
    |> get_change(:repos, [])
    |> Enum.flat_map(fn repo_changeset ->
      case get_field(repo_changeset, :name) do
        name when is_binary(name) and name != "" -> [name]
        _name -> []
      end
    end)
  end

  defp duplicate_values(values) do
    {_seen, duplicates} =
      Enum.reduce(values, {MapSet.new(), MapSet.new()}, fn value, {seen, duplicates} ->
        if MapSet.member?(seen, value) do
          {seen, MapSet.put(duplicates, value)}
        else
          {MapSet.put(seen, value), duplicates}
        end
      end)

    MapSet.to_list(duplicates)
  end

  defp finalize_repos(%__MODULE__{} = system_config) do
    clones_root = system_config.workspace.clones_root

    repos =
      Enum.map(system_config.repos, fn
        %Repo{workspace: %Repo.Workspace{github: github} = workspace} = repo when is_binary(github) ->
          clone = ManagedClone.path(clones_root, github)
          %{repo | path: clone, workspace: %{workspace | repo: clone, strategy: "worktree"}}

        %Repo{} = repo ->
          repo_path = resolve_optional_path(repo.path)
          %{repo | path: repo_path}
      end)

    %{system_config | repos: repos}
  end

  # A set prefix must not be its repo's Linear team key, as far as the config names it (`route.team`,
  # else the `issues` team), nor another repo's. A team found only through Linear is checked where
  # it is known: the Setup `prefixes` check and the issuer (`SymphonyElixir.TicketIssuer`).
  defp validate_prefixes(%__MODULE__{} = system_config) do
    case RepoPrefix.refusals(system_config.repos, static_team_keys(system_config)) do
      [] -> :ok
      refusals -> {:error, {:invalid_symphony_config, Enum.join(refusals, ", ")}}
    end
  end

  @doc """
  The Linear team key each repo's settings name, by repo key: its `route.team`, else the `issues`
  team. A repo routed by projects alone has none here; `SymphonyElixir.RepoTeams` finds its team.
  """
  @spec static_team_keys(t()) :: %{String.t() => [String.t()]}
  def static_team_keys(%__MODULE__{} = system_config) do
    for %Repo{name: name, team: team} <- system_config.repos, into: %{} do
      {name, List.wrap(present_team(team) || present_team(system_config.tracker.team))}
    end
  end

  defp present_team(team) when is_binary(team), do: if(String.trim(team) == "", do: nil, else: String.trim(team))
  defp present_team(_team), do: nil

  # Every run kind must resolve what it starts with, for the operator's `runs:` and with each
  # repository's block on top, and the `execution` section must suit the harness it resolves.
  defp validate_runs(%__MODULE__{} = system_config) do
    harnesses = Schema.Execution.harnesses(system_config.execution)
    repos = for %Repo{runs: %{} = runs, name: name} <- system_config.repos, do: {repo_runs_path(name, nil), runs}

    case Runs.errors(system_config.runs, repos, harnesses) do
      [] -> {:ok, system_config}
      errors -> {:error, {:invalid_symphony_config, Enum.join(errors, ", ")}}
    end
  end

  # Each repository with an `acceptance_gate` override gets its effective block: the global one
  # with the override merged on top (`DeprecatedGateSettings.merge_override/2`), validated again so an
  # error names the repository's key.
  defp merge_repo_acceptance_gates(%__MODULE__{} = system_config) do
    global = struct_to_map(system_config.auto_review.acceptance_gate)

    {repos, errors} =
      Enum.map_reduce(system_config.repos, [], fn
        %Repo{acceptance_gate: nil} = repo, errors ->
          {repo, errors}

        %Repo{acceptance_gate: override, name: name} = repo, errors ->
          merged = DeprecatedGateSettings.merge_override(global, override)

          case %DeprecatedGateSettings{} |> DeprecatedGateSettings.changeset(merged) |> apply_action(:validate) do
            {:ok, settings} -> {%{repo | acceptance_gate: struct_to_map(settings)}, errors}
            {:error, changeset} -> {repo, errors ++ acceptance_gate_errors(changeset, repo_path(name, nil) <> ".acceptance_gate")}
          end
      end)

    case errors do
      [] -> {:ok, %{system_config | repos: repos}}
      errors -> {:error, {:invalid_symphony_config, Enum.join(errors, ", ")}}
    end
  end

  defp acceptance_gate_errors(changeset, path) do
    changeset
    |> traverse_errors(&translate_error/1)
    |> flatten_errors(path)
  end

  defp resolve_path(path) when is_binary(path), do: Path.expand(path)
  defp resolve_optional_path(path) when is_binary(path), do: resolve_path(path)
  defp resolve_optional_path(_path), do: nil

  defp workflow_path_from_symphony_file(workflow) do
    case Path.type(workflow) do
      :absolute -> Path.expand(workflow)
      _type -> Path.expand(workflow, Path.dirname(Workflow.symphony_file_path()))
    end
  end

  defp repo_value(repo, key, default \\ nil) do
    string_key = to_string(key)

    cond do
      Map.has_key?(repo, key) -> Map.get(repo, key)
      Map.has_key?(repo, string_key) -> Map.get(repo, string_key)
      true -> default
    end
  end

  defp non_empty_string?(value), do: is_binary(value) and String.trim(value) != ""

  defp execution_to_map(%Schema.Execution{} = execution) do
    execution
    |> struct_to_map()
    |> Map.update("network_access", nil, &struct_to_map/1)
    |> Map.update("sandbox_runtime", nil, &struct_to_map/1)
    |> Map.update("usage_limit", nil, &struct_to_map/1)
  end

  defp workspace_to_map(%Schema.Workspace{} = workspace) do
    workspace
    |> struct_to_map()
    |> Map.update("sandbox", nil, &struct_to_map/1)
    |> Map.update("lifecycle", nil, &struct_to_map/1)
  end

  defp notifications_to_map(%Schema.Notifications{} = notifications) do
    %{
      "enabled" => notifications.enabled,
      "redact_titles" => notifications.redact_titles,
      "channels" => Enum.map(notifications.channels || [], &struct_to_map/1)
    }
  end

  defp struct_to_map(nil), do: nil

  defp struct_to_map(struct) when is_struct(struct) do
    struct
    |> Map.from_struct()
    |> Map.delete(:__meta__)
    |> Enum.reduce(%{}, fn {key, value}, acc ->
      Map.put(acc, to_string(key), struct_to_map(value))
    end)
  end

  defp struct_to_map(values) when is_list(values), do: Enum.map(values, &struct_to_map/1)

  defp struct_to_map(values) when is_map(values) do
    Map.new(values, fn {key, value} -> {to_string(key), struct_to_map(value)} end)
  end

  defp struct_to_map(value), do: value

  defp normalize_keys(value) when is_map(value) do
    Enum.reduce(value, %{}, fn {key, raw_value}, normalized ->
      Map.put(normalized, normalize_key(key), normalize_keys(raw_value))
    end)
  end

  defp normalize_keys(value) when is_list(value), do: Enum.map(value, &normalize_keys/1)
  defp normalize_keys(value), do: value

  defp normalize_key(value) when is_atom(value), do: Atom.to_string(value)
  defp normalize_key(value), do: to_string(value)

  defp drop_nil_values(value), do: drop_nil_values(value, [])

  defp drop_nil_values(value, path) when is_map(value) do
    Enum.reduce(value, %{}, fn {key, nested}, acc ->
      child_path = path ++ [key]

      case drop_nil_values(nested, child_path) do
        nil -> put_non_nil_or_preserved_value(acc, key, child_path, nil)
        dropped -> Map.put(acc, key, dropped)
      end
    end)
  end

  defp drop_nil_values(value, path) when is_list(value), do: Enum.map(value, &drop_nil_values(&1, path))
  defp drop_nil_values(value, _path), do: value

  defp put_non_nil_or_preserved_value(acc, key, path, nil) do
    if preserve_explicit_nil_path?(path), do: Map.put(acc, key, nil), else: acc
  end

  defp preserve_explicit_nil_path?(["execution", key]) when key in ["max_tokens_per_issue", "max_tokens_per_day"],
    do: true

  defp preserve_explicit_nil_path?(["tracker", "waiting_on_sub_issues_state"]), do: true

  defp preserve_explicit_nil_path?(["tracker", field])
       when field in ["code_review_state", "qa_state", "epic_review_state", "ci_fix_state"],
       do: true

  defp preserve_explicit_nil_path?(["watchdog", "stray_process_cpu_minutes"]), do: true
  defp preserve_explicit_nil_path?(_path), do: false

  defp format_errors(changeset) do
    changeset
    |> traverse_errors(&translate_error/1)
    |> flatten_errors()
    |> Enum.join(", ")
  end

  defp flatten_errors(errors, prefix \\ nil)

  defp flatten_errors(errors, prefix) when is_map(errors) do
    Enum.flat_map(errors, fn {key, value} ->
      next_prefix = if is_nil(prefix), do: to_string(key), else: prefix <> "." <> to_string(key)
      flatten_errors(value, next_prefix)
    end)
  end

  defp flatten_errors(errors, prefix) when is_list(errors) do
    Enum.flat_map(errors, fn
      error when is_binary(error) -> [format_error(prefix, error)]
      nested -> flatten_errors(nested, prefix)
    end)
  end

  defp format_error(nil, error), do: rewrite_operator_error_message(error)

  defp format_error(prefix, error) do
    message = rewrite_operator_error_message(error)

    # A message that names its own key below the field (`auto_review.playbooks.macos_app...`) needs no prefix.
    if String.starts_with?(message, prefix <> "."), do: message, else: operator_error_path(prefix) <> " " <> message
  end

  defp operator_error_path(prefix) do
    Map.get(@operator_error_paths, prefix, prefix)
  end

  defp translate_error({message, options}) do
    Enum.reduce(options, message, fn {key, value}, acc ->
      String.replace(acc, "%{#{key}}", inspect(value))
    end)
  end

  defp rewrite_operator_error_message(message) do
    Enum.reduce(@operator_error_message_rewrites, message, fn {from, to}, acc ->
      String.replace(acc, from, to)
    end)
  end
end
