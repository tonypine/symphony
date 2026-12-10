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
