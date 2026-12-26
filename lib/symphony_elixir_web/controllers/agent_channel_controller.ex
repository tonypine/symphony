defmodule SymphonyElixirWeb.AgentChannelController do
  @moduledoc """
  The agent channel: what a host's agent (`host_agent/`) calls, apart from the control API. A host
  reaches it over the tailnet (`SymphonyElixir.Infrastructure.AgentUrl`).

      POST /agent/enrol          {token, name, agent_version?, kind?} -> {"host_id", "agent_credential"}
      POST /agent/pairing        {code, name, agent_version?, cpu_cores, memory_gb, disk_free_gb}
                                                                 -> {"host_id", "agent_credential", "vm_settings"}
      PUT  /agent/vm_settings    {cpu_cores, memory_gb, disk_gb, host_id?} (a machine) -> {"vm_settings"}
      GET  /agent/manifest                                       -> {"id", "projects": [{name, files, secrets, services, volumes?}], "deploys", "adopted",
                                                                     "networks", "removals", "reserved_memory_mb"} (`SymphonyElixir.Infrastructure.HostProjects`)
      GET  /agent/secrets?name=  (a secret a project names)      -> {"name", "value"}
      POST /agent/report         {status, host_manifest_id, services, machine, error?, agent_version?, agent_digest?, agent_arch?,
                                  agent_started_at?, host_vm?, host_vms?, vm_check?, carries_deploys?, deploys?, adopted?,
                                  carries_undo?, carries_removals?, removals?, stopping?, usage?,
                                  usage_minutes?, vm_diagnostics?, file_storage?}
                                                                 -> {"host_id", "reported_at", "host_vm"?, "host_vms"?, "vm_settings"?, "claude_code"?, "vm_limits"?}
      POST /agent/host_vm/enrolment {agent_url?, platform?, making?, step_id?, host_id?, name?} (a machine) -> {"host_id", "set_up", "user_data"}, its yes to make the VM; 409 `keep_host_vm`
      GET  /agent/binary/:arch   (amd64, arm64, darwin-arm64, windows-amd64) -> the agent's binary
      GET  /agent/binary/:arch/sha256                           -> its SHA-256, lowercase hex (text)
      GET  /agent/runner/:tree/:platform  (linux-amd64, linux-arm64, darwin-arm64) -> the runner release's tarball
      GET  /agent/image_pull_credential?run_id=  (a run placed on the host), or ?deploy_id= (a deploy it carries out) -> {"username", "token", "set_at"}
      POST /agent/image_pull_credential/refused {run_id or deploy_id, set_at} (ghcr refused it) -> {"refused": true}
      POST /agent/readings/:id   {projects, passwords or error} -> {"taken": true}: what Symphony asked of projects a person started (`SymphonyElixir.Infrastructure.HostReading`)

      GET /agent/github_runners/:id/configuration -> {"configuration"}: what the GitHub runner Symphony has the host start begins with, once (`SymphonyElixir.GitHubRunners.Runners.configuration/3`)

  A host's report is answered with the Claude Code Symphony pins for the platform it reported
  (`claude_code`: `version`, `platform`, `sha256`; null when it reported none), which its agent
  fetches ahead of its runs and reports how it stands with (`capacity.claude_code`).

  The image pull credential is answered `409` `pull_credential_refused` once a host said ghcr
  refused it (`Infrastructure.refuse_image_pull_credential/3`): it is handed out no more until a
  person replaces it. A report that first says the pinned Claude Code is ready, or that ends the
  host's refusal of runs (its agent started since it declined a start permanently:
  `Infrastructure.run_start_refusal/1`), runs a dispatch cycle at once
  (`SymphonyElixir.Orchestrator.queue_changed/1`), so the runs it held start.

  A machine (a Windows PC's agent) pairs with the code a person typed into its setup page
  (`SymphonyElixir.Infrastructure.Pairing`: the code is in the body, never the URL, and five wrong
  ones refuse the address for 10 minutes; behind Tailscale Serve, the caller's tailnet address), reports its host VM's state, and reads back what Symphony
  knows of the VM (`host_vm`: its host, status, last report and slots used) and of its settings
  (`vm_settings`: current, wanted, failed, limits, suggested); it asks for the cloud-init user-data of
  its VM's disk when it creates or recreates it (a Mac's, `platform` `macos`, gets the provisioning
  script of a macOS guest in its place: `SymphonyElixir.Infrastructure.macos_enrolment_script/2`),
  and sends the settings a person chose on its page
  (`PUT /agent/vm_settings`, the same write as the Mac app's: `SymphonyElixir.DirectorMoves.change_host_vm_settings/3`).

  Enrolment trades the single-use token cloud-init carried for the agent's credential, and pairing
  the code; both answer it once. Every other call but the binary's needs that credential (`SymphonyElixirWeb.Plugs.AgentCredential`).
  The binary holds no secret, so it needs none: cloud-init downloads it before the agent enrols. The
  router keeps Phoenix from logging these calls' parameters (`log: false`). A refusal is
  `{"error": {"code", "message"}}`: `401` for a token that cannot enrol or a code that cannot pair
  (`429` for an address refused after wrong codes), `404` for a secret, a binary, a runner or an
  image pull credential there is none of, `422` for the rest. The image pull credential (a GitHub
  token that reads the private run image) is handed over for one pull: only for a run placed on the
  caller's host whose image is the run image, which the host pulls when it does not hold it.
  """

  use Phoenix.Controller, formats: [:json]

  alias Plug.Conn
  alias SymphonyElixir.ClaudeCode.Release
  alias SymphonyElixir.{DirectorMoves, Infrastructure, Orchestrator}
  alias SymphonyElixir.GitHubRunners.Runners
  alias SymphonyElixir.Infrastructure.{AgentBinary, HostReading, HostVm, RunnerTarball}
  alias SymphonyElixir.RemoteRuns.Places

  @token_refusals [:invalid_enrolment_token, :enrolment_token_used, :enrolment_token_expired]
  @code_refusals [:expired, :used, :unknown]
  @machine_facts ~w(name agent_version cpu_cores memory_gb disk_free_gb)

  @spec enrol(Conn.t(), map()) :: Conn.t()
  def enrol(conn, %{"token" => token} = params) when is_binary(token) do
    case Infrastructure.enrol_host(token, Map.take(params, ~w(name agent_version kind))) do
      {:ok, %{host: host, agent_credential: credential}} -> json(conn, %{host_id: host.id, agent_credential: credential})
      {:error, reason} when reason in @token_refusals -> refuse(conn, 401, reason)
      {:error, reason} -> refuse(conn, 422, reason)
    end
  end

  def enrol(conn, _params), do: refuse(conn, 422, :missing_token)

  @spec pairing(Conn.t(), map()) :: Conn.t()
  def pairing(conn, %{"code" => code} = params) when is_binary(code) do
    case Infrastructure.pair_machine(code, Map.take(params, @machine_facts), caller_address(conn)) do
      {:ok, %{credential: credential, machine_id: machine_id}} ->
        vm_settings = Infrastructure.host_vm_settings(machine_id)
        json(conn, %{host_id: machine_id, agent_credential: credential, vm_settings: vm_settings})

      {:error, :too_many_attempts} ->
        refuse(conn, 429, :too_many_attempts)

      {:error, reason} when reason in @code_refusals ->
        refuse(conn, 401, reason)

      {:error, reason} ->
        refuse(conn, 422, reason)
    end
  end

  def pairing(conn, _params), do: refuse(conn, 422, :missing_code)

  # The machine's own address. Tailscale Serve proxies every caller from this Mac's loopback and
  # appends the caller's tailnet address to `X-Forwarded-For`: its last entry is the one Serve wrote.
  # A caller that reaches Symphony directly is its own address, whatever header it sends.
  defp caller_address(%{remote_ip: remote_ip} = conn) do
    forwarded = conn |> get_req_header("x-forwarded-for") |> Enum.flat_map(&String.split(&1, ",")) |> Enum.map(&String.trim/1)

    case {loopback?(remote_ip), List.last(forwarded)} do
      {true, address} when address not in [nil, ""] -> address
      _direct -> remote_ip |> :inet.ntoa() |> to_string()
    end
  end

  defp loopback?({127, _b, _c, _d}), do: true
  defp loopback?({0, 0, 0, 0, 0, 0, 0, 1}), do: true
  defp loopback?(_address), do: false

  @spec vm_settings(Conn.t(), map()) :: Conn.t()
  def vm_settings(%{assigns: %{host: %{kind: "machine"} = machine}} = conn, params) do
    with {:ok, host_id} <- own_vm(machine.id, params["host_id"]),
         {:ok, host} <- DirectorMoves.change_host_vm_settings(host_id, Map.take(params, ~w(cpu_cores memory_gb disk_gb)), "machine_page") do
      json(conn, %{vm_settings: Infrastructure.host_vm_settings(host.id)})
    else
      {:error, reason} -> refuse(conn, 422, reason)
    end
  end

  def vm_settings(conn, _params), do: refuse(conn, 422, :not_a_machine)

  # A page that names no VM means the machine's only one.
  defp own_vm(machine_id, nil), do: {:ok, machine_id}
  defp own_vm(machine_id, host_id), do: if(Enum.any?(Infrastructure.host_vm_views(machine_id), &(&1.host_id == host_id)), do: {:ok, host_id}, else: {:error, {:unknown_host, host_id}})

  @spec manifest(Conn.t(), map()) :: Conn.t()
  def manifest(conn, _params) do
    case Infrastructure.manifest_for_host(conn.assigns.host.id) do
      {:ok, manifest} ->
        json(
          conn,
          manifest
          |> Map.take([:id, :projects, :deploys, :adopted, :networks, :removals, :reserved_memory_mb])
          |> Map.put(:site_data, Map.get(manifest, :site_data) || [])
          |> Map.put(:pull_ahead, Map.get(manifest, :pull_ahead) || [])
        )

      {:error, reason} ->
        refuse(conn, 422, reason)
    end
  end

  @spec secret(Conn.t(), map()) :: Conn.t()
  def secret(conn, %{"name" => name, "run_id" => run_id}) when is_binary(name) and is_binary(run_id) do
    case Infrastructure.run_secret(conn.assigns.host.id, run_id, name) do
      {:ok, value} -> json(conn, %{name: name, value: value})
      {:error, :not_found} -> refuse(conn, 404, :not_found)
    end
  end

  def secret(conn, %{"name" => name}) when is_binary(name) do
    case Infrastructure.agent_secret(conn.assigns.host.id, name) do
      {:ok, value} -> json(conn, %{name: name, value: value})
      {:error, :not_found} -> refuse(conn, 404, :not_found)
    end
  end

  def secret(conn, _params), do: refuse(conn, 422, :missing_name)

  @spec report(Conn.t(), map()) :: Conn.t()
  def report(conn, params) do
    was_held = run_holds(conn.assigns.host, Infrastructure.host_capacity(conn.assigns.host.id))

    case Infrastructure.report_host(conn.assigns.host.id, params, conn.assigns.host.agent_credential_id) do
      {:ok, host} ->
        if was_held -- run_holds(host, Infrastructure.host_capacity(host.id)) != [], do: Orchestrator.queue_changed()
        answer_report(conn, host)

      {:error, reason} ->
        refuse(conn, 422, reason)
    end
  end

  # An answer Symphony can't give whole is refused, and the agent goes on as it was: it reads one with no `job_vm_keep`
  # as that the Mac keeps no job VM, and deletes its idle one. Its next report reads it again.
  defp answer_report(conn, host) do
    case machine_answer(host) do
      {:ok, answer} -> json(conn, Map.merge(run_host_answer(host), answer))
      {:error, reason} -> refuse(conn, 503, {:github_runners_unreadable, reason})
    end
  end

  # What any host that takes runs is told, a Mac whose tickets each have a VM among them.
  defp run_host_answer(host) do
    answer = %{host_id: host.id, reported_at: host.last_reported_at, claude_code: Infrastructure.claude_code_pin(host.id)}
    if limits = Infrastructure.host_limits_for_agent(host.id), do: Map.put(answer, :vm_limits, limits), else: answer
  end

  # What a machine is told besides: of its VMs, its job VM and its installer.
  defp machine_answer(%{kind: "machine"} = host) do
    with {:ok, kept} <- Runners.fetch_kept_job_vms([host.id]), do: {:ok, build_machine_answer(host, kept[host.id])}
  end

  defp machine_answer(_host), do: {:ok, %{}}

  defp build_machine_answer(host, kept_job_vms) do
    %{
      host_vm: Infrastructure.host_vm_summary(host.id),
      host_vms: Infrastructure.host_vm_views(host.id),
      vm_settings: Infrastructure.host_vm_settings(host.id),
      first_vm_deleted: HostVm.first_vm_deleted?(host),
      job_vm: Infrastructure.job_vm_settings(host.id),
      ticket_vm: Infrastructure.ticket_vm_settings(host.id),
      job_vm_keep: kept_job_vms,
      installer_sha256: installer_sha256(host)
    }
  end

  # What keeps runs from the host that its next report may end: a run held for one of them starts then.
  defp run_holds(host, capacity) do
    [
      !Release.ready_on?(capacity) && :claude_code,
      Infrastructure.run_start_refusal(host) && :refuses_runs,
      Places.low_memory(host) && :low_memory
    ]
    |> Enum.filter(& &1)
  end

  # The installer a Windows machine keeps to uninstall with; another machine has none.
  defp installer_sha256(%{agent_arch: "windows-amd64"}) do
    case AgentBinary.installer_sha256() do
      {:ok, digest} -> digest
      {:error, _not_built} -> nil
    end
  end

  defp installer_sha256(_host), do: nil

  @spec host_vm_enrolment(Conn.t(), map()) :: Conn.t()
  def host_vm_enrolment(conn, params) do
    opts = if is_binary(params["agent_url"]), do: [agent_url: params["agent_url"]], else: []
    opts = if params["platform"] == "macos", do: [{:platform, "macos"} | opts], else: opts
    asked_vm = for {field, name} <- [host_id: "host_id", name: "name"], is_binary(params[name]), do: {field, params[name]}
    opts = [making: params["making"], step_id: params["step_id"]] ++ asked_vm ++ opts

    case Infrastructure.enrol_host_vm(conn.assigns.host.id, opts) do
      {:ok, %{host: host, user_data: user_data, set_up: set_up}} -> json(conn, %{host_id: host.id, user_data: user_data, set_up: set_up, allowed: true})
      {:error, {:keep_host_vm, _sentence} = reason} -> refuse(conn, 409, reason)
      {:error, reason} -> refuse(conn, 422, reason)
    end
  end

  @spec binary(Conn.t(), map()) :: Conn.t()
  def binary(conn, %{"arch" => arch}) do
    case AgentBinary.path(arch) do
      {:ok, path} ->
        conn
        |> put_resp_content_type("application/octet-stream")
        |> send_file(200, path)

      {:error, reason} ->
        refuse(conn, 404, reason)
    end
  end

  @spec binary_sha256(Conn.t(), map()) :: Conn.t()
  def binary_sha256(conn, %{"arch" => arch}) do
    case AgentBinary.sha256(arch) do
      {:ok, digest} -> text(conn, digest)
      {:error, reason} -> refuse(conn, 404, reason)
    end
  end

  @spec runner(Conn.t(), map()) :: Conn.t()
  def runner(conn, %{"tree" => tree, "platform" => platform}) do
    case RunnerTarball.path(tree, platform) do
      {:ok, path} ->
        conn
        |> put_resp_content_type("application/gzip", nil)
        |> send_file(200, path)

      {:error, reason} ->
        refuse(conn, 404, reason)
    end
  end

  @spec image_pull_credential(Conn.t(), map()) :: Conn.t()
  def image_pull_credential(conn, %{"run_id" => run_id}) when is_binary(run_id),
    do: answer_pull_credential(conn, Infrastructure.image_pull_credential(conn.assigns.host.id, run_id))

  def image_pull_credential(conn, %{"deploy_id" => deploy_id}) when is_binary(deploy_id),
    do: answer_pull_credential(conn, Infrastructure.deploy_pull_credential(conn.assigns.host.id, deploy_id))

  def image_pull_credential(conn, _params), do: refuse(conn, 422, :missing_run_id)

  defp answer_pull_credential(conn, answer) do
    case answer do
      {:ok, credential} -> json(conn, credential)
      {:error, :pull_credential_refused} -> refuse(conn, 409, :pull_credential_refused)
      # A store that is only starting is asked again by the agent; one that can't be read fails the pull with why.
      {:error, {:pull_credential_unreadable, :secret_store_not_started} = reason} -> refuse(conn, 503, reason)
      {:error, {:pull_credential_unreadable, _why} = reason} -> refuse(conn, 409, reason)
      {:error, reason} -> refuse(conn, 404, reason)
    end
  end

  @spec refuse_image_pull_credential(Conn.t(), map()) :: Conn.t()
  def refuse_image_pull_credential(conn, %{"run_id" => run_id, "set_at" => set_at}) when is_binary(run_id) and is_binary(set_at),
    do: answer_refusal(conn, Infrastructure.refuse_image_pull_credential(conn.assigns.host.id, run_id, set_at))

  def refuse_image_pull_credential(conn, %{"deploy_id" => deploy_id, "set_at" => set_at}) when is_binary(deploy_id) and is_binary(set_at),
    do: answer_refusal(conn, Infrastructure.refuse_deploy_pull_credential(conn.assigns.host.id, deploy_id, set_at))

  def refuse_image_pull_credential(conn, _params), do: refuse(conn, 422, :missing_run_id)

  defp answer_refusal(conn, :ok), do: json(conn, %{refused: true})
  defp answer_refusal(conn, {:error, reason}), do: refuse(conn, 404, reason)

  @spec github_runner_configuration(Conn.t(), map()) :: Conn.t()
  def github_runner_configuration(conn, %{"id" => id}) do
    case Runners.configuration(conn.assigns.host.id, id) do
      {:ok, configuration} -> json(conn, %{configuration: configuration})
      {:error, :not_found} -> refuse(conn, 404, :not_found)
      {:error, {:registration, _sentence} = reason} -> refuse(conn, 502, reason)
      {:error, {:github_runners_unreadable, _why} = reason} -> refuse(conn, 503, reason)
    end
  end

  @spec answer_reading(Conn.t(), map()) :: Conn.t()
  def answer_reading(conn, %{"id" => id} = params) do
    case HostReading.answer(conn.assigns.host.id, id, Map.take(params, ~w(projects passwords error))) do
      :ok -> json(conn, %{taken: true})
      {:error, :not_found} -> refuse(conn, 404, :not_found)
    end
  end

  defp refuse(conn, status, reason) do
    code = if is_tuple(reason), do: elem(reason, 0), else: reason

    conn
    |> put_status(status)
    |> json(%{error: %{code: to_string(code), message: Infrastructure.refusal_message(reason)}})
  end
end
