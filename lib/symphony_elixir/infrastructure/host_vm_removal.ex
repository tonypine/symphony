defmodule SymphonyElixir.Infrastructure.HostVmRemoval do
  @moduledoc """
  Takes away what Symphony and Cloudflare keep of a host VM a person deleted, once its machine said the VM is gone
  (`recovery["gone_at"]`, `SymphonyElixir.Infrastructure.HostVm.delete/5`): the VM's Cloudflare tunnel, then in one
  transaction its secrets (enrolment tokens, its tunnel's token, its OpenTofu state), its reports and manifests, and last
  its row, whose agent's credential goes with it. A machine whose first VM it was keeps that it was deleted
  (`HostVm.first_vm_deleted/1`) from that same transaction on.

  What Cloudflare refuses or does not answer is `recovery["failed"]` on the row, which then stays: a person asks again, and
  only what is left is done. A Symphony that stopped in between goes on at the machine's next report. The runs, deploys and
  events of the VM stay as they were: they are history, and name it.
  """

  require Logger

  alias SymphonyElixir.Infrastructure
  alias SymphonyElixir.Infrastructure.{Address, DomainProviderAccount, Host, HostManifest, HostProjects}
  alias SymphonyElixir.Infrastructure.Drivers.Cloudflare
  alias SymphonyElixir.Infrastructure.{HostReport, HostVm, HostVmReports, Secret, Store, VmUsage}
  alias SymphonyElixir.Infrastructure.Secrets.Store, as: Vault
  alias SymphonyElixir.TicketEvents

  @doc "Runs `finish/2` for host `host_id` in a task of its own: Cloudflare may take a while."
  @spec start(String.t()) :: :ok
  def start(host_id) when is_binary(host_id) do
    removal = fn -> finish(host_id, DateTime.utc_now()) end
    {:ok, _task} = Task.Supervisor.start_child(SymphonyElixir.TaskSupervisor, removal)
    :ok
  end

  @doc """
  Takes away what is left of host VM `host_id`, which its machine deleted. Nothing for a host that is gone already, or
  that its machine has not said it deleted.
  """
  @spec finish(String.t(), DateTime.t()) :: :ok | {:error, String.t()}
  def finish(host_id, %DateTime{} = now) when is_binary(host_id) do
    # One at a time per host: each report of its machine asks for it until the row is gone.
    :global.trans({{__MODULE__, host_id}, self()}, fn -> host_id |> deleted_host() |> finish_now(now) end)
  end

  defp deleted_host(host_id) do
    case Store.read(fn -> Store.get(Host, host_id) end) do
      %{recovery: %{"step" => "delete", "gone_at" => _at} = recovery} = host when not is_map_key(recovery, "failed") -> host
      _gone_or_not_deleted -> nil
    end
  end

  defp finish_now(nil, _now), do: :ok

  defp finish_now(host, now) do
    case delete_tunnel(Map.get(host, :tunnel)) do
      :ok -> forget(host, now)
      {:error, why} -> record_failure(host, why, now)
    end
  end

  defp delete_tunnel(%{"account_id" => account_id} = tunnel) do
    with {:ok, input} <- access(tunnel["domain_provider_account_id"]),
         {:ok, tunnel_id} <- tunnel_id(input, account_id, tunnel),
         :ok <- if(tunnel_id, do: Cloudflare.delete_tunnel(input, account_id, tunnel_id), else: :ok) do
      :ok
    else
      :account_removed ->
        Logger.warning("The Cloudflare tunnel of a deleted host VM was left at Cloudflare: its account is no longer Symphony's tunnel=#{tunnel["id"] || tunnel["making"]}")
        :ok

      {:error, reason} ->
        {:error, Infrastructure.refusal_message(reason)}

      {_refused_or_unanswered, sentence} ->
        {:error, sentence}
    end
  end

  defp delete_tunnel(_none), do: :ok

  # With its account gone from Symphony nothing can be asked of Cloudflare, now or later.
  defp access(account_id) do
    if is_binary(account_id) and Store.read(fn -> Store.get(DomainProviderAccount, account_id) end),
      do: Infrastructure.domain_account_access(account_id),
      else: :account_removed
  end

  # One whose making was cut short may be there under its name.
  defp tunnel_id(_input, _account_id, %{"id" => id}), do: {:ok, id}
  defp tunnel_id(input, account_id, %{"making" => name}), do: Cloudflare.find_tunnel(input, account_id, name)

  defp forget(host, now) do
    {:ok, secret_ids, _events} = Store.write(fn -> erase(host, now) end)
    Enum.each(secret_ids, &Vault.delete/1)
    :ok = Address.host_removed(host.id)
    Logger.info("Deleted host VM #{host.name}: host_id=#{host.id} machine_id=#{host.machine_id}")
    :ok
  end

  defp erase(host, now) do
    secret_ids = for secret <- Store.all(Secret), its_own?(secret, host), do: secret.id
    Enum.each(secret_ids, &(:ok = Store.delete(Secret, &1)))
    :ok = Store.erase(HostReport, &(&1.host_id == host.id))
    :ok = Store.erase(HostManifest, &(&1.host_id == host.id))
    :ok = VmUsage.host_deleted(host.id)
    :ok = Store.delete(Host, host.id)
    if HostVmReports.name_of(host) == HostVmReports.first_name(), do: {:ok, _machine} = Store.update(Host, host.machine_id, HostVm.first_vm_deleted(now), now)
    {:ok, secret_ids, [event("infrastructure.host_vm_deleted", %{host_id: host.id, machine_id: host.machine_id, name: host.name}, now)]}
  end

  defp its_own?(secret, host), do: secret.owner_id == host.id or secret.name == HostProjects.tunnel_secret(host.id) or secret.id == Map.get(host, :opentofu_state_secret_id)

  defp record_failure(host, why, now) do
    failed = Map.put(host.recovery, "failed", why)
    payload = %{host_id: host.id, machine_id: host.machine_id, step: "delete", error: why}

    {:ok, _host, _events} =
      Store.write(fn ->
        {:ok, host} = Store.update(Host, host.id, %{recovery: failed}, now)
        {:ok, host, [event("infrastructure.host_vm_step_failed", payload, now)]}
      end)

    {:error, why}
  end

  defp event(type, payload, now) do
    {repo_key, issue_id} = TicketEvents.stream(:infrastructure)
    {:ok, event} = TicketEvents.build(repo_key, issue_id, type, payload, at: now)
    event
  end
end
