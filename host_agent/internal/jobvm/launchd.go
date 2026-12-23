package jobvm

import (
	"maps"
	"slices"
	"strconv"
	"strings"
)

// LaunchdJob is a job of launchd's that runs Command once, at load, with Environment, its output going to Log. SessionType,
// when not "", is the only kind of session it loads in; KeepAlive has launchd start it again whenever it ends.
type LaunchdJob struct {
	Label       string
	Command     []string
	Environment map[string]string
	Log         string
	SessionType string
	KeepAlive   bool
}

// Plist is the job as launchd reads it.
func (job LaunchdJob) Plist() string {
	var text strings.Builder
	text.WriteString(`<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>Label</key>
	<string>` + escape(job.Label) + `</string>
	<key>ProgramArguments</key>
	<array>
`)
	for _, value := range job.Command {
		text.WriteString("\t\t<string>" + escape(value) + "</string>\n")
	}
	text.WriteString("\t</array>\n")
	if len(job.Environment) > 0 {
		text.WriteString("\t<key>EnvironmentVariables</key>\n\t<dict>\n")
		for _, name := range slices.Sorted(maps.Keys(job.Environment)) {
			text.WriteString("\t\t<key>" + escape(name) + "</key>\n\t\t<string>" + escape(job.Environment[name]) + "</string>\n")
		}
		text.WriteString("\t</dict>\n")
	}
	if job.SessionType != "" {
		text.WriteString("\t<key>LimitLoadToSessionType</key>\n\t<string>" + escape(job.SessionType) + "</string>\n")
	}
	text.WriteString(`	<key>RunAtLoad</key>
	<true/>
	<key>KeepAlive</key>
	<` + strconv.FormatBool(job.KeepAlive) + `/>
	<key>StandardOutPath</key>
	<string>` + escape(job.Log) + `</string>
	<key>StandardErrorPath</key>
	<string>` + escape(job.Log) + `</string>
</dict>
</plist>
`)
	return text.String()
}

// escape is text inside a plist's XML.
func escape(text string) string {
	return strings.NewReplacer("&", "&amp;", "<", "&lt;", ">", "&gt;").Replace(text)
}
