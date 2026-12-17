defmodule SymphonyElixir.Infrastructure.DeployRunnerTest do
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.DeployWorld
  alias SymphonyElixir.Infrastructure.{Deploy, DeployRunner, Store}

  setup {Req.Test, :set_req_test_to_shared}
  setup {DeployWorld, :start}

  test "a runner started over a running deploy, as after a restart, takes it to live as its host reports", world do
    deploy = DeployWorld.start!(world)
    runner = start_supervised!({DeployRunner, name: __MODULE__.Runner, interval_ms: 5})
    eventually(fn -> DeployWorld.deploy(deploy.id).stage == "host" end)
    stop_supervised!(DeployRunner)
    refute Process.alive?(runner)

    start_supervised!({DeployRunner, name: __MODULE__.Runner, interval_ms: 5})

    eventually(fn ->
      DeployWorld.report!(world.host, %{"deploys" => [DeployWorld.said(deploy, "started")], "services_age_ms" => 0})
      DeployWorld.deploy(deploy.id).state == "live"
    end)
  end

  test "woken, it moves a deploy on; one whose defect raises is said in the log and tried again", world do
    runner = start_supervised!({DeployRunner, name: __MODULE__.Runner, interval_ms: 60_000})
    deploy = DeployWorld.start!(world)
    {:ok, _broken, []} = Store.write(fn -> with({:ok, deploy} <- Store.update(Deploy, deploy.id, %{plan: nil}, DateTime.utc_now()), do: {:ok, deploy, []}) end)

    log =
      capture_log(fn ->
        assert DeployRunner.wake(runner) == :ok
        assert %{timer: timer} = :sys.get_state(runner)
        assert is_reference(timer)
      end)

    assert log =~ "Deploy could not be moved on deploy_id=#{deploy.id} reason="
    {:ok, _mended, []} = Store.write(fn -> with({:ok, mended} <- Store.update(Deploy, deploy.id, %{plan: deploy.plan}, DateTime.utc_now()), do: {:ok, mended, []}) end)
    send(runner, :run)
    _state = :sys.get_state(runner)
    assert DeployWorld.deploy(deploy.id).stage == "host"
  end

  test "a host's report has its addresses looked at, once for all that came meanwhile; a defect of it stops nothing", world do
    live = DeployWorld.finish!(world, DeployWorld.start!(world))
    runner = start_supervised!({DeployRunner, name: __MODULE__.Runner, check_interval_ms: 60_000})
    _started = :sys.get_state(runner)
    asked = fn -> Enum.count(DeployWorld.outside(world).calls, &match?({"GET", "/accounts/a1/cfd_tunnel/tun1/configurations"}, &1)) end
    at_start = asked.()
    DeployRunner.keep_addresses(runner, world.host.id)
    _checked = :sys.get_state(runner)
    assert asked.() == at_start
    stop_supervised!(DeployRunner)

    runner = start_supervised!({DeployRunner, name: __MODULE__.Runner, check_interval_ms: 0})
    _started = :sys.get_state(runner)
    DeployRunner.keep_addresses(runner, world.host.id)
    _checked = :sys.get_state(runner)
    assert asked.() == at_start + 2

    {:ok, _broken, []} = Store.write(fn -> with({:ok, deploy} <- Store.update(Deploy, live.id, %{address_check: "broken"}, DateTime.utc_now()), do: {:ok, deploy, []}) end)

    log =
      capture_log(fn ->
        DeployRunner.keep_addresses(runner, world.host.id)
        _checked = :sys.get_state(runner)
      end)

    assert log =~ "Addresses could not be checked host_id=#{world.host.id} reason="
  end
end
