package main

import (
	"errors"
	"io"
)

var errNoTicketVM = errors.New("a ticket's VM is a Mac's")

func serveTicketVM([]string) error  { return errNoTicketVM }
func bridgeTicketVM([]string) error { return errNoTicketVM }

func printVMCapabilities(io.Writer) error { return errors.New("vm-capabilities runs on macOS only") }
