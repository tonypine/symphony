// Package installer is what symphony-agent-installer does on a Windows machine, decided here on
// every platform: it reads Symphony's agent channel address from its own file (Symphony's /join
// page serves the installer with the address after the program: the address, its length in 4
// bytes, big endian, and AddressMarker), and installs the agent with Script, run as administrator.
// The script holds no secret: the machine pairs afterwards, with the code a person types in the
// installer's window, which sends it through the agent's setup page (SetupURL).
package installer

import (
	"encoding/base64"
	"encoding/binary"
	"errors"
	"fmt"
	"io"
	"net/url"
	"os"
	"strings"
	"unicode/utf16"

	"github.com/tonypine/symphony/host_agent/internal/status"
)

// AddressMarker ends the installer Symphony serves.
const AddressMarker = "SYMPHONY-ADDRESS"

// SetupURL is the agent's setup page, opened once the agent runs.
const SetupURL = "http://" + status.Address + "/setup"

// maxAddress is the longest address the installer takes.
const maxAddress = 2048

// ErrNoAddress is an installer that was not downloaded from Symphony: no address follows it.
var ErrNoAddress = errors.New("this installer holds no Symphony address: download it again from Symphony's /join page")

// ReadAddress is the agent channel's address that follows the installer at path.
func ReadAddress(path string) (string, error) {
	file, err := os.Open(path)
	if err != nil {
		return "", err
	}
	defer file.Close()
	info, err := file.Stat()
	if err != nil {
		return "", err
	}
	trailer := int64(4 + len(AddressMarker))
	if info.Size() < trailer {
		return "", ErrNoAddress
	}
	end := make([]byte, trailer)
	if _, err := file.ReadAt(end, info.Size()-trailer); err != nil {
		return "", err
	}
	if string(end[4:]) != AddressMarker {
		return "", ErrNoAddress
	}
	length := int64(binary.BigEndian.Uint32(end[:4]))
	if length == 0 || length > maxAddress || length > info.Size()-trailer {
		return "", ErrNoAddress
	}
	address := make([]byte, length)
	if _, err := file.ReadAt(address, info.Size()-trailer-length); err != nil && !errors.Is(err, io.EOF) {
		return "", err
	}
	return checkAddress(string(address))
}

// checkAddress is address when it is an http(s) URL with a host.
func checkAddress(address string) (string, error) {
	parsed, err := url.Parse(address)
	if err != nil || (parsed.Scheme != "https" && parsed.Scheme != "http") || parsed.Host == "" || strings.ContainsAny(address, "\r\n\"`$") {
		return "", fmt.Errorf("%w (%q is no address)", ErrNoAddress, address)
	}
	return strings.TrimRight(address, "/"), nil
}

// Script is the PowerShell that installs the agent of the Symphony at agentURL, run hidden as
// administrator: it enables Hyper-V (the host VM's; a restart is then needed, and the agent starts
// by itself after it), installs qemu-img (Ubuntu's cloud image becomes a disk Hyper-V reads),
// downloads the agent, writes the address into C:\ProgramData\Symphony\agent (SYSTEM and
// administrators only), installs the agent as the symphony-agent service (automatic start,
// restarted on failure), starts its tray icon at every login, adds the Start menu's shortcut to
// SetupProgram, starts the agent and waits for its page. It prints its progress as the window's
// event lines ("::doing <what>", "::restart", "::failed <why>"; installui.Event) and asks nothing:
// no one sees its window.
func Script(agentURL string) (string, error) {
	address, err := checkAddress(agentURL)
	if err != nil {
		return "", err
	}
	text := strings.Replace(script, "{{ADDRESS}}", "'"+strings.ReplaceAll(address, "'", "''")+"'", 1)
	text = strings.Replace(text, "{{SETUP}}", SetupProgram, 1)
	return strings.Replace(text, "{{SHORTCUT}}", ShortcutName, 1), nil
}

