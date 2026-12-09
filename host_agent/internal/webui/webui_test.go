package webui

import (
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"testing"
)

// The pages take every value from the catalog's tokens.css: the copy embedded here is the catalog's,
// byte for byte.
func TestTheEmbeddedTokensAreTheCatalogs(t *testing.T) {
	catalog, err := os.ReadFile(filepath.Join("..", "..", "..", "docs", "design", "catalog", "tokens.css"))
	if err != nil {
		t.Fatal(err)
	}
	if Tokens != string(catalog) {
		t.Fatal("internal/webui/tokens.css differs from docs/design/catalog/tokens.css: copy it again")
	}
}

// Literals are what a page's own rules may not hold: a colour or a size of their own.
var literals = map[string]*regexp.Regexp{
	"a hex colour":      regexp.MustCompile(`#[0-9a-fA-F]{3,8}\b`),
	"a colour function": regexp.MustCompile(`\b(rgb|rgba|hsl|hsla|oklch|oklab|color-mix|light-dark)\(`),
	"a size or a time":  regexp.MustCompile(`\b\d+(\.\d+)?(px|rem|em|pt|%|vh|vw|ch|ms|s)\b`),
	"a font family":     regexp.MustCompile(`(?i)font-family|sans-serif|Segoe|-apple-system`),
}

// AssertNoLiterals fails t when css holds a colour, size, time or font of its own.
func AssertNoLiterals(t *testing.T, where, css string) {
	t.Helper()
	for what, pattern := range literals {
		if found := pattern.FindString(css); found != "" {
			t.Errorf("%s holds %s: %q", where, what, found)
		}
	}
}

func TestTheSharedRulesHoldNoLiteral(t *testing.T) {
	AssertNoLiterals(t, "webui.Style", Style)
	if !strings.Contains(Style, "var(--") {
		t.Fatal("the rules take the tokens")
	}
}

func TestRenderFramesAPageWithTheTokens(t *testing.T) {
	var page strings.Builder
	if err := Render(&page, Page{Title: "Symphony agent", Body: "<h1>Up</h1>", Refresh: true}); err != nil {
		t.Fatal(err)
	}
	html := page.String()
	for _, want := range []string{"<title>Symphony agent</title>", "<h1>Up</h1>", `http-equiv="refresh"`, "--surface-window", ".row + .row"} {
		if !strings.Contains(html, want) {
			t.Fatalf("missing %q in\n%s", want, html)
		}
	}
	// No style of its own outside the stylesheet.
	if strings.Contains(strings.SplitN(html, "</style>", 2)[1], "style=") {
		t.Fatal("an inline style")
	}
}
