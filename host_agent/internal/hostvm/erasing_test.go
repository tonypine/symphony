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
	"internal/hyperv/hyperv.go":                       {9, "Delete runs only from machineVM.delete, for a VM a person deleted in Symphony, and takes that VM's own; Create goes over a VM or a disk only with the making's note; Recreate runs only from machineVM.recreate and machineVM.make, on Symphony's yes for the VM they name; each VM's disk and seed are in its own folder; the rest is the seed"},
	"internal/tart/tart.go":                           {4, "Delete, as hyperv.go; a failed provisioning deletes the VM it was making; and the set-up's copy, when no VM made from it answers"},
	"internal/jobvm/jobcopy.go":                       {4, "the job copy's making VM and a job copy its making note says is not whole, and the older job copies, all by the prefixes no host VM's name can have; the set-up's copy is only cloned from"},
	"internal/jobvm/vm.go":                            {2, "a Mac's job VM, by the prefix no host VM's name can have, once its repository's last runner is removed, or as it is made and fails, or left stopped or silent by an earlier agent; its clone goes over no VM, as tart refuses a name that is there. It holds no environment: GitHub jobs only, whose cache disk stays"},
	"internal/sandbox/ticketvm/ticketvm.go":           {2, "a ticket's VM, by the prefix no host VM's name can have, once Symphony removes the ticket's sandbox; its clone goes over no VM, as tart refuses a name that is there. It holds no environment: a ticket's workspace only"},
	"internal/tart/copies.go":                         {3, "the copy of a set-up VM, which holds nothing of a host, and those of older set-ups, by the prefix no host VM's name can have; and Create's clone, which goes over a VM only with the making's note (as hyperv.go)"},
	"internal/hostvm/fleet.go":                        {1, "the machine's own folder of a VM a person deleted, once its driver removed it (RemoveFiles)"},
	"internal/hyperv/copies.go":                       {2, "as tart/copies.go: files of the images folder with the copies' prefix"},
	"internal/installui/removevm.go":                  {1, "the uninstaller's: the person was shown what it deletes of each VM, or that there is none, and the elevated step stops at one they were not shown"},
	"internal/installui/worker_windows.go":            {2, "the uninstall's folders, after the VM's removal was agreed"},
	"internal/installer/installer.go":                 {4, "the installer's own download, program and CA file"},
	"internal/apply/apply.go":                         {3, "the agent's own containers and folders of a project, never with volumes"},
	"internal/apply/adopted.go":                       {1, "the containers and networks of an app a person put up, once Symphony says a deploy replaced it; never its data's project, a volume or a file"},
	"internal/apply/datacopy.go":                      {1, "the file a copy was brought in, inside the new database's container"},
	"internal/apply/sitedata.go":                      {3, "the mark of a finished copy; and an old copy's containers and volumes, once a person asked for it by name and the move has ended"},
	"internal/apply/removal.go":                       {3, "an environment's containers, volumes and folders, data too: only the projects a removal of Symphony's manifest names, which a person asked for by the environment's name, each thing's own label compared, and none the manifest also keeps"},
	"internal/apply/volumes.go":                       {1, "the images of a project's volumes, only as removal.go and sitedata.go's removal go on, once Docker's volumes of it are gone and each image is unmounted; one that can't be unmounted is kept"},
	"internal/apply/filestorage.go":                   {4, "what came of a copy that was cut short, in its own folder; and the buckets a copy takes the place of, which hold nothing or have the mark of an earlier copy, asked again once the server is stopped: a file storage that took writes has no mark, and is kept"},
	"internal/sandbox/docker/docker.go":               {8, "a ticket's sandbox, by its name, with its volumes, and its container alone when made from an older image (its volumes stay); an image no container uses; the folders an older agent made per lockfile hash, by that name"},
	"internal/sandbox/docker/folders.go":              {2, "the container a ticket's volumes were filled through, by its name; and, inside a ticket's sandbox, the records of processes that ended with the container before"},
	"internal/sandbox/docker/services.go":             {1, "a ticket's services, by their label"},
	"internal/sandbox/docker/vmchecks.go":             {1, "the image of a new VM's check, by its name"},
	"internal/sandbox/docker/adapters.go":             {3, "the container an adapter's image was copied from, and the copy"},
	"internal/sandbox/macuser/macuser.go":             {1, "a ticket's folders"},
	"internal/githubrunner/containers.go":             {3, "an ended GitHub job's container and network, by its runner's id, its caches stay; and older images of the runner"},
	"internal/githubrunner/disks.go":                  {2, "an ended GitHub job's volumes, by its runner's label, and the uncapped volumes its repository's jobs had in the place before; the files under them stay for its repository's next job, made again for another size, and removed, those unused longest first and never one a runner has, when the VM has no room for the next job's"},
	"internal/sandbox/macuser/vmsetup.go":             {4, "temporary folders of a new VM's set-up, and the agent's own Python of another version, which only the set-up puts there"},
	"internal/sandbox/macuser/vmchecks.go":            {1, "a temporary folder"},
	"internal/sandbox/macuser/adapters.go":            {3, "a fetched adapter"},
	"internal/sandbox/macuser/runtimes.go":            {1, "a fetched runtime"},
	"internal/sandbox/macuser/screen.go":              {1, "a picture's temporary folder"},
	"internal/sandbox/macuser/operatoraccess.go":      {1, "a temporary folder"},
	"internal/sandbox/macuser/desktopprovisioning.go": {5, "temporary folders, and the input helper's old build in the Symphony folder"},
	"internal/linuxsetup/linuxsetup.go":               {1, "a temporary folder"},
	"internal/sandbox/runtimecache/runtimecache.go":   {3, "fetched runtimes"},
	"internal/runnerrelease/tarball.go":               {1, "the folder a release is unpacked in before it takes its place"},
	"internal/sandbox/vmuser/vmuser.go":               {1, "a temporary folder, inside a ticket's VM"},
	"internal/buildstore/buildstore.go":               {3, "symphony-build, which runs in a ticket's sandbox or a GitHub job, never on a host that holds environments: what a build leaves, inside its working copy and never files git tracks; and a build in the store's own folder"},
	"internal/buildstore/disk.go":                     {5, "as buildstore.go: the store's own folder, and the copy of a build it puts in its place"},
	"internal/buildstore/kept.go":                     {1, "as buildstore.go: a compiler's own folder, for a clean build"},
	"internal/buildstore/key.go":                      {2, "as buildstore.go: a temporary folder; and git rm --cached on an index of its own, which touches no file"},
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

