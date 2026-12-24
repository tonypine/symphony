package jobvm

import (
	"context"
	"errors"
	"fmt"
	"maps"
	"slices"
	"strings"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/manifest"
)

// MacosVMs are the Mac's job VMs as they stand, by name, those being made or deleted among them. What a job VM made by an
// earlier agent was made with, and since when it stands so, is left out.
func (m *Machine) MacosVMs(ctx context.Context) ([]manifest.MacosVM, error) {
	vms, err := m.ownVMs(ctx)
	if err != nil {
		return nil, fmt.Errorf("the job VMs: %w", err)
	}
	names, err := m.recordedVMs()
	if err != nil {
		return nil, err
	}
	for name := range vms {
		if strings.HasPrefix(name, NamePrefix) && !slices.Contains(names, name) {
			names = append(names, name)
		}
	}
	m.mu.Lock()
	left := maps.Clone(m.leftover)
	m.mu.Unlock()
	slices.Sort(names)
	listed := []manifest.MacosVM{}
	for _, name := range names {
		kept, _ := m.readVMRecord(name)
		found, there := vms[name]
		if !there && kept.State != stateMaking && kept.State != stateDeleting {
			continue
		}
		vm := manifest.MacosVM{Name: name, Kind: manifest.MacosVMForJobs, Key: strings.TrimPrefix(name, NamePrefix), State: manifest.MacosVMOff,
			Since: kept.Since, MadeAt: kept.MadeAt, CPU: kept.CPUs, MemoryMB: kept.MemoryMB, DiskGB: found.Size}
		switch {
		case kept.State == stateDeleting:
			vm.State = manifest.MacosVMDeleting
		case kept.State == stateMaking && kept.Starting:
			vm.State = manifest.MacosVMStarting
		case kept.State == stateMaking:
			vm.State = manifest.MacosVMMaking
		case found.State == "running":
			vm.State = manifest.MacosVMOn
		default:
			// It stopped by itself, at a time nobody saw.
			vm.Since = ""
		}
		if failed := left[name].failure; failed != nil {
			vm.Failed = failed.Error()
		}
		listed = append(listed, vm)
	}
	return listed, nil
}

// MacosImage is the image the Mac's VMs come from and the job copy they are cloned from. While this agent's is not there, the
// versions and the disk are those of an older one the tickets' VMs are cloned from meanwhile (UseCopy).
func (m *Machine) MacosImage(ctx context.Context) *manifest.MacosImage {
	image := &manifest.MacosImage{Reference: m.Image, Copy: manifest.MacosCopy{State: manifest.MacosCopyMissing}}
	vms, err := m.ownVMs(ctx)
	if err != nil {
		image.Copy = manifest.MacosCopy{State: manifest.MacosCopyFailed, Failed: fmt.Sprintf("This Mac's VMs could not be read: %v", err)}
		return image
	}
	copied := m.jobCopyName()
	_, held := vms[copied]
	m.copying.mu.Lock()
	switch {
	case m.copying.making:
		image.Copy.State = manifest.MacosCopyMaking
	case held && !m.copyMaking().Unfinished():
		image.Copy.State = manifest.MacosCopyReady
	case m.copying.failure != nil:
		image.Copy = manifest.MacosCopy{State: manifest.MacosCopyFailed, Failed: m.copying.failure.Error()}
	}
	m.copying.mu.Unlock()
	if image.Copy.State != manifest.MacosCopyReady {
		copied = ""
		for _, name := range slices.Sorted(maps.Keys(vms)) {
			if strings.HasPrefix(name, JobCopyPrefix) && name != m.jobCopyName() && m.offered(name) != nil {
				copied = name
			}
		}
	}
	offered := m.offered(copied)
	image.MacosVersion, image.XcodeVersion, image.DiskGB = offered[MacosVersionKey], offered["xcode"], vms[copied].Size
	return image
}

// Delete deletes repository's job VM that was made at madeAt, as a person asked, beside: it is no job VM any more once this
// answers nil. One made since is another's and stays. One with a runner in it, or that is being made, is refused.
func (m *Machine) Delete(repository, madeAt string) error {
	name := NamePrefix + repository
	if !repositoryForm.MatchString(repository) {
		return fmt.Errorf("job_vm.delete names no repository: %q", repository)
	}
	if !m.lifecycle.TryLock() {
		return errors.New("The Mac is making or deleting a job VM now.")
	}
	kept, found := m.readVMRecord(name)
	if !found || kept.MadeAt != madeAt {
		m.lifecycle.Unlock()
		m.tellChanged()
		return nil
	}
	m.mu.Lock()
	vm := m.vm
	switch {
	case kept.State == stateDeleting:
	case vm == nil || vm.name != name:
		m.mu.Unlock()
		m.lifecycle.Unlock()
		return errors.New("The Mac's agent has not found its job VMs again since it started.")
	case m.holdsRunner(vm):
		m.mu.Unlock()
		m.lifecycle.Unlock()
		return errors.New("A GitHub job runs in it, or is about to.")
	default:
		m.vm = nil
		m.notify()
	}
	ctx := m.background
	m.mu.Unlock()
	if ctx == nil {
		ctx = context.Background()
	}
	m.forgetListed()
	go func() {
		defer m.lifecycle.Unlock()
		const why = "a person deleted it"
		if err := m.discard(context.WithoutCancel(ctx), name, why); err != nil {
			m.logf("the job VM %s goes (%s), and could not be deleted; it is tried again at the next look: %v", name, why, err)
			return
		}
		m.logf("deleted the job VM %s: %s", name, why)
	}()
	return nil
}

// tellChanged tells Changed that a job VM was made, started, or went, or the job copy did.
func (m *Machine) tellChanged() {
	if m.Changed != nil {
		m.Changed()
	}
}

// timeNow is the time as a job VM's record has it.
func (m *Machine) timeNow() string { return m.now().UTC().Format(time.RFC3339) }
