package githubrunner

import (
	"errors"
	"io"
	"regexp"
)

// Printed is what a runner's program said, read from its log as the log comes and never held whole: whether it took a job,
// and the end of its own lines. The lines of its trace, which GitHub's image has it print beside them, are left out.
type Printed struct {
	TookJob bool
	// untilJob has the read stop at the line that says it took a job.
	untilJob bool
	line     []byte
	kept     []byte
}

// traceLine is a line of the trace of GitHub's program: "[RUNNER 2026-12-18 21:00:19Z INFO Terminal] …", "[WORKER …".
var traceLine = regexp.MustCompile(`^\[(RUNNER|WORKER) \d{4}-`)

// longestLine is how much of one line is held: a longer one is read in pieces.
const longestLine = 64 << 10

var errJobFound = errors.New("the runner took a job")

// ReadPrinted reads a runner's log, whole: the line that says it took a job is there however much came after it. One that
// still runs (isRunning) has only that line looked for, and is read no further than it.
func ReadPrinted(log io.Reader, isRunning bool) (*Printed, error) {
	said := &Printed{untilJob: isRunning}
	if _, err := io.Copy(said, log); err != nil && !said.isDone() {
		return said, err
	}
	return said, nil
}

func (p *Printed) isDone() bool { return p.untilJob && p.TookJob }

// Write is io.Writer.
func (p *Printed) Write(text []byte) (int, error) {
	for at, char := range text {
		p.line = append(p.line, char)
		if char == '\n' || len(p.line) == longestLine {
			p.endLine()
		}
		if p.isDone() {
			return at + 1, errJobFound
		}
	}
	return len(text), nil
}

func (p *Printed) endLine() {
	if !traceLine.Match(p.line) {
		p.TookJob = p.TookJob || SaysItTookAJob(string(p.line))
		p.kept = append(p.kept, p.line...)
		p.kept = p.kept[max(0, len(p.kept)-OutputBytes):]
	}
	p.line = p.line[:0]
}

// Last is the end of the program's own lines, at most OutputBytes of it.
func (p *Printed) Last() string {
	p.endLine()
	return string(p.kept)
}
