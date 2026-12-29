defmodule SymphonyElixirWeb.Router do
  @moduledoc """
  Router for Symphony's observability and control API.
  """

  use Phoenix.Router

  alias SymphonyElixirWeb.Plugs.{AgentCredential, BearerToken, RunCredential, SameOriginOrAllowlisted}

  pipeline :api_state_changing do
    plug(SameOriginOrAllowlisted)
  end

  # Check Now forces one more watcher tick; a client that sends no Origin (curl, the app) may ask.
  pipeline :api_watch_check do
    plug(SameOriginOrAllowlisted, allow_missing: true)
  end

  pipeline :control_api do
    plug(BearerToken)
  end

  pipeline :agent_channel do
    plug(AgentCredential)
  end

  pipeline :run_api do
    plug(RunCredential)
  end

  scope "/", SymphonyElixirWeb do
    pipe_through(:api_state_changing)

    post("/api/v1/refresh", ObservabilityApiController, :refresh)
  end

  scope "/", SymphonyElixirWeb do
    pipe_through(:api_watch_check)

    post("/api/v1/issues/:issue_identifier/watch/check", ObservabilityApiController, :watch_check)

    # The app's Setup turns instant GitHub updates on and off, and curl may too.
    post("/api/v1/setup/github_updates/:action", SetupController, :github_updates)
    post("/api/v1/setup/refresh", SetupController, :refresh)
    post("/api/v1/setup/fixes", SetupController, :fixes)
  end

  # GitHub and Linear webhook deliveries authenticate with their HMAC signature, not a browser
  # origin. `log: false` keeps Phoenix from logging the payload as request parameters.
  scope "/", SymphonyElixirWeb do
    post("/api/v1/github/webhook", GitHubWebhookController, :create, log: false)
    post("/api/v1/linear/webhook", LinearWebhookController, :create, log: false)
  end

  # The agent channel (`SymphonyElixirWeb.AgentChannelController`, and the host's command stream,
  # `SymphonyElixirWeb.AgentCommandStreamController`): enrolment trades a token and the
  # binary holds no secret, and pairing trades the code a person typed (in the body, never the URL);
  # the rest needs the agent's credential. `log: false` throughout: tokens,
  # secrets and reports are in the parameters.
  scope "/agent", SymphonyElixirWeb do
    post("/enrol", AgentChannelController, :enrol, log: false)
    post("/pairing", AgentChannelController, :pairing, log: false)
    get("/binary/:arch", AgentChannelController, :binary, log: false)
    get("/binary/:arch/sha256", AgentChannelController, :binary_sha256, log: false)
  end

  scope "/agent", SymphonyElixirWeb do
    pipe_through(:agent_channel)

    get("/manifest", AgentChannelController, :manifest, log: false)
    get("/secrets", AgentChannelController, :secret, log: false)
    post("/report", AgentChannelController, :report, log: false)
    get("/runner/:tree/:platform", AgentChannelController, :runner, log: false)
    get("/image_pull_credential", AgentChannelController, :image_pull_credential, log: false)
    get("/github_runners/:id/configuration", AgentChannelController, :github_runner_configuration, log: false)
    post("/image_pull_credential/refused", AgentChannelController, :refuse_image_pull_credential, log: false)
    post("/readings/:id", AgentChannelController, :answer_reading, log: false)
    post("/host_vm/enrolment", AgentChannelController, :host_vm_enrolment, log: false)
    put("/vm_settings", AgentChannelController, :vm_settings, log: false)
    get("/commands", AgentCommandStreamController, :index, log: false)
    post("/commands/:id/ack", AgentCommandStreamController, :ack, log: false)
    post("/commands/:id/decline", AgentCommandStreamController, :decline, log: false)
    post("/host_commands/:id/claim", AgentHostCommandController, :claim, log: false)
    get("/host_commands/:id/input", AgentHostCommandController, :read_input, log: false)
    post("/host_commands/:id/output", AgentHostCommandController, :put_output, log: false)
    get("/host_commands/:id/stop", AgentHostCommandController, :stop_asked, log: false)
    post("/host_commands/:id/end", AgentHostCommandController, :finish, log: false)
    get("/sessions/:id/input", AgentVmSessionController, :input, log: false)
    post("/sessions/:id/output", AgentVmSessionController, :output, log: false)
    post("/data_copies/:id/pieces", AgentDataCopyController, :put_piece, log: false)
    get("/data_copies/:id/pieces/:number", AgentDataCopyController, :take_piece, log: false)
    post("/data_copies/:id/alive", AgentDataCopyController, :keep_alive, log: false)
    post("/data_copies/:id/end", AgentDataCopyController, :finish, log: false)
  end

  # The Run API (`SymphonyElixirWeb.RunApiController`): a runner in a remote sandbox, with the token of
  # its own run. `log: false` throughout: reports carry output. Its git endpoint
  # (`SymphonyElixirWeb.RunGitController`) reads git's request body raw. Its prefix holds these
  # routes alone: Tailscale Serve publishes it to the tailnet, and no other route goes with it.
  scope "/run-api/:run_id", SymphonyElixirWeb do
    pipe_through(:run_api)

    post("/reports", RunApiController, :reports, log: false)
    post("/questions", RunApiController, :questions, log: false)
    post("/tools/:name", RunApiController, :tools, log: false)
    get("/tool_calls/:call_id", RunApiController, :tool_call, log: false)
    get("/unproved_checks", RunApiController, :unproved_checks, log: false)
    post("/waiver_answers", RunApiController, :waiver_answers, log: false)
    get("/path_unlocks", RunApiController, :path_unlocks, log: false)
    put("/saved_work/:piece", RunApiController, :put_saved_work, log: false)
    get("/saved_work/:piece", RunApiController, :get_saved_work, log: false)
    put("/gallery_pictures/:sha256", RunApiController, :put_gallery_picture, log: false)
    get("/gallery_pictures/:sha256", RunApiController, :get_gallery_picture, log: false)
    post("/gallery_sets/:key", RunApiController, :keep_gallery_set, log: false)
    get("/gallery_sets/:key", RunApiController, :get_gallery_set, log: false)
    get("/ticket_files/:sha256", RunApiController, :ticket_file, log: false)
    get("/git/*path", RunGitController, :serve, log: false)
    post("/git/*path", RunGitController, :serve, log: false)
  end

  scope "/api/v1/control", SymphonyElixirWeb do
    pipe_through(:control_api)

    post("/pause", ControlApiController, :pause)
    post("/resume", ControlApiController, :resume)
    post("/update_ready", ControlApiController, :update_ready)
    post("/handover", ControlApiController, :handover)
    post("/repos/:repo_key/pause", ControlApiController, :pause_repository)
    post("/repos/:repo_key/resume", ControlApiController, :resume_repository)
    post("/providers/:provider/pause", ControlApiController, :pause_provider)
    post("/providers/:provider/resume", ControlApiController, :resume_provider)
    post("/providers/:provider/reserve", ControlApiController, :provider_reserve)
    post("/providers/:provider/base_url", ControlApiController, :provider_base_url)
    post("/stop", ControlApiController, :stop)
    post("/dispatch_pr", ControlApiController, :dispatch_pr)
    post("/start", ControlApiController, :start)
    post("/restart", ControlApiController, :restart)
    post("/backlog", ControlApiController, :backlog)
    post("/cancel", ControlApiController, :cancel)
    post("/move", ControlApiController, :move)
    post("/unblock", ControlApiController, :unblock)
    post("/decide", ControlApiController, :decide)
    post("/undo", ControlApiController, :undo)
    post("/note", ControlApiController, :note)
    post("/message", ControlApiController, :message)
    post("/looked", ControlApiController, :looked)
    post("/blocker", ControlApiController, :blocker)
    post("/dependency", ControlApiController, :dependency)
    post("/priority", ControlApiController, :priority)
    post("/queue/move", ControlApiController, :queue_move)
    post("/tickets", ControlApiController, :create_ticket)
    put("/files/:sha256", TicketFilesController, :put, log: false)
    post("/slots", ControlApiController, :slots)
    post("/label", ControlApiController, :label)
    post("/decision", ControlApiController, :decision)
    post("/report", ReportsController, :create)
    post("/audit/linear", AuditController, :report_linear)
    post("/view", ViewsController, :save)
    delete("/view/:id", ViewsController, :delete)

    # The infrastructure module's writes. `log: false` keeps Phoenix from logging their parameters:
    # an account's credentials are among them.
    post("/infrastructure/provider_accounts", InfrastructureController, :add_account, log: false)
    post("/infrastructure/provider_accounts/:id/check", InfrastructureController, :check_account, log: false)
    post("/infrastructure/provider_accounts/:id/remove", InfrastructureController, :remove_account, log: false)
    post("/infrastructure/hosts/enrolment_tokens", InfrastructureController, :mint_enrolment_token, log: false)
    post("/infrastructure/hosts/enrol", InfrastructureController, :enrol_host, log: false)
    get("/infrastructure/hosts/ssh_sessions", InfrastructureController, :operator_sessions)
    post("/infrastructure/hosts/ssh_sessions", InfrastructureController, :start_operator_session, log: false)
    post("/infrastructure/hosts/ssh_sessions/:id/end", InfrastructureController, :finish_operator_session, log: false)
    post("/infrastructure/hosts/ssh_sessions/:id/input", HostCommandController, :put_input, log: false)
    get("/infrastructure/hosts/ssh_sessions/:id/output", HostCommandController, :read_output, log: false)
    post("/infrastructure/hosts/ssh_sessions/:id/keep_alive", HostCommandController, :keep_alive, log: false)
    post("/infrastructure/sessions", VmSessionController, :open, log: false)
    get("/infrastructure/sessions/:id/output", VmSessionController, :output, log: false)
    post("/infrastructure/sessions/:id/input", VmSessionController, :input, log: false)
    post("/infrastructure/sessions/:id/end", VmSessionController, :finish, log: false)
    post("/infrastructure/hosts/:id/restart", InfrastructureController, :restart_host, log: false)
    post("/infrastructure/hosts/:id/recreate", InfrastructureController, :recreate_host, log: false)
    post("/infrastructure/hosts/:id/replace", InfrastructureController, :replace_host, log: false)
    post("/infrastructure/hosts/:id/stop", InfrastructureController, :stop_host, log: false)
    post("/infrastructure/hosts/:id/start", InfrastructureController, :start_host, log: false)
    post("/infrastructure/hosts/:id/vms", InfrastructureController, :create_vm, log: false)
    post("/infrastructure/hosts/:id/attach_vm", InfrastructureController, :attach_host_vm, log: false)
    post("/infrastructure/pairing_codes", InfrastructureController, :mint_pairing_code, log: false)
    put("/infrastructure/hosts/:id/name", InfrastructureController, :rename_host, log: false)
    put("/infrastructure/hosts/:id/limits", InfrastructureController, :change_host_limits, log: false)
    put("/infrastructure/hosts/:id/job_vm", InfrastructureController, :change_job_vm, log: false)
    put("/infrastructure/hosts/:id/ticket_vm", InfrastructureController, :change_ticket_vm, log: false)
    delete("/infrastructure/hosts/:id/macos_vms/:name", InfrastructureController, :delete_macos_vm, log: false)
    delete("/infrastructure/hosts/:id", InfrastructureController, :delete_host, log: false)
    put("/infrastructure/hosts/:id/vm_settings", InfrastructureController, :change_host_vm_settings, log: false)
    post("/infrastructure/environments", InfrastructureController, :save_environment, log: false)
    get("/infrastructure/environments/setup", InfrastructureController, :environment_setup)
    post("/infrastructure/environments/check", InfrastructureController, :check_environment, log: false)
    post("/infrastructure/environments/:id/remove", InfrastructureController, :remove_environment, log: false)
    post("/infrastructure/environments/:id/variables", InfrastructureController, :set_environment_variable, log: false)
    get("/infrastructure/environments/:id/plan", InfrastructureController, :plan_deploy)
    post("/infrastructure/environments/:id/deploy", InfrastructureController, :start_deploy, log: false)
    post("/infrastructure/environments/:id/versions/:commit/rerun", InfrastructureController, :rerun_version, log: false)
    post("/infrastructure/environments/:id/undo/end", InfrastructureController, :end_undo, log: false)
    get("/infrastructure/environments/:id/adoption", InfrastructureController, :read_adoption)
    post("/infrastructure/environments/:id/adoption", InfrastructureController, :adopt, log: false)
    get("/infrastructure/environments/:id/move", InfrastructureController, :read_move)
    post("/infrastructure/environments/:id/move", InfrastructureController, :start_move)
    post("/infrastructure/moves/:id/stop", InfrastructureController, :stop_move)
    post("/infrastructure/moves/:id/remove_old_copy", InfrastructureController, :remove_old_copy)
    post("/infrastructure/image_pull_credential", InfrastructureController, :put_image_pull_credential, log: false)
    post("/infrastructure/claude/login", InfrastructureController, :start_claude_login, log: false)
    post("/infrastructure/claude/login/:id/code", InfrastructureController, :submit_claude_login_code, log: false)
    post("/infrastructure/claude/disconnect", InfrastructureController, :disconnect_claude, log: false)
    post("/infrastructure/address", InfrastructureController, :switch_address, log: false)
    post("/infrastructure/network_changed", InfrastructureController, :network_changed)
  end

  # The onboarding page a machine opens to join (`SymphonyElixirWeb.OnboardingController`): the steps
  # and the Windows installer, which carries Symphony's address and no secret.
  scope "/join", SymphonyElixirWeb do
    get("/", OnboardingController, :show)
    get("/windows/installer.exe", OnboardingController, :windows_installer)
    get("/ca.pem", OnboardingController, :certificate_authority)
  end

  scope "/", SymphonyElixirWeb do
    get("/api/v1/health", ObservabilityApiController, :health)
    get("/api/v1/state", ObservabilityApiController, :state)
    get("/api/v1/drain", ObservabilityApiController, :drain)
    get("/api/v1/setup", SetupController, :show)
    get("/api/v1/runs", ObservabilityApiController, :runs)
    get("/api/v1/history", ObservabilityApiController, :history)
    get("/api/v1/shipped", ObservabilityApiController, :shipped)
    get("/api/v1/learnings", ObservabilityApiController, :learnings)
    get("/api/v1/repos", ObservabilityApiController, :repos)
    get("/api/v1/inbox", ObservabilityApiController, :inbox)
    get("/api/v1/dispatch/order", ObservabilityApiController, :dispatch_order)
    get("/api/v1/home", ObservabilityApiController, :home)
    get("/api/v1/events", JournalController, :index)
    get("/api/v1/reports", ReportsController, :index)
    get("/api/v1/usage/readings", UsageReadingsController, :index)
    get("/api/v1/aggregate", AggregateController, :index)
    get("/api/v1/views", ViewsController, :index)
    get("/api/v1/tickets", TicketsController, :index)
    get("/api/v1/initiatives", ObservabilityApiController, :initiatives)
    get("/api/v1/runs/:session_id/report", ObservabilityApiController, :quality_report)
    get("/api/v1/pull_requests/:repo_key/:number", ObservabilityApiController, :pull_request)
    get("/api/v1/audit", AuditController, :index)
    get("/api/v1/audit/verify", AuditController, :verify)
    get("/api/v1/audit/linear/summary", AuditController, :linear_summary)
    get("/api/v1/repos/:repo_key/issues/:identifier/transcript", ObservabilityApiController, :transcript)
    get("/api/v1/issues/:identifier/transcript", ObservabilityApiController, :transcript)
    get("/api/v1/repos/:repo_key/tickets/:issue_identifier/events", TicketEventsController, :index)
    get("/api/v1/tickets/:issue_identifier/blockers", TicketBlockersController, :index)
    get("/api/v1/tickets/:issue_identifier/priority", TicketPriorityController, :show)
    get("/api/v1/tickets/:issue_identifier/labels", TicketLabelsController, :index)
    get("/api/v1/tickets/:issue_identifier/decisions", TicketDecisionsController, :index)
    get("/api/v1/tickets/:issue_identifier/facts", TicketFactsController, :show)
    get("/api/v1/artifacts/:id", ArtifactsController, :show)
    get("/api/v1/artifacts/:id/meta", ArtifactsController, :meta)
    get("/api/v1/artifacts/:id/lines", ArtifactsController, :lines)
    get("/api/v1/stream", StreamController, :index)
    get("/api/v1/infrastructure/providers", InfrastructureController, :providers)
    get("/api/v1/infrastructure/hosts", InfrastructureController, :hosts)
    get("/api/v1/infrastructure/hosts/:id/usage", InfrastructureController, :host_usage)
    get("/api/v1/infrastructure/runs", InfrastructureController, :runs)
    get("/api/v1/infrastructure/runs/:run_id/picture", InfrastructureController, :run_picture)
    get("/api/v1/infrastructure/environments", InfrastructureController, :environments)
    get("/api/v1/infrastructure/environments/:id", InfrastructureController, :environment)
    get("/api/v1/infrastructure/address", InfrastructureController, :address)
    get("/api/v1/infrastructure/image_pull_credential", InfrastructureController, :image_pull_credential)
    get("/api/v1/infrastructure/claude", InfrastructureController, :claude_connection)

    match(:*, "/api/v1/health", ObservabilityApiController, :method_not_allowed)
    match(:*, "/api/v1/state", ObservabilityApiController, :method_not_allowed)
    match(:*, "/api/v1/drain", ObservabilityApiController, :method_not_allowed)
    match(:*, "/api/v1/setup", ObservabilityApiController, :method_not_allowed)
    match(:*, "/api/v1/setup/github_updates/:action", ObservabilityApiController, :method_not_allowed)
    match(:*, "/api/v1/setup/refresh", ObservabilityApiController, :method_not_allowed)
    match(:*, "/api/v1/setup/fixes", ObservabilityApiController, :method_not_allowed)
    match(:*, "/api/v1/runs", ObservabilityApiController, :method_not_allowed)
    match(:*, "/api/v1/history", ObservabilityApiController, :method_not_allowed)
    match(:*, "/api/v1/shipped", ObservabilityApiController, :method_not_allowed)
    match(:*, "/api/v1/learnings", ObservabilityApiController, :method_not_allowed)
    match(:*, "/api/v1/repos", ObservabilityApiController, :method_not_allowed)
    match(:*, "/api/v1/inbox", ObservabilityApiController, :method_not_allowed)
    match(:*, "/api/v1/home", ObservabilityApiController, :method_not_allowed)
    match(:*, "/api/v1/events", ObservabilityApiController, :method_not_allowed)
    match(:*, "/api/v1/reports", ObservabilityApiController, :method_not_allowed)
    match(:*, "/api/v1/usage/readings", ObservabilityApiController, :method_not_allowed)
    match(:*, "/api/v1/aggregate", ObservabilityApiController, :method_not_allowed)
    match(:*, "/api/v1/views", ObservabilityApiController, :method_not_allowed)
    match(:*, "/api/v1/tickets", ObservabilityApiController, :method_not_allowed)
    match(:*, "/api/v1/initiatives", ObservabilityApiController, :method_not_allowed)
    match(:*, "/api/v1/runs/:session_id/report", ObservabilityApiController, :method_not_allowed)
    match(:*, "/api/v1/pull_requests/:repo_key/:number", ObservabilityApiController, :method_not_allowed)
    match(:*, "/api/v1/audit", ObservabilityApiController, :method_not_allowed)
    match(:*, "/api/v1/audit/verify", ObservabilityApiController, :method_not_allowed)
    match(:*, "/api/v1/audit/linear/summary", ObservabilityApiController, :method_not_allowed)
    match(:*, "/api/v1/repos/:repo_key/issues/:identifier/transcript", ObservabilityApiController, :method_not_allowed)
    match(:*, "/api/v1/issues/:identifier/transcript", ObservabilityApiController, :method_not_allowed)
    match(:*, "/api/v1/repos/:repo_key/tickets/:issue_identifier/events", ObservabilityApiController, :method_not_allowed)
    match(:*, "/api/v1/tickets/:issue_identifier/blockers", ObservabilityApiController, :method_not_allowed)
    match(:*, "/api/v1/tickets/:issue_identifier/priority", ObservabilityApiController, :method_not_allowed)
    match(:*, "/api/v1/tickets/:issue_identifier/labels", ObservabilityApiController, :method_not_allowed)
    match(:*, "/api/v1/tickets/:issue_identifier/decisions", ObservabilityApiController, :method_not_allowed)
    match(:*, "/api/v1/tickets/:issue_identifier/facts", ObservabilityApiController, :method_not_allowed)
    match(:*, "/api/v1/artifacts/:id", ObservabilityApiController, :method_not_allowed)
    match(:*, "/api/v1/artifacts/:id/meta", ObservabilityApiController, :method_not_allowed)
    match(:*, "/api/v1/artifacts/:id/lines", ObservabilityApiController, :method_not_allowed)
    match(:*, "/api/v1/stream", ObservabilityApiController, :method_not_allowed)
    match(:*, "/api/v1/infrastructure/providers", ObservabilityApiController, :method_not_allowed)
    match(:*, "/api/v1/infrastructure/hosts", ObservabilityApiController, :method_not_allowed)
    match(:*, "/api/v1/infrastructure/hosts/:id/usage", ObservabilityApiController, :method_not_allowed)
    match(:*, "/api/v1/infrastructure/runs", ObservabilityApiController, :method_not_allowed)
    match(:*, "/api/v1/infrastructure/runs/:run_id/picture", ObservabilityApiController, :method_not_allowed)
    match(:*, "/api/v1/infrastructure/environments", ObservabilityApiController, :method_not_allowed)
    match(:*, "/api/v1/infrastructure/environments/:id", ObservabilityApiController, :method_not_allowed)
    match(:*, "/api/v1/infrastructure/address", ObservabilityApiController, :method_not_allowed)
    match(:*, "/api/v1/infrastructure/image_pull_credential", ObservabilityApiController, :method_not_allowed)
    match(:*, "/api/v1/infrastructure/claude", ObservabilityApiController, :method_not_allowed)
    match(:*, "/api/v1/refresh", ObservabilityApiController, :method_not_allowed)
    match(:*, "/api/v1/issues/:issue_identifier/watch/check", ObservabilityApiController, :method_not_allowed)
    match(:*, "/api/v1/github/webhook", ObservabilityApiController, :method_not_allowed)
    match(:*, "/api/v1/linear/webhook", ObservabilityApiController, :method_not_allowed)
    get("/api/v1/:issue_identifier", ObservabilityApiController, :issue)
    match(:*, "/api/v1/:issue_identifier", ObservabilityApiController, :method_not_allowed)
    match(:*, "/*path", ObservabilityApiController, :not_found)
  end
end
