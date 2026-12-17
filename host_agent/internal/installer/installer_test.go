package installer

import (
	"encoding/base64"
	"encoding/binary"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"unicode/utf16"
)

// served is the installer program as Symphony serves it: address after it.
func served(t *testing.T, program, address string) string {
	t.Helper()
	data := append([]byte(program), address...)
	data = binary.BigEndian.AppendUint32(data, uint32(len(address)))
	data = append(data, AddressMarker...)
	path := filepath.Join(t.TempDir(), "symphony-agent-installer.exe")
	if err := os.WriteFile(path, data, 0o644); err != nil {
		t.Fatal(err)
	}
	return path
}

func TestTheAddressFollowsTheProgram(t *testing.T) {
	address, err := ReadAddress(served(t, "MZ\x90\x00program", "https://tony-mac.tailnet.ts.net/agent/"))
	if err != nil || address != "https://tony-mac.tailnet.ts.net/agent" {
		t.Fatalf("address %q, %v", address, err)
	}
	if _, err := ReadAddress(filepath.Join(t.TempDir(), "missing.exe")); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("missing: %v", err)
	}
}

func TestAnInstallerWithoutAnAddressIsRefused(t *testing.T) {
	bare := filepath.Join(t.TempDir(), "bare.exe")
	_ = os.WriteFile(bare, []byte("MZ"), 0o644)
	long := filepath.Join(t.TempDir(), "long.exe")
	_ = os.WriteFile(long, []byte("MZ program built here, never served by Symphony at all"), 0o644)
	tooLong := filepath.Join(t.TempDir(), "too-long.exe")
	_ = os.WriteFile(tooLong, append(binary.BigEndian.AppendUint32([]byte("MZ"), 4000), AddressMarker...), 0o644)
	for _, path := range []string{
		bare, long, tooLong,
		served(t, "MZ", ""),
		served(t, "MZ", "ftp://symphony/agent"),
		served(t, "MZ", "https:///agent"),
		served(t, "MZ", "https://symphony/agent\"; Remove-Item C:\\"),
		served(t, "MZ", "https://symphony/$(calc)"),
	} {
		if _, err := ReadAddress(path); !errors.Is(err, ErrNoAddress) {
			t.Fatalf("%s: %v", path, err)
		}
	}
}

func TestTheScriptInstallsTheAgentForThePairingAndHoldsNoSecret(t *testing.T) {
	script, err := Script("https://tony-mac.tailnet.ts.net/agent", nil)
	if err != nil {
		t.Fatal(err)
	}
	for _, want := range []string{
		"$AgentUrl = 'https://tony-mac.tailnet.ts.net/agent'",
		"Microsoft-Hyper-V-All",
		"SoftwareFreedomConservancy.QEMU",
		`"$AgentUrl/binary/windows-amd64"`,
		"(Join-Path $DataDir 'url')",
		"icacls $DataDir /inheritance:r /grant:r '*S-1-5-18:(OI)(CI)F' '*S-1-5-32-544:(OI)(CI)F' | Out-Null\n" +
			"  if ($LASTEXITCODE -ne 0) { throw 'icacls could not lock down the agent''s data folder.' }",
		"New-Service -Name 'symphony-agent'",
		"restart/10000/restart/10000/restart/10000",
		"`\"$Agent`\" tray",
		"http://127.0.0.1:47100/status.json",
		// No one sees the script's window: it tells the installer's window what it does, and never waits.
		"$ProgressPreference = 'SilentlyContinue'",
		`function Say([string]$Kind, [string]$Text) { [Console]::Out.WriteLine("::$Kind $Text")`,
		"Say doing 'Turning on Hyper-V'",
		"Say restart",
		"Say failed $_.Exception.Message",
		// The Start menu opens the installer's copy again.
		"$Setup = Join-Path $ProgramDir 'symphony-agent-setup.exe'",
		"[Environment]::GetFolderPath('CommonPrograms')) 'Symphony agent.lnk'",
	} {
		if !strings.Contains(script, want) {
			t.Fatalf("missing %q in\n%s", want, script)
		}
	}
	for _, absent := range []string{"enrolment-token", "Token", "pairing", "{{ADDRESS}}", "{{SETUP}}", "{{SHORTCUT}}", "Read-Host", "Write-Host"} {
		if strings.Contains(script, absent) {
			t.Fatalf("%q in\n%s", absent, script)
		}
	}
	quoted, _ := Script("https://o'brien.example/agent", nil)
	if !strings.Contains(quoted, "$AgentUrl = 'https://o''brien.example/agent'") {
		t.Fatalf("a quote is doubled:\n%s", quoted)
	}
	if _, err := Script("not a url", nil); !errors.Is(err, ErrNoAddress) {
		t.Fatalf("err = %v", err)
	}
	if SetupURL != "http://127.0.0.1:47100/setup" {
		t.Fatal(SetupURL)
	}
}

