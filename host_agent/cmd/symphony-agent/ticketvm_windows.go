package main

import "errors"

var errNoTicketVM = errors.New("a ticket's VM is a Mac's")

func serveTicketVM([]string) error  { return errNoTicketVM }
func bridgeTicketVM([]string) error { return errNoTicketVM }
