package installui

import "strings"

// RemoveVMScript is the PowerShell that removes the host VM name, its switch and its NAT, each
// only when it is there; nothing when Hyper-V is off. With no switch named, the network the machine's VMs share stays.
func RemoveVMScript(name, vmSwitch, nat string) string {
	q := func(text string) string { return "'" + strings.ReplaceAll(text, "'", "''") + "'" }
	network, address := "", ""
	if vmSwitch != "" {
		network = "\n  Get-VMSwitch -Name " + q(vmSwitch) + " -ErrorAction SilentlyContinue | Remove-VMSwitch -Force"
		address = "\nGet-NetNat -Name " + q(nat) + " -ErrorAction SilentlyContinue | Remove-NetNat -Confirm:$false"
	}
	return `if (Get-Command Get-VM -ErrorAction SilentlyContinue) {
  $VM = Get-VM -Name ` + q(name) + ` -ErrorAction SilentlyContinue
  if ($VM) {
    Stop-VM -VM $VM -TurnOff -Force -ErrorAction SilentlyContinue
    Remove-VM -VM $VM -Force
  }` + network + `
}` + address
}

// FindVMScript answers "none" when Hyper-V has no VM called name and there is no disk file, "there" else. The
// VM is picked from the list, so an error is never read as "no VM".
func FindVMScript(name, disk string) string {
	q := func(text string) string { return "'" + strings.ReplaceAll(text, "'", "''") + "'" }
	return `$VM = if (Get-Command Get-VM -ErrorAction SilentlyContinue) { Get-VM | Where-Object { $_.Name -eq ` + q(name) + ` } }
if ($VM -or (Test-Path -LiteralPath ` + q(disk) + `)) { 'there' } else { 'none' }`
}
