package jobvm

import (
	"fmt"
	"net"
	"runtime"
)

// MacAddresses are the IPv4 addresses of this Mac's interfaces that are up, the loopback's left out: the fence check tries
// the agent's listener at each from the job VM (checkFence).
func MacAddresses() ([]string, error) {
	interfaces, err := net.Interfaces()
	if err != nil {
		return nil, fmt.Errorf("this Mac's interfaces: %w", err)
	}
	var found []string
	for _, each := range interfaces {
		if each.Flags&net.FlagUp == 0 || each.Flags&net.FlagLoopback != 0 {
			continue
		}
		addresses, err := each.Addrs()
		if err != nil {
			return nil, fmt.Errorf("the addresses of %s: %w", each.Name, err)
		}
		for _, address := range addresses {
			if network, ok := address.(*net.IPNet); ok && network.IP.To4() != nil && !network.IP.IsLoopback() {
				found = append(found, network.IP.To4().String())
			}
		}
	}
	return found, nil
}

// isIPv4 is whether text is an IPv4 address written as one: four numbers, nothing else.
func isIPv4(text string) bool {
	ip := net.ParseIP(text)
	return ip != nil && ip.To4() != nil && ip.To4().String() == text
}

// macCores is how many cores this Mac has.
func macCores() int { return runtime.NumCPU() }

// macKeepsMB is the memory a Mac keeps for itself beside its job VM.
const macKeepsMB = 4096
