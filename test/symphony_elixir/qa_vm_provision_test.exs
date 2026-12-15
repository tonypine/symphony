defmodule SymphonyElixir.QaVmProvisionTest do
  use ExUnit.Case, async: true

  @script Path.expand("../../scripts/qa-vm/provision.sh", __DIR__)

  # Desktop end-to-end suites and QA passes run as symphony-desktop outside the sandbox's profile, so its
  # network is held by pf: out only on the loopback, where the host agent's egress proxy listens. The
  # loopback pass keeps no state, so a server symphony-desktop runs there answers.
  test "symphony-desktop's pf rules let it out only on the loopback" do
    assert {rules, 0} = System.cmd("sh", [@script, "--desktop-pf-rules"])

    assert rules ==
             """
             pass out quick on lo0 all no state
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

  # The host agent's runners and its runtime cache run the mise at /opt/homebrew/bin/mise, so the host
  # has it whether or not the adapter's Node was installed.
  test "mise is installed at the path the host agent runs it from" do
    script = File.read!(@script)

    assert script =~ ~s(if [ -x /opt/homebrew/bin/mise ]; then\n    note_skipped mise "present"\n  else\n    "$brew" install --quiet mise)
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

  # ssh joins the remote command's words with spaces and the VM's shell splits them again, so an
  # empty word is lost. The stub ssh does the same, then runs the script on the "VM" with a home
  # that holds a private key: the remote side stops at its push-credential guard (exit 3), after
  # its argument check (exit 2) and before it changes anything.
  test "every mode's arguments reach the VM through ssh's join" do
    for mode <- [[], ["--appium-mac2"], ["--go-version", "1.26.1"], ["--record-grant", "screen-capture"]] do
      {remote, _status} = through_stub_ssh(mode ++ ["admin@vm"])

      assert remote =~ "refused: this QA VM has a private key ~/.ssh/id_test", "#{inspect(mode)}: #{remote}"
      assert remote =~ "remote exit 3"
    end
  end

  test "a recorded grant stays true when the TCC database can no longer be read" do
    assert merged_grants(~s({"accessibility":true,"automation-mode":true}), ["accessibility", "unknown", "SIP"]) ==
             %{"accessibility" => true, "automation-mode" => true}

    assert merged_grants(~s({"screen-capture":false}), ["screen-capture", "unknown", "SIP"]) ==
             %{"screen-capture" => %{"unknown" => "SIP"}}

    assert merged_grants(~s({"screen-capture":true}), ["screen-capture", "false"]) == %{"screen-capture" => false}
    assert merged_grants("", ["automation-mode", "true"]) == %{"automation-mode" => true}
  end

  defp through_stub_ssh(arguments) do
    root = Path.join(System.tmp_dir!(), "provision-ssh-#{System.unique_integer([:positive])}")
    bin = Path.join(root, "bin")
    home = Path.join(root, "home")
    log = Path.join(root, "remote.log")
    File.mkdir_p!(bin)
    File.mkdir_p!(Path.join(home, ".ssh"))
    File.write!(Path.join(home, ".ssh/id_test"), "")

    File.write!(Path.join(bin, "ssh"), """
    #!/bin/sh
    while [ "$1" = -o ]; do shift 2; done
    shift
    case "$1" in
      /bin/sh) HOME="#{home}" SSH_AUTH_SOCK= /bin/sh -c "$*" >>"#{log}" 2>&1; echo "remote exit $?" >>"#{log}" ;;
    esac
    exit 0
    """)

    File.chmod!(Path.join(bin, "ssh"), 0o755)

    try do
      {_out, status} =
        System.cmd("sh", [@script | arguments], env: [{"PATH", "#{bin}:#{System.get_env("PATH")}"}], stderr_to_stdout: true)

      {File.read!(log), status}
    after
      File.rm_rf!(root)
    end
  end

  defp merged_grants(current, arguments) do
    file = Path.join(System.tmp_dir!(), "grants-#{System.unique_integer([:positive])}.json")
    File.write!(file, current)

    try do
      {merged, 0} = System.cmd("sh", ["-c", ~s(f=$1; shift; sh "$0" --merged-grants "$@" < "$f"), @script, file | arguments])
      Jason.decode!(merged)
    after
      File.rm(file)
    end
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
