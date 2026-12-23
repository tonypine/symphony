defmodule SymphonyElixir.RemoteRuns.HostFaultsTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.QaVerification
  alias SymphonyElixir.RemoteRuns.HostFaults

  @held "Symphony server could not start: port 8090, which its server needs, is held by beam.smp, pid 60263, process group 60263, user symphony-run-symphony-SY-46"

  defp port_fault, do: %{"kind" => "port", "product" => "Symphony server", "detail" => @held}
  defp adapter_fault, do: %{"kind" => "adapter", "product" => "Symphony.app", "detail" => "the adapter closed its stream"}
  defp app_fault, do: %{"kind" => "app", "product" => "Symphony server", "detail" => "exited with status 1"}

  test "a held port names the port and the process holding it, and never says adapter_gone" do
    assert %{reason: reason, cause: cause, needs_person: false} = HostFaults.block([port_fault()])
    assert reason =~ "port 8090"
    assert reason =~ "beam.smp, pid 60263"
    refute reason =~ "adapter_gone"
    assert cause == {:qa_host_fault, "port", "Symphony server", @held}
  end

  test "an adapter whose Node the host lacks is Symphony's host fault naming that Node, never the change's build failure" do
    detail = "the host could not start the adapter (502): starting adapter web-playwright: the run image has no Node 24 for the adapter web-playwright (looked under /opt/mise/installs/node)"
    fault = %{"kind" => "adapter", "product" => "site", "detail" => detail}

    assert %{cause: {:qa_host_fault, "adapter", "site", ^detail}, needs_person: false, reason: reason} = HostFaults.block([fault])
    assert reason =~ "no Node 24"
    refute reason =~ "adapter_fault"
    assert HostFaults.build_failure([fault]) == nil
  end

  test "a held port leads an adapter's fault and an app's, which it caused; a person's grant still comes first" do
    assert %{cause: {:qa_host_fault, "port", _product, _detail}} = HostFaults.block([adapter_fault(), app_fault(), port_fault()])

    grant = %{"kind" => "grant", "product" => "Symphony.app", "detail" => "no screen recording", "grant" => "screen_recording"}
    assert %{cause: {:qa_host_grant, "screen_recording", _product, _detail}} = HostFaults.block([port_fault(), grant])
  end

  test "a place Symphony could not put the app on is its fault, with what was expected and what shows" do
    fault = %{"kind" => "place", "product" => "mac-app", "detail" => "place_not_shown: `ticket` was opened. The app is on `home`."}
    assert %{reason: reason, cause: {:qa_host_fault, "place", "mac-app", _detail}, needs_person: false} = HostFaults.block([fault])
    assert reason =~ "Symphony could not put mac-app on the place a QA check starts from: place_not_shown: `ticket` was opened."
  end

  test "an app left running is Symphony's fault, named, and gives way to any other" do
    left = %{"kind" => "not_closed", "product" => "mac-app", "detail" => "on its host, Symphony (pid 7) still running"}
    assert %{reason: reason, cause: {:qa_host_fault, "not_closed", "mac-app", _detail}, needs_person: false} = HostFaults.block([left])
    assert reason == "an app the QA pass started on its host is still running (mac-app): on its host, Symphony (pid 7) still running"
    assert %{cause: {:qa_host_app_failed, _product, _detail}} = HostFaults.block([left, app_fault()])
  end

  describe "the block of a pass whose host held a port" do
    test "leads even a block that names its own cause, such as a failed Build the app step, with the step's account beside it" do
      fault = HostFaults.block([adapter_fault(), port_fault()])
      outcome = %{verdict: :blocked, reason: "Build the app failed: adapter_fault: the adapter closed its stream", cause: {:qa_step_failed, "Build the app"}}

      blocked = QaVerification.with_host_fault(outcome, fault)
      assert %{verdict: :blocked, reason: reason, cause: {:qa_host_fault, "port", _product, _detail}} = blocked
      assert String.starts_with?(reason, "a port on the QA host was still held")
      assert reason =~ "(the QA agent: Build the app failed: adapter_fault: the adapter closed its stream)"
    end

    test "leaves a block that needs a person as it is, and another fault leaves a block with its own cause as it is" do
      person = %{verdict: :blocked, reason: "no device", needs_person: true, cause: {:qa_needs_device, "iPhone"}}
      assert QaVerification.with_host_fault(person, HostFaults.block([port_fault()])) == person

      own = %{verdict: :blocked, reason: "Build the app failed", cause: {:qa_step_failed, "Build the app"}}
      assert QaVerification.with_host_fault(own, HostFaults.block([adapter_fault()])) == own
    end
  end
end
