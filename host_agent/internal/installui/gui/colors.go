package gui

import (
	"fmt"
	"regexp"
	"strconv"

	"github.com/tonypine/symphony/host_agent/internal/webui"
)

// The windows' colours, as COLORREF (0x00BBGGRR): the Mac app's light tokens, read from the
// catalog's tokens.css (webui.Tokens, which a test keeps equal to docs/design/catalog/tokens.css).
var (
	colorPrimary   = mustTokenColor("--text-primary")
	colorSecondary = mustTokenColor("--text-secondary")
	colorTertiary  = mustTokenColor("--text-tertiary")
	colorWorking   = mustTokenColor("--status-working")
	colorDone      = mustTokenColor("--status-done")
	colorProblem   = mustTokenColor("--status-problem")
	colorYou       = mustTokenColor("--status-you")
	colorSurface   = mustTokenColor("--surface-content")
)

func mustTokenColor(name string) uint32 {
	color, err := tokenColor(webui.Tokens, name)
	if err != nil {
		panic(err)
	}
	return color
}

// tokenColor is the COLORREF of the token name's light value in css: its first definition, a hex
// colour alone or the first of light-dark().
func tokenColor(css, name string) (uint32, error) {
	pattern := regexp.MustCompile(regexp.QuoteMeta(name) + `:\s*(?:light-dark\(\s*)?#([0-9a-fA-F]{6})\b`)
	match := pattern.FindStringSubmatch(css)
	if match == nil {
		return 0, fmt.Errorf("tokens.css has no hex colour for %s", name)
	}
	rgb, _ := strconv.ParseUint(match[1], 16, 32)
	red, green, blue := rgb>>16&0xff, rgb>>8&0xff, rgb&0xff
	return uint32(blue<<16 | green<<8 | red), nil
}