func TestEncodedCommandIsUTF16LittleEndianInBase64(t *testing.T) {
	data, err := base64.StdEncoding.DecodeString(EncodedCommand("Write-Host 'é'"))
	if err != nil {
		t.Fatal(err)
	}
	units := make([]uint16, len(data)/2)
	for i := range units {
		units[i] = binary.LittleEndian.Uint16(data[2*i:])
	}
	if string(utf16.Decode(units)) != "Write-Host 'é'" {
		t.Fatalf("decoded %q", string(utf16.Decode(units)))
	}
}

// The downloaded agent replaces the installed one only once its SHA-256 is the build Symphony
// serves; a mismatch fails the install (the window shows why on the agent's step) and leaves the
// installed agent as it was, its service not even stopped.
func TestTheScriptInstallsOnlyTheBuildSymphonyServes(t *testing.T) {
	script, err := Script("https://tony-mac.tailnet.ts.net/agent", nil)
	if err != nil {
		t.Fatal(err)
	}
	steps := []string{
		`Invoke-WebRequest -UseBasicParsing -Uri "$AgentUrl/binary/windows-amd64" -OutFile $Download`,
		`Invoke-RestMethod -UseBasicParsing -Uri "$AgentUrl/binary/windows-amd64/sha256"`,
		`Get-FileHash -Algorithm SHA256 -Path $Download`,
		`if ($Downloaded -ne $Served) {`,
		`throw "The downloaded agent is not the build Symphony serves`,
		`Stop-Service -Name 'symphony-agent' -Force`,
		`Move-Item -Force -Path $Download -Destination $Agent`,
	}
	at := 0
	for _, step := range steps {
		index := strings.Index(script[at:], step)
		if index < 0 {
			t.Fatalf("%q missing or out of order in\n%s", step, script)
		}
		at += index + len(step)
	}
	if strings.Contains(script, "-OutFile $Agent") {
		t.Fatalf("the agent is downloaded straight over the installed one:\n%s", script)
	}
}

// The replace waits for the stopped agent to really exit, retries the move, falls back to moving
// the old file aside, reports truthfully what the restore did, registers the aside file's removal
// outside the rollback, and leaves no .download behind.
func TestTheScriptReplacesARunningAgentAndRestoresItOnFailure(t *testing.T) {
	script, err := Script("https://tony-mac.tailnet.ts.net/agent", nil)
	if err != nil {
		t.Fatal(err)
	}
	steps := []string{
		`Stop-Process -Force`,
		`while (Get-Process -Name 'symphony-agent'`,
		`the running agent did not exit within 30 seconds`,
		`$Attempt -lt 5`,
		`Move-Item -Force -Path $Download -Destination $Agent`,
		`Start-Sleep -Milliseconds 500`,
		`$Aside = "$Agent.$([DateTime]::UtcNow.Ticks).old"`,
		`Move-Item -Force -Path $Agent -Destination $Aside`,
		`} catch {
    $Reason = $_.Exception.Message`,
		`[IO.File]::Exists($Aside)`,
		`Move-Item -Force -Path $Aside -Destination $Agent`,
		`$Outcome = 'the previous agent was put back'`,
		`Start-Service -Name 'symphony-agent'`,
		`$Outcome += ' and started again'`,
		`(the service was not running before)`,
		`restoring it failed:`,
		`throw "The agent could not be replaced ($Reason); $Outcome."`,
		`Add-Type -Namespace Symphony`,
		`MoveFileEx($Aside, $null, 4)`,
		`} catch { }`,
	}
	at := strings.Index(script, "Downloading the agent")
	for _, step := range steps {
		index := strings.Index(script[at:], step)
		if index < 0 {
			t.Fatalf("%q missing or out of order in\n%s", step, script)
		}
		at += index + len(step)
	}
	if strings.Contains(script, "Test-Path $Agent") || strings.Contains(script, "put back and started again.\"") {
		t.Fatalf("the restore claims or checks what it cannot know:\n%s", script)
	}
	if strings.Count(script, "Remove-Item -Force -ErrorAction SilentlyContinue $Download") < 2 {
		t.Fatalf("the .download file is not removed on every failure:\n%s", script)
	}
}

// testCA is a certificate's PEM, as Symphony's own CA's.
const testCA = "-----BEGIN CERTIFICATE-----\nMIIBgzCCASmgAwIBAgIRAN/1bA+VXORSFC8yIslB0FEwCgYIKoZIzj0EAwIwLzER\n-----END CERTIFICATE-----\n"

// servedWithCA is the installer as Symphony serves it under its own CA: the CA's block, then the
// address's.
func servedWithCA(t *testing.T, program, ca, address string) string {
	t.Helper()
	data := append([]byte(program), ca...)
	data = binary.BigEndian.AppendUint32(data, uint32(len(ca)))
	data = append(data, CAMarker...)
	data = append(data, address...)
	data = binary.BigEndian.AppendUint32(data, uint32(len(address)))
	data = append(data, AddressMarker...)
	path := filepath.Join(t.TempDir(), "symphony-agent-installer.exe")
	if err := os.WriteFile(path, data, 0o644); err != nil {
		t.Fatal(err)
	}
	return path
}

