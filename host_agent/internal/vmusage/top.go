package vmusage

import (
	"bufio"
	"io"
	"slices"
	"strconv"
	"strings"
	"time"
)

// topArguments have macOS's top print every process each processInterval until it is stopped, reading no shared library's
// memory. top is root's by its set-user-ID bit, so it sees every process for whoever runs it.
var topArguments = []string{"-l", "0", "-s", strconv.Itoa(int(processInterval.Seconds())), "-F", "-R", "-stats", "pid,ppid,user,cpu,time,mem,command"}

// topRow is a process as top prints it: its CPU use since the sample before, and cpuTime, what it used since it started, in
// whole cpuTimeUnits.
type topRow struct {
	process
	cpuTime, cpuTimeUnit time.Duration
	// isShort is whether cpuTime leaves out some of what the process used; wholeTime is then the one of the sample before.
	isShort   bool
	wholeTime time.Duration
}

// readTop calls taken with the processes of each sample top prints, but the first, whose CPU use top does not know yet. Each
// is given its name alone as its program.
func readTop(from io.Reader, taken func([]process)) error {
	scanner := bufio.NewScanner(from)
	var sample []process
	var before, now map[int]topRow
	expected, samples := 0, 0
	listing := false
	for scanner.Scan() {
		fields := strings.Fields(scanner.Text())
		switch {
		case len(fields) > 1 && fields[0] == "Processes:":
			expected, _ = strconv.Atoi(fields[1])
			sample, listing = nil, false
			before, now = now, map[int]topRow{}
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
			if earlier, known := before[one.pid]; known {
				one = one.correctedSince(earlier)
			}
			now[one.pid] = one
			sample = append(sample, one.process)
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

// correctedSince is r, the row after earlier of the same process, with the CPU use its times tell where top's is wrong.
//
// top adds up a process's CPU time from its threads that ended, then from those that run, so one that ends between the two is
// in neither, and is back in the next sample. The time then goes back: top takes the difference without a sign and prints its
// low 32 bits, any number at all, and says all of the thread's time as used in the sample after. The use of the first can't be
// told and is 0; that of the second is what the process used since its time was last whole, two samples before.
func (r topRow) correctedSince(earlier topRow) topRow {
	if earlier.isShort {
		r.cpuCores = 0
		// A time in hours does not tell what was used in seconds.
		if rise := r.cpuTime - earlier.wholeTime; rise > 0 && r.cpuTimeUnit <= processInterval {
			r.cpuCores = rise.Seconds() / (2 * processInterval).Seconds()
		}
	} else if r.wentBackSince(earlier) {
		r.cpuCores, r.isShort, r.wholeTime = 0, true, earlier.cpuTime
	}
	return r
}

// wentBackSince is whether r's CPU time is less than earlier's. Where both print the same, less than a unit was used between
// them, and a use that says more, or less than none, is of a time that went back by less than a unit.
func (r topRow) wentBackSince(earlier topRow) bool {
	if r.cpuTime == earlier.cpuTime {
		return r.cpuCores < 0 || r.cpuCores*processInterval.Seconds() > r.cpuTimeUnit.Seconds()
	}
	return r.cpuTime < earlier.cpuTime
}

// parseTopRow is a row of topArguments' columns: the command is the last, and may hold spaces.
func parseTopRow(fields []string) (topRow, bool) {
	if len(fields) > 5 && fields[5] == "hrs" {
		// The CPU time from 100 hours on: "120 hrs".
		fields = slices.Concat(fields[:4], []string{fields[4] + "hrs"}, fields[6:])
	}
	if len(fields) < 7 {
		return topRow{}, false
	}
	pid, pidErr := strconv.Atoi(strings.TrimRight(fields[0], "*+-"))
	parent, parentErr := strconv.Atoi(fields[1])
	percent, cpuErr := strconv.ParseFloat(fields[3], 64)
	cpuTime, unit, isTime := parseTopTime(fields[4])
	memoryMB, isSize := parseTopSize(fields[5])
	if pidErr != nil || parentErr != nil || cpuErr != nil || !isTime || !isSize {
		return topRow{}, false
	}
	one := process{pid: pid, parent: parent, user: fields[2], cpuCores: percent / 100, memoryMB: memoryMB, program: strings.Join(fields[6:], " ")}
	return topRow{process: one, cpuTime: cpuTime, cpuTimeUnit: unit}, true
}

// parseTopTime is a CPU time as top prints it, and the unit it is cut to: "69:32.78" (minutes) under 100 minutes, "76:53:52"
// (hours) under 100 hours, then "120hrs".
func parseTopTime(text string) (cpuTime, unit time.Duration, ok bool) {
	written := ""
	if hours, isHours := strings.CutSuffix(text, "hrs"); isHours {
		written, unit = hours+"h", time.Hour
	} else if parts := strings.Split(text, ":"); len(parts) == 3 {
		written, unit = parts[0]+"h"+parts[1]+"m"+parts[2]+"s", time.Second
	} else if len(parts) == 2 {
		written, unit = parts[0]+"m"+parts[1]+"s", 10*time.Millisecond
	}
	cpuTime, err := time.ParseDuration(written)
	return cpuTime, unit, err == nil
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