// SetupProgram is the installer's own copy in the agent's folder, which the elevated install puts
// there before it runs Script: the Start menu's shortcut opens it, and Add/Remove Programs runs it
// to uninstall.
const SetupProgram = "symphony-agent-setup.exe"

// ShortcutName is the Start menu's shortcut to SetupProgram, in the Programs folder of all users.
const ShortcutName = "Symphony agent.lnk"

// EncodedCommand is script as powershell.exe -EncodedCommand takes it: UTF-16LE, base64.
func EncodedCommand(script string) string {
	units := utf16.Encode([]rune(script))
	data := make([]byte, 2*len(units))
	for i, unit := range units {
		binary.LittleEndian.PutUint16(data[2*i:], unit)
	}
	return base64.StdEncoding.EncodeToString(data)
}

const script = `$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$AgentUrl = {{ADDRESS}}
# The window reads these lines: what the install does now, a restart Hyper-V needs, why it failed.
function Say([string]$Kind, [string]$Text) { [Console]::Out.WriteLine("::$Kind $Text"); [Console]::Out.Flush() }
try {
  $Principal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
  if (-not $Principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    throw 'The installer runs as administrator.'
  }
  $ProgramDir = Join-Path $env:ProgramFiles 'Symphony'
  $DataDir = Join-Path $env:ProgramData 'Symphony\agent'
  $Agent = Join-Path $ProgramDir 'symphony-agent.exe'
  $Setup = Join-Path $ProgramDir '{{SETUP}}'
  New-Item -ItemType Directory -Force -Path $ProgramDir, $DataDir | Out-Null
  # The data folder holds the agent's credential once it pairs: SYSTEM and administrators only,
  # named by their SIDs, which hold on a Windows in any language. The agent asserts it again at
  # every start.
  icacls $DataDir /inheritance:r /grant:r '*S-1-5-18:(OI)(CI)F' '*S-1-5-32-544:(OI)(CI)F' | Out-Null
  if ($LASTEXITCODE -ne 0) { throw 'icacls could not lock down the agent''s data folder.' }

  Say doing 'Turning on Hyper-V'
  if ((Get-WindowsOptionalFeature -Online -FeatureName Microsoft-Hyper-V-All).State -ne 'Enabled') {
    Enable-WindowsOptionalFeature -Online -FeatureName Microsoft-Hyper-V-All -All -NoRestart | Out-Null
    Say restart
  }

  Say doing 'Installing qemu-img'
  if (-not (Test-Path 'C:\Program Files\qemu\qemu-img.exe')) {
    winget install --source winget --id SoftwareFreedomConservancy.QEMU -e --silent --accept-source-agreements --accept-package-agreements | Out-Null
    if (-not (Test-Path 'C:\Program Files\qemu\qemu-img.exe')) { throw 'winget could not install qemu-img.' }
  }

  Say doing 'Downloading the agent'
  # The download is checked against the build Symphony serves before it replaces anything: a
  # mismatch leaves the agent in place as it was.
  $Download = "$Agent.download"
  try {
    Invoke-WebRequest -UseBasicParsing -Uri "$AgentUrl/binary/windows-amd64" -OutFile $Download
    $Served = ([string](Invoke-RestMethod -UseBasicParsing -Uri "$AgentUrl/binary/windows-amd64/sha256")).Trim().ToLowerInvariant()
    $Downloaded = (Get-FileHash -Algorithm SHA256 -Path $Download).Hash.ToLowerInvariant()
    if ($Downloaded -ne $Served) {
      throw "The downloaded agent is not the build Symphony serves (SHA-256 $Downloaded, Symphony's $Served)."
    }
  } catch {
    Remove-Item -Force -ErrorAction SilentlyContinue $Download
    throw
  }
  $Service = Get-Service -Name 'symphony-agent' -ErrorAction SilentlyContinue
  $ServiceWasRunning = $Service -and $Service.Status -eq 'Running'
  $Aside = $null
  try {
    if ($Service) { Stop-Service -Name 'symphony-agent' -Force }
    Get-Process -Name 'symphony-agent' -ErrorAction SilentlyContinue | Stop-Process -Force
    # Stop-Process returns before the process has exited, and Windows keeps the image of a running
    # program: replacing it now finds the old file still there.
    $Deadline = (Get-Date).AddSeconds(30)
    while (Get-Process -Name 'symphony-agent' -ErrorAction SilentlyContinue) {
      if ((Get-Date) -gt $Deadline) { throw 'the running agent did not exit within 30 seconds' }
      Start-Sleep -Milliseconds 250
    }
    # A file Windows still holds (delete-pending) may free up in a moment: try a few times.
    $Replaced = $false
    for ($Attempt = 0; $Attempt -lt 5 -and -not $Replaced; $Attempt++) {
      try {
        Move-Item -Force -Path $Download -Destination $Agent
        $Replaced = $true
      } catch {
        Start-Sleep -Milliseconds 500
      }
    }
    if (-not $Replaced) {
      # The old file cannot be overwritten: move it aside, removed when Windows next starts.
      $Aside = "$Agent.$([DateTime]::UtcNow.Ticks).old"
      Move-Item -Force -Path $Agent -Destination $Aside
      Move-Item -Force -Path $Download -Destination $Agent
    }
  } catch {
    $Reason = $_.Exception.Message
    Remove-Item -Force -ErrorAction SilentlyContinue $Download
    $Outcome = 'the previous agent was left as it was'
    try {
      if ($Aside -and [IO.File]::Exists($Aside)) {
        Remove-Item -Force -ErrorAction SilentlyContinue $Agent
        Move-Item -Force -Path $Aside -Destination $Agent
        $Outcome = 'the previous agent was put back'
      }
      if ($ServiceWasRunning) {
        Start-Service -Name 'symphony-agent'
        $Outcome += ' and started again'
      } else {
        $Outcome += ' (the service was not running before)'
      }
    } catch {
      $Outcome += "; restoring it failed: $($_.Exception.Message)"
    }
    throw "The agent could not be replaced ($Reason); $Outcome."
  }
  if ($Aside) {
    # Cosmetic: a leftover .old file is harmless, so a failure here never undoes the replace.
    try {
      Add-Type -Namespace Symphony -Name Native -MemberDefinition '[DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)] public static extern bool MoveFileEx(string from, string to, int flags);'
      [Symphony.Native]::MoveFileEx($Aside, $null, 4) | Out-Null
    } catch { }
  }
  Set-Content -Path (Join-Path $DataDir 'url') -Value $AgentUrl -NoNewline

  Say doing 'Starting the agent'
  if (-not $Service) {
    New-Service -Name 'symphony-agent' -DisplayName 'Symphony agent' -BinaryPathName "` + "`" + `"$Agent` + "`" + `"" -StartupType Automatic | Out-Null
  }
  sc.exe failure symphony-agent reset= 86400 actions= restart/10000/restart/10000/restart/10000 | Out-Null
  Set-ItemProperty -Path 'HKLM:\Software\Microsoft\Windows\CurrentVersion\Run' -Name 'Symphony agent' -Value "` + "`" + `"$Agent` + "`" + `" tray"
  # The Start menu's "Symphony agent" opens the installer's window again: it shows where the agent is.
  if (Test-Path $Setup) {
    $Shortcut = (New-Object -ComObject WScript.Shell).CreateShortcut((Join-Path ([Environment]::GetFolderPath('CommonPrograms')) '{{SHORTCUT}}'))
    $Shortcut.TargetPath = $Setup
    $Shortcut.Save()
  }

  Start-Service -Name 'symphony-agent'
  $Up = $false
  for ($i = 0; $i -lt 30 -and -not $Up; $i++) {
    try { Invoke-WebRequest -UseBasicParsing -Uri 'http://` + status.Address + `/status.json' | Out-Null; $Up = $true } catch { Start-Sleep -Seconds 1 }
  }
  if (-not $Up) { throw 'The agent did not start: see C:\ProgramData\Symphony\logs\agent.log.' }
  exit 0
} catch {
  Say failed $_.Exception.Message
  exit 1
}
`
