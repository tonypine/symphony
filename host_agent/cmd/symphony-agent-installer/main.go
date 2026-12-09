// symphony-agent-installer installs the Symphony agent on a Windows machine and joins it to
// Symphony. A person downloads it from Symphony's /join page, which serves it with Symphony's
// address after the program, and opens it: a small native window (installui/gui) shows the address
// it joins, takes the pairing code and, at Install, asks Windows once for administrator rights
// (UAC) and runs the install hidden (installui.InstallAsAdministrator: no console or PowerShell
// window), its progress streamed back into the window through an events file. The window then
// sends the code through the agent's setup page and follows the agent's own progress (its status
// page) until the host VM's agent reports to Symphony. The install puts the installer's copy in the
// agent's folder, behind the Start menu's "Symphony agent" (which opens the window again and shows
// where setup is) and the Add/Remove Programs entry, whose uninstall removes the agent and, when the
// person ticks it, the host VM.
//
// It is a GUI-subsystem program (scripts/build-agent-installer.sh links it with -H windowsgui).
// Nothing is installed on another platform.
package main
