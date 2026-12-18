defmodule SymphonyElixirWeb.InfrastructureController do
  @moduledoc """
  The infrastructure module's read and control API (`SymphonyElixir.Infrastructure`). Each action calls
  one function of the context and answers its records as `SymphonyElixir.Infrastructure.Payload` shows
  them: a record shows a secret's id (`*_secret_id`), never its value.

      GET  /api/v1/infrastructure/providers     -> {"providers": [provider + accounts], "domain_providers": [domain provider + accounts]}
      GET  /api/v1/infrastructure/hosts         -> {"hosts": [host + repositories + status]}
      GET  /api/v1/infrastructure/runs          -> {"running": [record], "waiting": [waiting]}: what runs on the VMs and what waits for them (`SymphonyElixir.Infrastructure.RunRecords`)
      GET  /api/v1/infrastructure/runs/:run_id/picture -> {"picture": {artifact_id, captured_at} | null}: the newest picture the run's QA pass kept, what a Linux VM's Watch window shows
      GET  /api/v1/infrastructure/environments  -> {"environments": [environment + current_revision + health + live + deploy + adoption]}: the version that is live, the last deploy and whether a site is being taken over, nil for none
      GET  /api/v1/infrastructure/image_pull_credential -> {"set": bool, "refused": bool}: never the credential; refused once ghcr refused it, until it is replaced
      GET  /api/v1/infrastructure/claude        -> {"connected": bool, "expired": bool, "set_at", "expires_at"}: never the token
      GET  /api/v1/infrastructure/address       -> {"active", "pending", "retiring", "choices", "funnel_ports"}: Symphony's public address (`SymphonyElixir.Infrastructure.Address.view/1`)

      POST /api/v1/control/infrastructure/provider_accounts            {kind, provider_id, name, default_region?, credentials, zones?, require_accepted_check?} -> {"account": account}
      POST /api/v1/control/infrastructure/provider_accounts/:id/check  {kind} -> {"account": account}
      POST /api/v1/control/infrastructure/provider_accounts/:id/remove {kind} -> {"account": account}
      POST /api/v1/control/infrastructure/hosts/enrolment_tokens       {owner_id, agent_url?} -> {"token", "secret_id", "expires_at", "user_data", "agent_url", "ca_pem"}
      POST /api/v1/control/infrastructure/pairing_codes                {owner_id} -> {"code", "expires_at", "join_url"}: a machine joins from join_url with the code
      PUT  /api/v1/control/infrastructure/hosts/:id/vm_settings        {cpu_cores, memory_gb, disk_gb} -> {"host": host}: the Director changes host VM `id`, or (a machine's id) the machine's only one; 422 `name_the_vm` for a machine with several
      POST /api/v1/control/infrastructure/hosts/enrol                  {token, name?, ingress_mode?, agent_version?, kind?} -> {"host": host, "agent_credential"}
      POST /api/v1/control/infrastructure/hosts/:id/restart            {} -> {"host": host}: the Director restarts a host VM through its machine
      POST /api/v1/control/infrastructure/hosts/:id/recreate           {"confirmed": digest, optional} -> {"host": host}: the Director recreates it, or (a machine's id) the VM another pairing left on it; 409 `recreate_erases`, what it erases, unless confirmed with the digest the hosts read gives (`recreate`: holds, title, message, digest, cause)
      POST /api/v1/control/infrastructure/hosts/:id/replace            {by?, "confirmed": digest} -> {"host": host}: a person replaces a host VM (`HostVmReplace`) once confirmed with the digest the hosts read gives (`replace`: title, message, digest, action; `action` empty when refused, with why); 409 `replace_changed` when what it does changed, 422 `replace_refused`
      PUT  /api/v1/control/infrastructure/hosts/:id/limits             any of {places, tickets, github_jobs, kept_for_github, heavy_steps, place_reserve_mb, place_max_mb, free_memory_floor_mb} -> {"host": host}: how much work host `id` takes at once
      POST /api/v1/control/infrastructure/hosts/:id/stop               {by?, why?, "confirmed": digest, optional} -> {"host": host}: a person stops a host VM, which stays stopped; 422 `runs_on_vm` while a run is on it; 409 `stop_takes_offline`, what goes offline, unless confirmed with the digest the hosts read gives (`stop`)
      POST /api/v1/control/infrastructure/hosts/:id/start              {by?} -> {"host": host}: a person starts a host VM they stopped
      POST /api/v1/control/infrastructure/hosts/:id/vms                {name, size: {cpu_cores, memory_gb, disk_gb}, limits?: as hosts/:id/limits} -> {"host": host}: a person adds a VM to machine `id`, which makes it
      POST /api/v1/control/infrastructure/hosts/:id/attach_vm          {} -> {"host": host}: the Director says the VM machine `id` holds, which its earlier pairing made, is its own: its host is the machine's from then on; 422 `no_vm_to_attach`
      GET  /api/v1/control/infrastructure/hosts/ssh_sessions           -> {"sessions": [{session_id, host_id, person, command, started_at, end_recorded, ended_at, exit_status}]}, the latest first; end_recorded false is a session with no recorded end (open, or its launcher was killed); a command may say more than a read without a token should
      POST /api/v1/control/infrastructure/hosts/ssh_sessions           {host, command?, person, time_limit_seconds?} -> {"session_id", "host_id", "name", "address", "user", "host_key", "key_file"}: a person's SSH session on a Mac's host VM, recorded as started; key_file is the private key's path, never the key
      POST /api/v1/control/infrastructure/hosts/ssh_sessions/:id/end   {exit_status} -> {"ok"}: recorded as ended; a Linux host's command still going is stopped (its streams: HostCommandController)
      POST /api/v1/control/infrastructure/environments                 {repository_id, name, host_id, services, domain?, rollout?, saved_by?, status?} -> {"revision": revision}
      GET  /api/v1/control/infrastructure/environments/:id/plan        ?commit= (the newest when absent) -> {"plan"}: what a deploy would do; nothing changes
      POST /api/v1/control/infrastructure/environments/:id/deploy      {commit?, by?, revision_id?, live_id?} -> {"deploy"}: a person deploys; 409 `deploy_running` while another one runs on the host, `plan_outdated` when the plan was read with another revision or live deploy
      GET  /api/v1/control/infrastructure/environments/:id/adoption    ?project= -> {"adoption": {adopts, changes, stays, blocked, digest}}: what taking a site started by hand over would do; nothing changes
      POST /api/v1/control/infrastructure/environments/:id/adoption    {project, confirmed: digest, by?} -> {"deploy"}: it is taken over as it was read
      GET  /api/v1/control/infrastructure/environments/:id/move        ?host_id= -> {"move": {from, to, steps, saving_off_seconds, data: [{service, bytes}], blocked, digest}}: what moving the site and its data to that host would do; nothing changes
      POST /api/v1/control/infrastructure/environments/:id/move        {host_id, confirmed: digest, by?} -> {"ok"}: it is moved as it was read
      POST /api/v1/control/infrastructure/moves/:id/stop               {by?} -> {"ok"}: the site stays on its old host and saves there again; 422 once it is on the new one
      POST /api/v1/control/infrastructure/moves/:id/remove_old_copy    {confirmed: "<repository> <environment>"} -> {"ok"}: the old host removes the data the site left there, its volumes too
      POST /api/v1/control/infrastructure/image_pull_credential        {username, token} -> {"set": true}: the GitHub token (read:packages) hosts pull the private run image with; a dispatch cycle runs at once
      POST /api/v1/control/infrastructure/claude/login                 {} -> {"login_id", "url"}: Connect Claude; the person opens url and signs in
      POST /api/v1/control/infrastructure/claude/login/:id/code        {code} -> the Claude connection once its token is stored; a dispatch cycle runs at once
      POST /api/v1/control/infrastructure/claude/disconnect            {} -> the Claude connection, not connected: the token is deleted
      POST /api/v1/control/infrastructure/address                      {via, account_id, zone?, subdomain?} -> the address view, the new one bringing_up: the switch goes on in the background and each step is an infrastructure event; 409 while a switch runs
      POST /api/v1/control/infrastructure/network_changed               -> {"ok"}: this machine's network changed (the Mac app's network monitor); Symphony's address is brought back at once (`Address.network_changed/1`)

  `kind` is `host` (an account at a host provider: Magalu, Locaweb, Owned) or `domain` (an account at a
  domain provider: Cloudflare). The reads need no token; the writes need the control token, as every
  control call. The router keeps Phoenix from logging the writes' parameters (`log: false`): an account's
  `credentials` go to the secret store through the context and are in no log line, event or answer. A
  refusal is `404` for an id nothing has, `409` for an account a host or an environment still uses, and
  `422` for the rest, as `{"error": {"code", "message"}}`; the message names ids and fields, never a value.
  A host that takes runs carries the limits it works by (`vm_limits`: `SymphonyElixir.Infrastructure.VmLimits.of/1`).
  A host VM also carries `vm_settings_limits`: what its settings may be beside its machine's other VMs
  (`SymphonyElixir.Infrastructure.HostVmSettings.limits/1`), nil before the machine says what it has; a machine carries its
  first VM's, and `new_vm`: what one more VM on it is offered (`SymphonyElixir.Infrastructure.HostVm.new_vm/1`), `refused` in words. A host VM nobody stopped carries `stop`: what stopping it takes offline, as `recreate` is what a recreate erases.
  A host carries `sites`, the environments live on it: `name`, `memory_mb` (what its services may use) and `data_bytes`
  (what its data held when the agent last measured it, nil before).
  A macOS host whose desktop is in use carries `desktop`: the `holder` of the turn and who is `waiting` for the next, each with its `name`
  and `since` (`SymphonyElixir.Infrastructure.DesktopTurns.get_named_turns/1`); nil while it is nobody's.
  A pairing code is answered once, in the body, never in a URL or a log line. A Claude login that
  ended is `422` with why (the CLI's words for a refused code), `404` `unknown_login` for a login
  Symphony has no record of.
  An add with `require_accepted_check: true` whose credential the driver refuses is `422`
  `credential_refused`, and nothing is kept. A refusal the module words for a person
  (`Infrastructure.refusal_message/1`: the driver's reason, what still uses an account) is the message.
  """

  use Phoenix.Controller, formats: [:json]

  alias Plug.Conn
  alias SymphonyElixir.{DirectorMoves, Infrastructure, Orchestrator}

  alias SymphonyElixir.Infrastructure.{
    Address,
    Adoption,
    AgentUrl,
    DesktopTurns,
    EnvironmentMove,
    HostsListener,
    HostsTls,
    Payload,
    RunRecords,
    VmLimits
  }

  alias SymphonyElixirWeb.AgentCommandStreamController

  @kinds %{
    "host" => %{
      add: &Infrastructure.add_provider_account/2,
      check: &Infrastructure.check_provider_account/1,
      remove: &Infrastructure.remove_provider_account/1,
      json: &Payload.provider_account/1,
      fields: ~w(name default_region credentials require_accepted_check)
    },
    "domain" => %{
      add: &Infrastructure.add_domain_provider_account/2,
      check: &Infrastructure.check_domain_provider_account/1,
      remove: &Infrastructure.remove_domain_provider_account/1,
      json: &Payload.domain_provider_account/1,
      fields: ~w(name credentials zones require_accepted_check)
    }
  }
  @not_found ~w(unknown_provider not_found unknown_owner unknown_login)a

  # Reads. A store error raises, as the other reads' do.

  @spec providers(Conn.t(), map()) :: Conn.t()
  def providers(conn, _params) do
    json(
      conn,
      Payload.providers(
        Infrastructure.list_providers(),
        Infrastructure.list_provider_accounts(),
        Infrastructure.list_domain_providers(),
        Infrastructure.list_domain_provider_accounts()
      )
    )
  end

  @spec runs(Conn.t(), map()) :: Conn.t()
  def runs(conn, _params), do: json(conn, RunRecords.read(DateTime.utc_now()))

  @spec run_picture(Conn.t(), map()) :: Conn.t()
  def run_picture(conn, %{"run_id" => run_id}), do: json(conn, %{picture: RunRecords.latest_picture(run_id)})

  @spec hosts(Conn.t(), map()) :: Conn.t()
  def hosts(conn, _params) do
    hosts =
      for host <- Infrastructure.list_hosts() do
        host
        |> Payload.host(Infrastructure.repositories_on_host(host.id), Infrastructure.host_status(host))
        |> Map.merge(%{
          "vm_limits" => work_limits(host),
          vm_settings_limits: vm_settings_limits(host),
          new_vm: new_vm(host),
          sites: Infrastructure.sites_on_host(host),
          desktop: DesktopTurns.get_named_turns(host.last_report),
          recreate: Infrastructure.recreate_erasure(host),
          replace: Infrastructure.replace_offer(host),
          stop: Infrastructure.stop_outage(host)
        })
      end

    json(conn, %{hosts: hosts})
  end

  # The limits it works by, set or not.
  defp work_limits(host), do: with(%VmLimits{} = limits <- VmLimits.of(host), do: VmLimits.to_map(limits))

  defp new_vm(host) do
    with %{refused: refused} = offer <- Infrastructure.new_vm(host) do
      %{offer | refused: refused && Infrastructure.refusal_message(refused)}
    end
  end

  defp vm_settings_limits(host) do
    with %{limits: limits} <- Infrastructure.host_vm_settings(host.id), do: limits
  end

  @spec environments(Conn.t(), map()) :: Conn.t()
  def environments(conn, _params), do: json(conn, %{environments: Enum.map(Infrastructure.environments(:all), &Payload.environment/1)})

  @spec image_pull_credential(Conn.t(), map()) :: Conn.t()
  def image_pull_credential(conn, _params) do
    state = Infrastructure.image_pull_credential_state()
    json(conn, %{set: state != :not_set, refused: state == :refused})
  end

  @spec claude_connection(Conn.t(), map()) :: Conn.t()
  def claude_connection(conn, _params), do: json(conn, Infrastructure.claude_connection())

  @spec address(Conn.t(), map()) :: Conn.t()
  def address(conn, _params), do: json(conn, Address.view())

  # Control

  @spec add_account(Conn.t(), map()) :: Conn.t()
  def add_account(conn, params) do
    with {:ok, kind} <- kind(params),
         {:ok, provider_id} <- field(params, "provider_id"),
         :ok <- credentials(params),
         {:ok, account} <- kind.add.(provider_id, Map.take(params, kind.fields)) do
      {:ok, %{account: kind.json.(account)}}
    end
    |> answer(conn)
  end

  @spec check_account(Conn.t(), map()) :: Conn.t()
  def check_account(conn, %{"id" => id} = params) do
    with {:ok, kind} <- kind(params),
         {:ok, account} <- kind.check.(id) do
      {:ok, %{account: kind.json.(account)}}
    end
    |> answer(conn)
  end

  @spec remove_account(Conn.t(), map()) :: Conn.t()
  def remove_account(conn, %{"id" => id} = params) do
    with {:ok, kind} <- kind(params),
         {:ok, account} <- kind.remove.(id) do
      {:ok, %{account: kind.json.(account)}}
    end
    |> answer(conn)
  end

  @spec mint_enrolment_token(Conn.t(), map()) :: Conn.t()
  def mint_enrolment_token(conn, params) do
    with {:ok, owner_id} <- field(params, "owner_id") do
      Infrastructure.mint_enrolment_token(owner_id, Enum.reject([agent_url: params["agent_url"]], &is_nil(elem(&1, 1))))
    end
    |> answer(conn)
  end

  @spec mint_pairing_code(Conn.t(), map()) :: Conn.t()
  def mint_pairing_code(conn, params) do
    with {:ok, owner_id} <- field(params, "owner_id"),
         {:ok, %{code: code, expires_at: expires_at}} <- Infrastructure.mint_pairing_code(owner_id) do
      agent_url = AgentUrl.resolve()
      {:ok, %{code: code, expires_at: expires_at, join_url: join_url(agent_url), ca_sha256: ca_sha256(agent_url)}}
    end
    |> answer(conn)
  end

  # The onboarding page beside the agent channel, which Tailscale Serve publishes the same way.
  defp join_url(nil), do: nil
  defp join_url(agent_url), do: String.replace_suffix(agent_url, "/agent", "") <> "/join"

  # The SHA-256 of Symphony's own authority when the join address is its own listener's: the Mac app
  # shows it, a channel the person trusts, to compare with what the browser and /join show.
  defp ca_sha256(agent_url) do
    case HostsListener.ca_pem_for(agent_url) do
      nil -> nil
      ca_pem -> HostsTls.fingerprint(ca_pem)
    end
  end

  # The Director's change of a machine's host VM settings from the Mac app, a Director move
  # (`SymphonyElixir.DirectorMoves.change_host_vm_settings/4`): the machine's page makes the same.
  @spec change_host_vm_settings(Conn.t(), map()) :: Conn.t()
  def change_host_vm_settings(conn, %{"id" => id} = params) do
    with {:ok, machine} <- DirectorMoves.change_host_vm_settings(id, Map.take(params, ~w(cpu_cores memory_gb disk_gb)), "mac_app") do
      {:ok, %{host: Payload.host(machine)}}
    end
    |> answer(conn)
  end

  # A VM a person adds to a machine, a Director move too: its name, size and, where given, how much work it takes.
  @spec create_vm(Conn.t(), map()) :: Conn.t()
  def create_vm(conn, %{"id" => machine_id} = params) do
    with {:ok, name} <- field(params, "name"),
         {:ok, host} <- DirectorMoves.create_vm(machine_id, %{name: name, size: params["size"], limits: Map.take(object(params["limits"]), limit_names())}) do
      {:ok, %{host: Payload.host(host)}}
    end
    |> answer(conn)
  end

  defp object(%{} = given), do: given
  defp object(_none), do: %{}

  defp limit_names, do: Enum.map(VmLimits.fields(), &Atom.to_string/1)

  # A person's change of how much work a host takes, a Director move too.
  @spec change_host_limits(Conn.t(), map()) :: Conn.t()
  def change_host_limits(conn, %{"id" => id} = params) do
    with {:ok, host} <- DirectorMoves.change_host_limits(id, Map.take(params, limit_names())) do
      # A place it has now may be one a ticket waits for.
      Orchestrator.queue_changed()
      {:ok, %{host: Payload.host(host)}}
    end
    |> answer(conn)
  end

  @spec enrol_host(Conn.t(), map()) :: Conn.t()
  def enrol_host(conn, params) do
    with {:ok, token} <- field(params, "token"),
         attrs = params |> Map.take(~w(name ingress_mode agent_version kind)) |> Map.put("reached_at", AgentCommandStreamController.reached_at(conn)),
         {:ok, %{host: host, agent_credential: credential}} <- Infrastructure.enrol_host(token, attrs) do
      :ok = Address.host_enrolled(host.id, attrs["reached_at"])
      {:ok, %{host: Payload.host(host), agent_credential: credential}}
    end
    |> answer(conn)
  end

  # The Director's Restart and Recreate of a host VM, a Director move
  # (`SymphonyElixir.DirectorMoves.recover_host/3`): the same step Symphony takes for a silent one,
  # carried out by its machine's agent.
  @spec restart_host(Conn.t(), map()) :: Conn.t()
  def restart_host(conn, %{"id" => id}), do: recover_host(conn, id, :restart, nil)

  @spec recreate_host(Conn.t(), map()) :: Conn.t()
  def recreate_host(conn, %{"id" => id} = params), do: recover_host(conn, id, :recreate, params["confirmed"])

  # A person's Replace… of a host VM, once confirmed with the digest of what they were shown.
  @spec replace_host(Conn.t(), map()) :: Conn.t()
  def replace_host(conn, %{"id" => id} = params) do
    with {:ok, by} <- optional(params, "by"),
         {:ok, host} <- DirectorMoves.replace_host(id, by: by, confirmed: params["confirmed"]) do
      {:ok, %{host: Payload.host(host)}}
    end
    |> answer(conn)
  end

  # A person's Stop and Start of a host VM, Director moves too (`SymphonyElixir.DirectorMoves.stop_host/2`).
  @spec stop_host(Conn.t(), map()) :: Conn.t()
  def stop_host(conn, %{"id" => id} = params) do
    with {:ok, by} <- optional(params, "by"),
         {:ok, why} <- optional(params, "why"),
         {:ok, host} <- DirectorMoves.stop_host(id, by: by, why: why, confirmed: params["confirmed"]) do
      {:ok, %{host: Payload.host(host)}}
    end
    |> answer(conn)
  end

  @spec start_host(Conn.t(), map()) :: Conn.t()
  def start_host(conn, %{"id" => id} = params) do
    with {:ok, by} <- optional(params, "by"),
         {:ok, host} <- DirectorMoves.start_host(id, by: by) do
      {:ok, %{host: Payload.host(host)}}
    end
    |> answer(conn)
  end

  defp recover_host(conn, id, step, confirmed) do
    with {:ok, host} <- DirectorMoves.recover_host(id, step, confirmed: confirmed) do
      {:ok, %{host: Payload.host(host)}}
    end
    |> answer(conn)
  end

  @spec attach_host_vm(Conn.t(), map()) :: Conn.t()
  def attach_host_vm(conn, %{"id" => id}) do
    with {:ok, host} <- DirectorMoves.attach_host_vm(id) do
      {:ok, %{host: Payload.host(host)}}
    end
    |> answer(conn)
  end

  @spec operator_sessions(Conn.t(), map()) :: Conn.t()
  def operator_sessions(conn, _params), do: json(conn, %{sessions: Infrastructure.list_operator_sessions()})

  # A person's session on a host (`symphony host ssh`): the CLI runs ssh to a macOS host VM with the
  # answer, or carries the streams of a Linux host's command (`SymphonyElixirWeb.HostCommandController`).
  @spec start_operator_session(Conn.t(), map()) :: Conn.t()
  def start_operator_session(conn, params) do
    with {:ok, host} <- field(params, "host"),
         {:ok, person} <- field(params, "person"),
         {:ok, command} <- command(params) do
      Infrastructure.start_operator_session(host, command, person, params["time_limit_seconds"])
    end
    |> answer(conn)
  end

  defp command(%{"command" => command}) when is_binary(command) or is_nil(command), do: {:ok, command}
  defp command(%{"command" => _command}), do: {:error, {:invalid_field, "command"}}
  defp command(_params), do: {:ok, nil}

  @spec finish_operator_session(Conn.t(), map()) :: Conn.t()
  def finish_operator_session(conn, %{"id" => id} = params) do
    with {:ok, exit_status} <- exit_status(params),
         :ok <- Infrastructure.finish_operator_session(id, exit_status) do
      {:ok, %{ok: true}}
    end
    |> answer(conn)
  end

  defp exit_status(%{"exit_status" => exit_status}) when is_integer(exit_status) and exit_status >= 0, do: {:ok, exit_status}
  defp exit_status(_params), do: {:error, {:invalid_field, "exit_status"}}

  @spec save_environment(Conn.t(), map()) :: Conn.t()
  def save_environment(conn, params) do
    with {:ok, repository_id} <- field(params, "repository_id"),
         {:ok, name} <- field(params, "name"),
         attrs = Map.take(params, ~w(host_id services domain rollout saved_by status)),
         {:ok, revision} <- Infrastructure.save_environment(repository_id, name, attrs) do
      {:ok, %{revision: Payload.revision(revision)}}
    end
    |> answer(conn)
  end

  @spec plan_deploy(Conn.t(), map()) :: Conn.t()
  def plan_deploy(conn, %{"id" => id} = params) do
    with {:ok, commit} <- optional(params, "commit"),
         {:ok, plan} <- Infrastructure.plan_deploy(id, commit) do
      {:ok, %{plan: Payload.deploy_plan(plan)}}
    end
    |> answer(conn)
  end

  @spec start_deploy(Conn.t(), map()) :: Conn.t()
  def start_deploy(conn, %{"id" => id} = params) do
    with {:ok, commit} <- optional(params, "commit"),
         {:ok, by} <- optional(params, "by"),
         {:ok, planned} <- planned(params),
         {:ok, deploy} <- Infrastructure.start_deploy(id, %{commit: commit, by: by, planned: planned}) do
      {:ok, %{deploy: Payload.deploy(deploy)}}
    end
    |> answer(conn)
  end

  # What the plan was read with. A caller that sends neither is not asked.
  defp planned(params) do
    Enum.reduce_while([revision_id: "revision_id", live_id: "live_id"], {:ok, %{}}, fn {name, key}, {:ok, planned} ->
      case is_map_key(params, key) && optional(params, key) do
        false -> {:cont, {:ok, planned}}
        {:ok, value} -> {:cont, {:ok, Map.put(planned, name, value)}}
        refused -> {:halt, refused}
      end
    end)
  end

  @spec read_adoption(Conn.t(), map()) :: Conn.t()
  def read_adoption(conn, %{"id" => id} = params) do
    with {:ok, project} <- field(params, "project"),
         {:ok, reading} <- Adoption.read(id, project) do
      {:ok, %{adoption: reading}}
    end
    |> answer(conn)
  end

  @spec adopt(Conn.t(), map()) :: Conn.t()
  def adopt(conn, %{"id" => id} = params) do
    with {:ok, project} <- field(params, "project"),
         {:ok, confirmed} <- field(params, "confirmed"),
         {:ok, by} <- optional(params, "by"),
         {:ok, deploy} <- Adoption.adopt(id, project, %{confirmed: confirmed, by: by}) do
      {:ok, %{deploy: Payload.deploy(deploy)}}
    end
    |> answer(conn)
  end

  @spec read_move(Conn.t(), map()) :: Conn.t()
  def read_move(conn, %{"id" => id} = params) do
    with {:ok, host_id} <- field(params, "host_id"),
         {:ok, reading} <- EnvironmentMove.plan(id, host_id) do
      {:ok, %{move: reading}}
    end
    |> answer(conn)
  end

  @spec start_move(Conn.t(), map()) :: Conn.t()
  def start_move(conn, %{"id" => id} = params) do
    with {:ok, host_id} <- field(params, "host_id"),
         {:ok, confirmed} <- field(params, "confirmed"),
         {:ok, by} <- optional(params, "by"),
         {:ok, _move} <- EnvironmentMove.start(id, host_id, %{confirmed: confirmed, by: by}) do
      {:ok, %{ok: true}}
    end
    |> answer(conn)
  end

  @spec stop_move(Conn.t(), map()) :: Conn.t()
  def stop_move(conn, %{"id" => id} = params) do
    with {:ok, by} <- optional(params, "by"),
         :ok <- EnvironmentMove.undo(id, by) do
      {:ok, %{ok: true}}
    end
    |> answer(conn)
  end

  @spec remove_old_copy(Conn.t(), map()) :: Conn.t()
  def remove_old_copy(conn, %{"id" => id} = params) do
    with {:ok, confirmed} <- field(params, "confirmed"),
         :ok <- EnvironmentMove.remove_old_copy(id, confirmed) do
      {:ok, %{ok: true}}
    end
    |> answer(conn)
  end

  defp optional(params, key) do
    case params[key] do
      absent when absent in [nil, ""] -> {:ok, nil}
      value when is_binary(value) -> {:ok, value}
      _other -> {:error, {:invalid_field, key}}
    end
  end

  @spec put_image_pull_credential(Conn.t(), map()) :: Conn.t()
  def put_image_pull_credential(conn, params) do
    with {:ok, username} <- field(params, "username"),
         {:ok, token} <- field(params, "token"),
         :ok <- Infrastructure.put_image_pull_credential(username, token) do
      # The runs it held (none set, or one refused) start without waiting for a poll.
      _cycle = Orchestrator.queue_changed()
      {:ok, %{set: true}}
    end
    |> answer(conn)
  end

  # Connect Claude (`SymphonyElixir.Infrastructure.ClaudeLogin`): the address, then the code; the
  # token goes from Claude Code to the secret store and is in no answer.
  @spec start_claude_login(Conn.t(), map()) :: Conn.t()
  def start_claude_login(conn, _params), do: answer(Infrastructure.start_claude_login(), conn)

  @spec submit_claude_login_code(Conn.t(), map()) :: Conn.t()
  def submit_claude_login_code(conn, %{"id" => id} = params) do
    with {:ok, code} <- field(params, "code"),
         {:ok, connection} <- Infrastructure.submit_claude_login_code(id, code) do
      # The runs held for want of a Claude token start without waiting for a poll.
      _cycle = Orchestrator.queue_changed()
      {:ok, connection}
    end
    |> answer(conn)
  end

  @spec disconnect_claude(Conn.t(), map()) :: Conn.t()
  def disconnect_claude(conn, _params) do
    with :ok <- Infrastructure.disconnect_claude() do
      {:ok, Infrastructure.claude_connection()}
    end
    |> answer(conn)
  end

  @spec switch_address(Conn.t(), map()) :: Conn.t()
  def switch_address(conn, params), do: params |> Map.take(~w(via account_id zone subdomain)) |> Address.switch() |> answer(conn)

  @spec network_changed(Conn.t(), map()) :: Conn.t()
  def network_changed(conn, _params) do
    :ok = Address.network_changed()
    json(conn, %{ok: true})
  end

  defp kind(params) do
    case Map.fetch(@kinds, params["kind"]) do
      {:ok, kind} -> {:ok, kind}
      :error -> {:error, {:invalid_kind, params["kind"]}}
    end
  end

  defp field(params, key) do
    case params[key] do
      value when is_binary(value) and value != "" -> {:ok, value}
      _missing -> {:error, {:missing_field, key}}
    end
  end

  # The credentials are a map of field names to values, or absent (Owned has none); anything else is
  # refused here, before it reaches the context.
  defp credentials(params), do: if(is_map(Map.get(params, "credentials", %{})), do: :ok, else: {:error, :invalid_credentials})

  defp answer({:ok, body}, conn), do: json(conn, body)

  defp answer({:error, reason}, conn) do
    code = reason |> tag() |> code()

    conn
    |> put_status(status(reason))
    |> json(%{error: Map.merge(%{code: code, message: Infrastructure.refusal_message(reason)}, problems(reason))})
  end

  # What stands in the way of a deploy, each with where it is put right.
  defp problems({:cannot_deploy, problems}), do: %{problems: problems}
  defp problems(_reason), do: %{}

  defp tag(reason), do: if(is_tuple(reason), do: elem(reason, 0), else: reason)
  defp code(tag), do: if(is_atom(tag), do: Atom.to_string(tag), else: "refused")

  defp status({tag, _detail}) when tag in @not_found, do: 404
  defp status({:account_in_use, _users}), do: 409
  defp status({:recreate_erases, _erasure}), do: 409
  defp status({:replace_changed, _offer}), do: 409
  defp status({:stop_takes_offline, _outage}), do: 409
  defp status(:switch_running), do: 409
  defp status({tag, _sentence}) when tag in [:deploy_running, :plan_outdated], do: 409
  defp status(_reason), do: 422
end
