defmodule SymphonyElixir.Infrastructure.MachineInstallerTest do
  # The Windows installer is text: written and checked here, never run.
  use ExUnit.Case, async: true

  alias SymphonyElixir.Infrastructure.MachineInstaller

  test "the command fetches the installer from the channel and runs it with the address and the token" do
    assert MachineInstaller.command("https://mac.tailnet.ts.net/agent", "sec_1.abc") ==
             "& ([scriptblock]::Create((Invoke-RestMethod 'https://mac.tailnet.ts.net/agent/install/windows'))) " <>
               "-AgentUrl 'https://mac.tailnet.ts.net/agent' -Token 'sec_1.abc'"

    assert MachineInstaller.command("http://h/a'b", "t") =~ "-AgentUrl 'http://h/a''b'"
  end

  test "the installer enables Hyper-V, installs qemu-img, the agent as a service restarted on failure, and the tray at login" do
    script = MachineInstaller.script()

    for line <- [
          "[Parameter(Mandatory = $true)][string]$AgentUrl",
          "IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)",
          "Enable-WindowsOptionalFeature -Online -FeatureName Microsoft-Hyper-V-All -All -NoRestart",
          "winget install --source winget --id SoftwareFreedomConservancy.QEMU",
          ~S("$AgentUrl/binary/windows-amd64"),
          "icacls $DataDir /inheritance:r",
          "Set-Content -Path (Join-Path $DataDir 'enrolment-token') -Value $Token -NoNewline",
          "-StartupType Automatic",
          "sc.exe failure symphony-agent reset= 86400 actions= restart/10000",
          ~S(-Name 'Symphony agent' -Value "`"$Agent`" tray")
        ] do
      assert script =~ line, line
    end

    refute script =~ "Default Switch"
  end
end