func TestTheCAComesBeforeTheAddress(t *testing.T) {
	path := servedWithCA(t, "MZ\x90\x00program", testCA, "https://192.168.1.5:4443/agent/")
	if address, err := ReadAddress(path); err != nil || address != "https://192.168.1.5:4443/agent" {
		t.Fatalf("address %q, %v", address, err)
	}
	if ca, err := ReadCA(path); err != nil || string(ca) != testCA {
		t.Fatalf("ca %q, %v", ca, err)
	}
	// An installer served with no CA (Tailscale's address, a public name) carries none.
	if ca, err := ReadCA(served(t, "MZ program", "https://tony-mac.tailnet.ts.net/agent")); err != nil || ca != nil {
		t.Fatalf("ca %q, %v", ca, err)
	}
	if _, err := ReadCA(filepath.Join(t.TempDir(), "missing.exe")); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("missing: %v", err)
	}
	bare := filepath.Join(t.TempDir(), "bare.exe")
	_ = os.WriteFile(bare, []byte("MZ"), 0o644)
	if _, err := ReadCA(bare); !errors.Is(err, ErrNoAddress) {
		t.Fatalf("bare: %v", err)
	}
}

func TestACABlockThatIsNoCertificateIsRefused(t *testing.T) {
	for _, path := range []string{
		servedWithCA(t, "MZ", "not a certificate", "https://symphony/agent"),
		servedWithCA(t, "MZ", "", "https://symphony/agent"),
		servedWithCA(t, "", "-----BEGIN PRIVATE KEY-----\nMIIB\n-----END PRIVATE KEY-----\n", "https://symphony/agent"),
	} {
		if _, err := ReadCA(path); !errors.Is(err, ErrUnreadableCA) {
			t.Fatalf("%s: %v", path, err)
		}
	}
	// A length past the file's start.
	data := binary.BigEndian.AppendUint32([]byte("MZ"), 4000)
	data = append(data, CAMarker...)
	data = append(data, "https://symphony/agent"...)
	data = binary.BigEndian.AppendUint32(data, uint32(len("https://symphony/agent")))
	data = append(data, AddressMarker...)
	path := filepath.Join(t.TempDir(), "long.exe")
	_ = os.WriteFile(path, data, 0o644)
	if _, err := ReadCA(path); !errors.Is(err, ErrUnreadableCA) {
		t.Fatalf("long: %v", err)
	}
}

func TestTheScriptTrustsTheCAItCarriesAndWritesItForTheAgent(t *testing.T) {
	script, err := Script("https://192.168.1.5:4443/agent", []byte(testCA))
	if err != nil {
		t.Fatal(err)
	}
	for _, want := range []string{
		"$SymphonyCA = '" + testCA + "'",
		"[SymphonyTrust]::Pin($SymphonyCA)",
		"Thumbprint == authority.Thumbprint",
		"Set-Content -Path (Join-Path $DataDir 'ca.pem') -Value $SymphonyCA -NoNewline -Encoding Ascii",
	} {
		if !strings.Contains(script, want) {
			t.Fatalf("the script lacks %q", want)
		}
	}
	if strings.Contains(script, "Cert:\\") || strings.Contains(script, "Import-Certificate") {
		t.Fatal("the script touches the machine's certificate stores")
	}
	// The pin comes before the first call to Symphony, and ca.pem before the agent starts.
	if strings.Index(script, "[SymphonyTrust]::Pin") > strings.Index(script, "Invoke-WebRequest") ||
		strings.Index(script, "'ca.pem'") > strings.Index(script, "Start-Service -Name 'symphony-agent'\n  $Up") {
		t.Fatal("the CA is trusted or written too late")
	}

	none, err := Script("https://tony-mac.tailnet.ts.net/agent", nil)
	if err != nil || !strings.Contains(none, "$SymphonyCA = ''") || !strings.Contains(none, "Remove-Item -Force -ErrorAction SilentlyContinue (Join-Path $DataDir 'ca.pem')") {
		t.Fatalf("no CA: %v", err)
	}
	if _, err := Script("https://symphony/agent", []byte("not a certificate")); !errors.Is(err, ErrUnreadableCA) {
		t.Fatalf("bad CA: %v", err)
	}
}

// The program's digest is its own, whatever address and authority Symphony serves after it.
func TestTheProgramsDigestIsWithoutWhatFollowsIt(t *testing.T) {
	bare := filepath.Join(t.TempDir(), "bare.exe")
	if err := os.WriteFile(bare, []byte("MZ program"), 0o644); err != nil {
		t.Fatal(err)
	}
	want, err := ProgramDigest(bare)
	if err != nil {
		t.Fatal(err)
	}
	for _, path := range []string{served(t, "MZ program", "https://a.example/agent"), servedWithCA(t, "MZ program", "a certificate", "https://b.example/agent")} {
		if got, err := ProgramDigest(path); err != nil || got != want {
			t.Fatalf("%s, %v, not %s", got, err, want)
		}
	}
	if got, _ := ProgramDigest(served(t, "MZ other", "https://a.example/agent")); got == want {
		t.Fatal("another program has the same digest")
	}
	if _, err := ProgramDigest(bare + ".none"); err == nil {
		t.Fatal("a file that is not there has no digest")
	}
}
