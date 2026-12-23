package jobvm

import (
	"maps"
	"slices"
	"strings"
)

// LaunchdJob is a launchd job called label that runs command once, at load, with environment, its output going to log.
// sessionType, when not "", is the only kind of session it loads in.
func LaunchdJob(label string, command []string, environment map[string]string, log, sessionType string) string {
	var text strings.Builder
	text.WriteString(`<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>Label</key>
	<string>` + escape(label) + `</string>
	<key>ProgramArguments</key>
	<array>
`)
	for _, value := range command {
		text.WriteString("\t\t<string>" + escape(value) + "</string>\n")
	}
	text.WriteString("\t</array>\n")
	if len(environment) > 0 {
		text.WriteString("\t<key>EnvironmentVariables</key>\n\t<dict>\n")
		for _, name := range slices.Sorted(maps.Keys(environment)) {
			text.WriteString("\t\t<key>" + escape(name) + "</key>\n\t\t<string>" + escape(environment[name]) + "</string>\n")
		}
		text.WriteString("\t</dict>\n")
	}
	if sessionType != "" {
		text.WriteString("\t<key>LimitLoadToSessionType</key>\n\t<string>" + escape(sessionType) + "</string>\n")
	}
	text.WriteString(`	<key>RunAtLoad</key>
	<true/>
	<key>KeepAlive</key>
	<false/>
	<key>StandardOutPath</key>
	<string>` + escape(log) + `</string>
	<key>StandardErrorPath</key>
	<string>` + escape(log) + `</string>
</dict>
</plist>
`)
	return text.String()
}

// escape is text inside a plist's XML.
func escape(text string) string {
	return strings.NewReplacer("&", "&amp;", "<", "&lt;", ">", "&gt;").Replace(text)
}
