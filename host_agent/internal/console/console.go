// Package console keeps the programs the agent and its installer start on Windows (PowerShell above
// all) from opening a console window on the person's screen: the agent is a GUI-subsystem program
// with no console of its own, so each console program it starts would otherwise get a new window.
// Elsewhere it changes nothing.
package console
