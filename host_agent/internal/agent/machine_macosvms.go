package agent

import (
	"context"
	"encoding/json"
	"fmt"

	"github.com/tonypine/symphony/host_agent/internal/commands"
	"github.com/tonypine/symphony/host_agent/internal/manifest"
)

// macosVMMaker makes a Mac's VMs on demand and lists them as they stand: its tickets' (ticketvm.Driver) or its job VMs
// (jobvm.Machine).
type macosVMMaker interface {
	MacosVMs(ctx context.Context) ([]manifest.MacosVM, error)
}

// macosImageKeeper has the image and the copy a Mac's VMs are made from (jobvm.Machine).
type macosImageKeeper interface {
	MacosImage(ctx context.Context) *manifest.MacosImage
}

// putMacosVMs puts in report the VMs the Mac made on demand and what it makes them from; nothing on any other machine, nor
// of a list that could not be read whole.
func (a *Agent) putMacosVMs(ctx context.Context, report *manifest.Report) {
	if image, ok := a.GitHubJobs.(macosImageKeeper); ok {
		report.MacosImage = image.MacosImage(ctx)
	}
	var listed *[]manifest.MacosVM
	for _, maker := range []any{a.Sandboxes, a.GitHubJobs} {
		maker, ok := maker.(macosVMMaker)
		if !ok {
			continue
		}
		vms, err := maker.MacosVMs(ctx)
		if err != nil {
			a.Log.Printf("the Mac's VMs: %v", err)
			return
		}
		if listed == nil {
			listed = &[]manifest.MacosVM{}
		}
		*listed = append(*listed, vms...)
	}
	report.MacosVMs = listed
}

// commandJobVMDelete deletes a repository's job VM, as a person asked in Symphony.
const commandJobVMDelete = "job_vm.delete"

// jobVMDeleter deletes job VMs a person asks to (jobvm.Machine.Delete).
type jobVMDeleter interface {
	Delete(repository, madeAt string) error
}

// deleteJobVM takes a job_vm.delete: the job VM of the repository that was made at made_at, and no other. It goes beside,
// and is gone in the report that follows.
func (a *Agent) deleteJobVM(command commands.Command) error {
	jobs, ok := a.GitHubJobs.(jobVMDeleter)
	if !ok {
		return commands.Decline("this machine runs no GitHub jobs")
	}
	var body struct {
		Repository string `json:"repository"`
		MadeAt     string `json:"made_at"`
	}
	if err := json.Unmarshal(command.Data, &body); err != nil {
		return fmt.Errorf("a job_vm.delete that can't be read: %w", err)
	}
	if err := jobs.Delete(body.Repository, body.MadeAt); err != nil {
		return commands.Decline(err.Error())
	}
	return nil
}
