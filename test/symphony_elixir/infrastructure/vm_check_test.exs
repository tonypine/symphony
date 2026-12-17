defmodule SymphonyElixir.Infrastructure.VmCheckTest do
  # A new VM takes work once its checks pass (SymphonyElixir.Infrastructure.VmCheck).
  use ExUnit.Case, async: true

  alias SymphonyElixir.Infrastructure
  alias SymphonyElixir.Infrastructure.VmCheck

  test "what a report says of its checks, and what does not read as one" do
    assert VmCheck.read_report(%{"state" => "running"}) == %{"state" => "running"}
    assert VmCheck.read_report(%{state: "passed", failed: "old"}) == %{"state" => "passed"}
    assert VmCheck.read_report(%{"state" => "failed", "failed" => "A container can't be started"}) == %{"state" => "failed", "failed" => "A container can't be started"}
    assert VmCheck.read_report(%{"state" => "failed"}) == %{"state" => "failed", "failed" => "The VM did not say which"}
    for other <- [nil, "passed", %{}, %{"state" => "well"}], do: assert(VmCheck.read_report(other) == nil)
  end

  test "a VM being checked, or that failed, refuses work and says why; any other does not" do
    host = fn vm_check -> %{name: "mac-1", last_report: if(vm_check, do: %{"vm_check" => vm_check}, else: %{})} end
    running = host.(%{"state" => "running"})
    failed = host.(%{"state" => "failed", "failed" => "A container can't be started"})

    assert VmCheck.status(running) == "Checking VM"
    assert Infrastructure.run_start_refusal(running) == "mac-1 is a new VM being checked: it takes work once its checks pass."
    assert VmCheck.status(failed) == "Check failed: A container can't be started"
    assert Infrastructure.run_start_refusal(failed) == "mac-1 failed a new VM's checks: A container can't be started. They run again every few minutes."

    for host <- [host.(%{"state" => "passed"}), host.(nil), %{name: "old", last_report: nil}] do
      assert VmCheck.status(host) == nil
      assert Infrastructure.run_start_refusal(host) == nil
    end
  end
end