// Only the agent's two ways to a new VM call Recreate, and both hold Symphony's answer for the VM they name.
func TestOnlyTheAgentsTwoPathsRecreateTheVM(t *testing.T) {
	sources, err := filepath.Glob(filepath.Join("..", "agent", "*.go"))
	if err != nil || len(sources) == 0 {
		t.Fatalf("the agent's sources: %d, %v", len(sources), err)
	}
	calls := 0
	for _, source := range sources {
		if strings.HasSuffix(source, "_test.go") {
			continue
		}
		data, err := os.ReadFile(source)
		if err != nil {
			t.Fatal(err)
		}
		calls += strings.Count(string(data), ".Recreate(")
	}
	if calls != 2 {
		t.Fatalf("%d calls of Recreate, 2 known (make for a VM never finished, recreate for a step of Symphony's): each needs its yes", calls)
	}
}

// One place deletes a host VM for good: a person's vm.delete, kept on the machine's disk before.
func TestOnlyAPersonsDeletionDeletesTheVM(t *testing.T) {
	sources, err := filepath.Glob(filepath.Join("..", "agent", "*.go"))
	if err != nil || len(sources) == 0 {
		t.Fatalf("the agent's sources: %d, %v", len(sources), err)
	}
	calls := map[string]int{}
	for _, source := range sources {
		data, err := os.ReadFile(source)
		if err != nil {
			t.Fatal(err)
		}
		if count := strings.Count(string(data), "driver.Delete("); count > 0 && !strings.HasSuffix(source, "_test.go") {
			calls[filepath.Base(source)] = count
		}
	}
	if len(calls) != 1 || calls["machine_deletion.go"] != 1 {
		t.Fatalf("calls of Delete: %v", calls)
	}
}
