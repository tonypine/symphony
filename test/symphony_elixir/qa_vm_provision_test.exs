defmodule SymphonyElixir.QaVmProvisionTest do
  use ExUnit.Case, async: true

  @script Path.expand("../../scripts/qa-vm/provision.sh", __DIR__)

  # Desktop end-to-end suites and QA passes run as symphony-desktop outside the sandbox's profile, so its
  # network is held by pf: out only on the loopback, where the host agent's egress proxy listens.
  test "symphony-desktop's pf rules let it out only on the loopback" do
    assert {rules, 0} = System.cmd("sh", [@script, "--desktop-pf-rules"])

    assert rules ==
             """
             pass out quick on lo0 proto { tcp udp } from any to any user symphony-desktop
             block return out quick proto { tcp udp } from any to any user symphony-desktop
             """

    assert {_usage, 2} = System.cmd("sh", [@script, "--desktop-pf-rules", "extra"], stderr_to_stdout: true)
  end

  test "the anchor is loaded at every boot from the system's com.apple anchor" do
    script = File.read!(@script)

    assert script =~ "anchor=com.apple/symphony.desktop"
    assert script =~ "/sbin/pfctl -a $anchor -f $rules &amp;&amp; /sbin/pfctl -E"
    assert script =~ "<key>RunAtLoad</key><true/>"
  end

  # The grant names one build of WebDriverAgentMac, so the host builds it once from the Mac2 driver
  # the macOS adapter pins, at the path the adapter reads it from.
  test "WebDriverAgentMac is built from the Mac2 driver the macOS adapter pins, where the adapter reads it" do
    adapter = Path.expand("../../adapters/macos-appium", __DIR__)
    version = Jason.decode!(File.read!(Path.join(adapter, "package.json")))["dependencies"]["appium-mac2-driver"]

    assert File.read!(@script) =~ "mac2_version=#{version}\n"
    assert File.read!(Path.join(adapter, "lib/host.mjs")) =~ ~s(WDA_ROOT = "/opt/symphony/wda-mac/#{version}")
    assert {_usage, 2} = System.cmd("sh", [@script, "--appium-mac2"], stderr_to_stdout: true)
  end

  # automationmodetool prints its state in capitals on some releases, in lowercase on others.
  test "Automation Mode needs no password when the tool says so, in either case" do
    free = [
      "Automation Mode is disabled.\nThis device DOES NOT REQUIRE user authentication to enable Automation Mode.\n",
      "Automation Mode is disabled.\nThis device does not require user authentication to enable Automation Mode.\n",
      "Automation Mode is ENABLED.\n"
    ]

    for answer <- free do
      assert {_out, 0} = automation_mode_free(answer)
    end

    assert {_out, 1} = automation_mode_free("Automation Mode is disabled.\nThis device REQUIRES user authentication to enable Automation Mode.\n")
  end

  test "a grant given by hand is recorded only under a grant's name, on a host" do
    assert {_usage, 2} = System.cmd("sh", [@script, "--record-grant", "accessibility"], stderr_to_stdout: true)
    assert {error, 2} = System.cmd("sh", [@script, "--record-grant", "camera", "admin@vm"], stderr_to_stdout: true)
    assert error =~ "--record-grant takes accessibility, screen-capture or automation-mode"
  end

  test "the adapter's grants are recorded as known or unknown, never overwritten whole" do
    script = File.read!(@script)

    assert script =~ "for grant in accessibility screen-capture; do"
    assert script =~ "kTCCServiceScreenCapture"
    assert script =~ ~s(grants[grant] = state === "unknown" ? { unknown: reason } : state === "true";)
    tcc_grant = script |> String.split("\ntcc_grant() {") |> Enum.at(1) |> String.split("\n}\n") |> hd()
    refute tcc_grant =~ "2>/dev/null", "a TCC database that can't be read is told apart from a missing grant"
  end

  defp automation_mode_free(answer) do
    file = Path.join(System.tmp_dir!(), "automation-mode-#{System.unique_integer([:positive])}.txt")
    File.write!(file, answer)

    try do
      System.cmd("sh", ["-c", ~s(sh "$0" --automation-mode-free < "$1"), @script, file])
    after
      File.rm(file)
    end
  end
end
