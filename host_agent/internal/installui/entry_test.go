package installui

import (
	"reflect"
	"testing"
)

func TestTheAddRemoveProgramsEntryRunsTheInstallersCopyToUninstall(t *testing.T) {
	dir := `C:\Program Files\Symphony`
	want := []Value{
		{Name: "DisplayName", Text: "Symphony agent"},
		{Name: "Publisher", Text: "Symphony"},
		{Name: "InstallLocation", Text: dir},
		{Name: "DisplayIcon", Text: dir + `/symphony-agent.exe`},
		{Name: "UninstallString", Text: `"` + dir + `/symphony-agent-setup.exe" uninstall`},
		{Name: "NoModify", Number: 1, IsNumber: true},
		{Name: "NoRepair", Number: 1, IsNumber: true},
	}
	// filepath joins with the platform's separator: "\" on Windows.
	got := Entry(dir, "")
	for i := range got {
		got[i].Text = replaceSeparator(got[i].Text)
		want[i].Text = replaceSeparator(want[i].Text)
	}
	if !reflect.DeepEqual(got, want) {
		t.Fatalf("got %+v", got)
	}
	versioned := Entry(dir, " 0.4.2\n")
	if last := versioned[len(versioned)-1]; last != (Value{Name: "DisplayVersion", Text: "0.4.2"}) {
		t.Fatalf("version %+v", last)
	}
	if UninstallKey != `Software\Microsoft\Windows\CurrentVersion\Uninstall\SymphonyAgent` {
		t.Fatal(UninstallKey)
	}
}

func replaceSeparator(text string) string {
	out := []rune(text)
	for i, r := range out {
		if r == '\\' {
			out[i] = '/'
		}
	}
	return string(out)
}
