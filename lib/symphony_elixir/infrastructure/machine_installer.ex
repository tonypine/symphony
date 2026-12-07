defmodule SymphonyElixir.Infrastructure.MachineInstaller do
  @moduledoc """
  How a Windows machine joins: the one hand step. A person opens PowerShell as administrator and
  runs the command Settings › Infrastructure shows (`command/2`, minted with an enrolment token). It
  fetches the installer this module holds from the agent channel (`GET /agent/install/windows`, no
  credential: it holds no secret) and runs it with the channel's address and the token.

  The installer enables Hyper-V, installs `qemu-img` (Ubuntu's cloud image becomes a disk Hyper-V
  reads), downloads the agent (`/agent/binary/windows-amd64`), writes the address and the token
  into `C:\\ProgramData\\Symphony\\agent` (SYSTEM and administrators only), installs the agent as the
  `symphony-agent` service (automatic start, restarted on failure), and starts its tray icon at
  every login. From then on the agent enrols as a machine and owns its host VM
  (`SymphonyElixir.Infrastructure.HostVm`).
  """

  @script ~S"""
  # Installs the Symphony agent on this Windows machine, once, in PowerShell opened as administrator.
  # Symphony shows the command that runs it, with its agent channel's address and a single-use
  # enrolment token. The agent then runs as the symphony-agent service and owns this machine's host
  # VM; its tray icon starts at every login.
  param(
    [Parameter(Mandatory = $true)][string]$AgentUrl,
    [Parameter(Mandatory = $true)][string]$Token
  )
  $ErrorActionPreference = 'Stop'
  $Principal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
  if (-not $Principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    throw 'Run this in PowerShell opened as administrator.'
  }

  $AgentUrl = $AgentUrl.TrimEnd('/')
  $ProgramDir = Join-Path $env:ProgramFiles 'Symphony'
  $DataDir = Join-Path $env:ProgramData 'Symphony\agent'
  $Agent = Join-Path $ProgramDir 'symphony-agent.exe'
  New-Item -ItemType Directory -Force -Path $ProgramDir, $DataDir | Out-Null
  # The data folder holds the token, then the agent's credential: SYSTEM and administrators only.
  icacls $DataDir /inheritance:r /grant:r 'SYSTEM:(OI)(CI)F' 'Administrators:(OI)(CI)F' | Out-Null

  # 1. Hyper-V holds the host VM. Enabling it needs a restart; the service starts by itself after it.
  $RestartNeeded = $false
  if ((Get-WindowsOptionalFeature -Online -FeatureName Microsoft-Hyper-V-All).State -ne 'Enabled') {
    Enable-WindowsOptionalFeature -Online -FeatureName Microsoft-Hyper-V-All -All -NoRestart | Out-Null
    $RestartNeeded = $true
  }

  # 2. qemu-img turns Ubuntu's cloud image into a disk Hyper-V reads.
  if (-not (Test-Path 'C:\Program Files\qemu\qemu-img.exe')) {
    winget install --source winget --id SoftwareFreedomConservancy.QEMU -e --silent --accept-source-agreements --accept-package-agreements
  }

  # 3. The agent, its channel's address and the token it enrols with.
  $Service = Get-Service -Name 'symphony-agent' -ErrorAction SilentlyContinue
  if ($Service) { Stop-Service -Name 'symphony-agent' -Force }
  Invoke-WebRequest -UseBasicParsing -Uri "$AgentUrl/binary/windows-amd64" -OutFile $Agent
  Set-Content -Path (Join-Path $DataDir 'url') -Value $AgentUrl -NoNewline
  Set-Content -Path (Join-Path $DataDir 'enrolment-token') -Value $Token -NoNewline

  # 4. The service starts with Windows, and again 10 seconds after any failure.
  if (-not $Service) {
    New-Service -Name 'symphony-agent' -DisplayName 'Symphony agent' -BinaryPathName "`"$Agent`"" -StartupType Automatic | Out-Null
  }
  sc.exe failure symphony-agent reset= 86400 actions= restart/10000/restart/10000/restart/10000 | Out-Null

  # 5. The tray icon starts at every user's login.
  Set-ItemProperty -Path 'HKLM:\Software\Microsoft\Windows\CurrentVersion\Run' -Name 'Symphony agent' -Value "`"$Agent`" tray"

  if ($RestartNeeded) {
    Write-Host 'Hyper-V is enabled. Restart Windows: the agent starts by itself and builds the host VM.'
  } else {
    Start-Service -Name 'symphony-agent'
    Start-Process -FilePath $Agent -ArgumentList 'tray'
    Write-Host 'The Symphony agent is running: it enrols with Symphony and builds the host VM.'
  }
  """

  @doc "The installer `GET /agent/install/windows` serves: a PowerShell script taking `-AgentUrl` and `-Token`."
  @spec script() :: String.t()
  def script, do: @script

  @doc """
  The command a person runs once, in PowerShell as administrator, to install the agent on a Windows
  machine: it fetches the installer from `agent_url` and runs it with `token`.
  """
  @spec command(String.t(), String.t()) :: String.t()
  def command(agent_url, token) when is_binary(agent_url) and is_binary(token) do
    "& ([scriptblock]::Create((Invoke-RestMethod #{single_quoted(agent_url <> "/install/windows")}))) -AgentUrl #{single_quoted(agent_url)} -Token #{single_quoted(token)}"
  end

  # A PowerShell single-quoted string: a quote inside is doubled.
  defp single_quoted(text), do: "'" <> String.replace(text, "'", "''") <> "'"
end
