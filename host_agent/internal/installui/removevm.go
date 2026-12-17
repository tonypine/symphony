package installui

import "strings"

// RemoveVMScript is the PowerShell that removes the host VM name, its switch and its NAT, each
// only when it is there; nothing when Hyper-V is off.
func RemoveVMScript(name, vmSwitch, nat string) string {
	q := func(text string) string { return "'" + strings.ReplaceAll(text, "'", "''") + "'" }
	return `if (Get-Command Get-VM -ErrorAction SilentlyContinue) {
  $VM = Get-VM -Name ` + q(name) + ` -ErrorAction SilentlyContinue
  if ($VM) {
    Stop-VM -VM $VM -TurnOff -Force -ErrorAction SilentlyContinue
    Remove-VM -VM $VM -Force
  }
  Get-VMSwitch -Name ` + q(vmSwitch) + ` -ErrorAction SilentlyContinue | Remove-VMSwitch -Force
}
Get-NetNat -Name ` + q(nat) + ` -ErrorAction SilentlyContinue | Remove-NetNat -Confirm:$false`
}

// FindVMScript answers "none" when Hyper-V has no VM called name and there is no disk file, "there" else. The
// VM is picked from the list, so an error is never read as "no VM".
func FindVMScript(name, disk string) string {
	q := func(text string) string { return "'" + strings.ReplaceAll(text, "'", "''") + "'" }
	return `$VM = if (Get-Command Get-VM -ErrorAction SilentlyContinue) { Get-VM | Where-Object { $_.Name -eq ` + q(name) + ` } }
if ($VM -or (Test-Path -LiteralPath ` + q(disk) + `)) { 'there' } else { 'none' }`
}
