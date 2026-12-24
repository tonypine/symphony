defmodule SymphonyElixir.Infrastructure.HostVmRemovalTest do
  # What Symphony and Cloudflare keep of a host VM its machine deleted, and that only that VM's goes
  # (SymphonyElixir.Infrastructure.HostVmRemoval).
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.{DeployWorld, Infrastructure}
  alias SymphonyElixir.Infrastructure.{Entity, Environment, Host, HostManifest, HostReport}
  alias SymphonyElixir.Infrastructure.{HostVm, HostVmRemoval, Secret, Store}
  alias SymphonyElixir.Infrastructure.Secrets.Store, as: Vault

  setup {Req.Test, :set_req_test_to_shared}
  setup {DeployWorld, :start}

  # The world's host as the only VM of a machine, with its tunnel, its token and its OpenTofu state.
  setup world do
    {:ok, %{host: machine}} = Infrastructure.enrol_machine("pac_owned", %{name: "studio-pc"})
    tunnel = %{"id" => "tun1", "account_id" => "a1", "domain_provider_account_id" => world.account.id}
    DeployWorld.change(world, &%{&1 | tunnels: %{"tun1" => "symphony-host-#{world.host.id}", "tun2" => "another"}})
    token = secret!("@symphony/tunnel:#{world.host.id}", %{})
    state = secret!("opentofu-state", %{})
    own = secret!("@symphony/enrolment", %{owner_id: world.host.id})
    another = secret!("@symphony/tunnel:hst_another", %{owner_id: "hst_another"})
    asked = %{"step" => "delete", "by" => "director", "at" => "2026-12-24T03:00:00Z", "id" => "vms_1", "gone_at" => "2026-12-24T03:01:00Z"}
    set!(world.host.id, %{machine_id: machine.id, vm_name: "symphony-host", tunnel: tunnel, opentofu_state_secret_id: state, recovery: asked})
    %{machine: machine, its_secrets: [token, state, own], another: another}
  end

  defp secret!(name, more) do
    secret = Entity.new(Secret, Map.merge(%{name: name}, more), DateTime.utc_now())
    {:ok, :ok, []} = Store.write(fn -> {:ok, Store.insert(Secret, secret), []} end)
    :ok = Vault.put(secret.id, "value")
    secret.id
  end

  defp set!(host_id, changes),
    do: {:ok, _host, []} = Store.write(fn -> with({:ok, host} <- Store.update(Host, host_id, changes, DateTime.utc_now()), do: {:ok, host, []}) end)

  defp stored(entity, id), do: Store.read(fn -> Store.get(entity, id) end)
  defp rows_of(entity, host_id), do: Store.read(fn -> Enum.filter(Store.all(entity), &(&1.host_id == host_id)) end)
  defp finish(world), do: HostVmRemoval.finish(world.host.id, DateTime.utc_now())

  test "its tunnel, secrets, reports, credential and row go; what is another's stays, and its machine keeps that the first VM was deleted", world do
    twin = DeployWorld.host!("twin").id
    assert {:ok, _host} = Infrastructure.authenticate_agent(world.credential)
    assert rows_of(HostReport, world.host.id) != []

    assert finish(world) == :ok
    assert stored(Host, world.host.id) == nil
    assert {rows_of(HostReport, world.host.id), rows_of(HostManifest, world.host.id)} == {[], []}
    assert DeployWorld.outside(world).tunnels == %{"tun2" => "another"}
    for id <- world.its_secrets, do: assert({stored(Secret, id), Vault.fetch(id)} == {nil, {:error, :not_found}})
    assert stored(Secret, world.another) != nil
    assert HostVm.first_vm_deleted?(stored(Host, world.machine.id))
    assert stored(Host, twin) != nil
    assert {:error, _reason} = Infrastructure.authenticate_agent(world.credential)

    assert [%{payload: %{name: "pc", host_id: host_id, machine_id: machine_id}}] = Enum.filter(Infrastructure.events(), &(&1.type == "infrastructure.host_vm_deleted"))
    assert {host_id, machine_id} == {world.host.id, world.machine.id}

    # Done twice, it is done once.
    assert finish(world) == :ok
  end

  test "nothing goes before the machine said the VM is gone, or after a failure nobody asked again of", world do
    for recovery <- [nil, %{"step" => "stop", "gone_at" => "x"}, %{"step" => "delete"}, %{"step" => "delete", "gone_at" => "x", "failed" => "Cloudflare refused"}] do
      set!(world.host.id, %{recovery: recovery})
      assert finish(world) == :ok
      assert stored(Host, world.host.id) != nil
    end
  end

  test "another VM's deletion says nothing of the machine's first", world do
    set!(world.host.id, %{vm_name: "linux-2", tunnel: nil})
    assert finish(world) == :ok
    refute HostVm.first_vm_deleted?(stored(Host, world.machine.id))
    assert map_size(DeployWorld.outside(world).tunnels) == 2
  end

  test "what Cloudflare refuses keeps the row, in its words, and asking again does what is left without the machine", world do
    set!(world.machine.id, %{last_report: %{"host_vms" => [], "deletes_vms" => true}})
    DeployWorld.refuse(world, "DELETE", "/accounts/a1/cfd_tunnel/tun1", 403)
    assert {:error, sentence} = finish(world)
    assert sentence =~ "403"
    host = stored(Host, world.host.id)
    assert %{"failed" => ^sentence, "gone_at" => _at} = host.recovery
    assert Infrastructure.host_status(host) == "Delete failed"
    assert Enum.any?(Infrastructure.events(), &(&1.type == "infrastructure.host_vm_step_failed" and &1.payload.error == sentence))
    for id <- world.its_secrets, do: assert(stored(Secret, id) != nil)

    # The machine goes on saying the VM is gone: what failed stays said until a person asks again.
    said = %{"host_id" => host.id, "name" => "symphony-host", "state" => "Deleted", "deleted" => true}
    {:ok, _machine} = Infrastructure.report_host(world.machine.id, %{"status" => "live", "host_vms" => [said], "deletes_vms" => true})
    assert stored(Host, host.id).recovery == host.recovery

    DeployWorld.refuse(world, "DELETE", "/accounts/a1/cfd_tunnel/tun1", nil)
    {:ok, :ok, []} = Store.write(fn -> {:ok, Store.delete(Environment, world.environment_id), []} end)
    {:ok, _host} = Infrastructure.delete_host_vm(host.id, "Tony", [], Infrastructure.delete_offer(host).digest)
    assert Enum.find_value(1..300, fn _ -> stored(Host, host.id) == nil || (Process.sleep(10) && nil) end)
    assert {:ok, []} = Infrastructure.CommandStream.connect(world.machine.id, nil)
    assert DeployWorld.outside(world).tunnels == %{"tun2" => "another"}
  end

  test "a domain account whose credential is gone is said; one that is gone from Symphony leaves the tunnel at Cloudflare", world do
    :ok = Vault.delete(world.account.credential_secret_id)
    assert finish(world) == {:error, "The domain's account has no credential."}

    set!(world.host.id, %{tunnel: %{"id" => "tun1", "account_id" => "a1"}, recovery: %{"step" => "delete", "gone_at" => "x"}})
    log = capture_log(fn -> assert finish(world) == :ok end)
    assert log =~ "The Cloudflare tunnel of a deleted host VM was left at Cloudflare: its account is no longer Symphony's tunnel=tun1"
    assert stored(Host, world.host.id) == nil
  end

  test "a tunnel whose making was cut short goes by its name, if it is there", world do
    making = fn name -> %{"making" => name, "account_id" => "a1", "domain_provider_account_id" => world.account.id} end
    set!(world.host.id, %{tunnel: making.("symphony-host-#{world.host.id}")})
    assert finish(world) == :ok
    assert DeployWorld.outside(world).tunnels == %{"tun2" => "another"}

    {:ok, %{host: machine}} = Infrastructure.enrol_machine("pac_owned", %{name: "other-pc"})
    host = DeployWorld.host!("never-made")
    set!(host.id, %{machine_id: machine.id, vm_name: "web", tunnel: making.("symphony-host-#{host.id}"), recovery: %{"step" => "delete", "gone_at" => "x"}})
    assert HostVmRemoval.finish(host.id, DateTime.utc_now()) == :ok
    assert DeployWorld.outside(world).tunnels == %{"tun2" => "another"}
  end
end
