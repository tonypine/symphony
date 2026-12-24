package vmusage

import (
	"bufio"
	"io"
	"strconv"
	"strings"
)

// topArguments have macOS's top print every process each processInterval until it is stopped, reading no shared library's
// memory. top is root's by its set-user-ID bit, so it sees every process for whoever runs it.
var topArguments = []string{"-l", "0", "-s", strconv.Itoa(int(processInterval.Seconds())), "-F", "-R", "-stats", "pid,ppid,user,cpu,mem,command"}

// readTop calls taken with the processes of each sample top prints, but the first, whose CPU use top does not know yet. Each
// is given its name alone as its program.
func readTop(from io.Reader, taken func([]process)) error {
	scanner := bufio.NewScanner(from)
	var sample []process
	expected, samples := 0, 0
	listing := false
	for scanner.Scan() {
		fields := strings.Fields(scanner.Text())
		switch {
		case len(fields) > 1 && fields[0] == "Processes:":
			expected, _ = strconv.Atoi(fields[1])
			sample, listing = nil, false
			samples++
			continue
		case len(fields) > 1 && fields[0] == "PID" && fields[1] == "PPID":
			listing = true
			continue
		case !listing:
			continue
		}
		expected--
		if one, ok := parseTopRow(fields); ok {
			sample = append(sample, one)
		}
		if expected == 0 {
			listing = false
			if samples > 1 {
				taken(sample)
			}
		}
	}
	return scanner.Err()
}

// parseTopRow is a row of topArguments' columns: the command is the last, and may hold spaces.
func parseTopRow(fields []string) (process, bool) {
	if len(fields) < 6 {
		return process{}, false
	}
	pid, pidErr := strconv.Atoi(strings.TrimRight(fields[0], "*+-"))
	parent, parentErr := strconv.Atoi(fields[1])
	percent, cpuErr := strconv.ParseFloat(fields[3], 64)
	memoryMB, ok := parseTopSize(fields[4])
	if pidErr != nil || parentErr != nil || cpuErr != nil || !ok {
		return process{}, false
	}
	return process{pid: pid, parent: parent, user: fields[2], cpuCores: percent / 100, memoryMB: memoryMB, program: strings.Join(fields[5:], " ")}, true
}

// parseTopSize is a size as top prints it ("87M", "1232K+"), in MB.
func parseTopSize(text string) (float64, bool) {
	text = strings.TrimRight(text, "+-")
	if text == "" {
		return 0, false
	}
	unit, known := map[byte]float64{'B': 1.0 / (1 << 20), 'K': 1.0 / (1 << 10), 'M': 1, 'G': 1 << 10, 'T': 1 << 20}[text[len(text)-1]]
	value, err := strconv.ParseFloat(text[:len(text)-1], 64)
	return value * unit, known && err == nil
}
