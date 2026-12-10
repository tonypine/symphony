package installui

import "testing"

func TestTheArgumentsChooseTheMode(t *testing.T) {
	cases := []struct {
		args []string
		want Invocation
	}{
		{nil, Invocation{Mode: ModeInstall}},
		{[]string{"whatever"}, Invocation{Mode: ModeInstall}},
		{[]string{ArgUninstall}, Invocation{Mode: ModeUninstall}},
		{[]string{ArgUninstallCopy}, Invocation{Mode: ModeUninstallWindow}},
		{[]string{ArgElevatedInstall}, Invocation{Mode: ModeInstall}},
		{[]string{ArgElevatedInstall, `C:\Temp\a.events`}, Invocation{Mode: ModeElevatedInstall, Events: `C:\Temp\a.events`}},
		{[]string{ArgElevatedUninstall, `C:\Temp\a.events`}, Invocation{Mode: ModeElevatedUninstall, Events: `C:\Temp\a.events`}},
		{[]string{ArgElevatedUninstall, `C:\Temp\a.events`, ArgWithVM}, Invocation{Mode: ModeElevatedUninstall, Events: `C:\Temp\a.events`, WithVM: true}},
	}
	for _, c := range cases {
		if got := ParseArgs(c.args); got != c.want {
			t.Fatalf("%v: %+v", c.args, got)
		}
	}
}
