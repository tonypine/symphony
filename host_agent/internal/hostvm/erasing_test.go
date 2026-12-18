package hostvm

import (
	"io/fs"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"testing"
)

// erases finds what can remove a VM, a disk, a container, a volume or a folder, or write over one.
var erases = regexp.MustCompile(`Remove-VM -|Remove-Item|Format-Volume|\.Tart, "(?:delete|clone)"|"(?:rm|down)", |"volume", "rm"|New-VHD|os\.RemoveAll\(|Optimize-VHD|"prune"`)

// erasing is every place of the agent that can erase, by file, how many there are and why none of them
// can take an environment's data unasked. A new one fails the test below until it is placed here.
var erasing = map[string]struct {
	places int
	why    string
}{
	"internal/hyperv/hyperv.go":                       {7, "Create goes over a VM or a disk only with the making's note; Recreate runs only from agent.recreate and prepareVM, on Symphony's yes; the rest is the seed"},
	"internal/tart/tart.go":                           {3, "as hyperv.go; a failed provisioning deletes the VM it was making"},
	"internal/installui/removevm.go":                  {1, "the uninstaller's: the person was shown what it deletes, or that there is none, which the elevated step asks Hyper-V again"},
	"internal/installui/worker_windows.go":            {2, "the uninstall's folders, after the VM's removal was agreed"},
	"internal/installer/installer.go":                 {4, "the installer's own download, program and CA file"},
	"internal/apply/apply.go":                         {3, "the agent's own containers and folders of a project, never with volumes"},
	"internal/apply/adopted.go":                       {1, "the containers and networks of an app a person put up, once Symphony says a deploy replaced it; never its data's project, a volume or a file"},
	"internal/apply/removal.go":                       {3, "an environment's containers, volumes and folders, data too: only the projects a removal of Symphony's manifest names, which a person asked for by the environment's name, each thing's own label compared, and none the manifest also keeps"},
	"internal/sandbox/docker/docker.go":               {6, "a ticket's sandbox, by its name, and its container alone when made from an older image (its workspace volume stays); an image no container uses"},
	"internal/sandbox/docker/services.go":             {1, "a ticket's services, by their label"},
	"internal/sandbox/docker/adapters.go":             {3, "the container an adapter's image was copied from, and the copy"},
	"internal/sandbox/macuser/macuser.go":             {1, "a ticket's folders"},
	"internal/sandbox/macuser/adapters.go":            {3, "a fetched adapter"},
	"internal/sandbox/macuser/runtimes.go":            {1, "a fetched runtime"},
	"internal/sandbox/macuser/screen.go":              {1, "a picture's temporary folder"},
	"internal/sandbox/macuser/operatoraccess.go":      {1, "a temporary folder"},
	"internal/sandbox/macuser/desktopprovisioning.go": {3, "temporary folders"},
	"internal/sandbox/runtimecache/runtimecache.go":   {3, "fetched runtimes"},
	"internal/runnerrelease/runnerrelease.go":         {6, "fetched runners"},
}

func TestEveryPlaceThatCanEraseIsKnown(t *testing.T) {
	found := map[string]int{}
	for _, root := range []string{"internal", "cmd"} {
		err := filepath.WalkDir(filepath.Join("..", "..", root), func(path string, entry fs.DirEntry, err error) error {
			if err != nil || entry.IsDir() || !strings.HasSuffix(path, ".go") || strings.HasSuffix(path, "_test.go") {
				return err
			}
			data, err := os.ReadFile(path)
			if err != nil {
				return err
			}
			if places := len(erases.FindAll(data, -1)); places > 0 {
				name, _ := filepath.Rel(filepath.Join("..", ".."), path)
				found[filepath.ToSlash(name)] = places
			}
			return nil
		})
		if err != nil {
			t.Fatal(err)
		}
	}
	for file, places := range found {
		if known := erasing[file]; known.places != places {
			t.Errorf("%s can erase in %d places, %d are known: say in this table why a new one can't take an environment's data", file, places, known.places)
		}
	}
	for file := range erasing {
		if found[file] == 0 {
			t.Errorf("%s erases nothing any more", file)
		}
	}
}

// Only the agent's two ways to a new VM call Recreate, and both hold Symphony's answer.
func TestOnlyTheAgentsTwoPathsRecreateTheVM(t *testing.T) {
	data, err := os.ReadFile(filepath.Join("..", "agent", "machine_mode.go"))
	if err != nil {
		t.Fatal(err)
	}
	if calls := strings.Count(string(data), "a.VM.Recreate("); calls != 2 {
		t.Fatalf("%d calls of Recreate, 2 known (prepareVM for a VM never finished, recreate for a step of Symphony's): each needs its yes", calls)
	}
}
