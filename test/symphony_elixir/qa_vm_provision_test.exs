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
end
