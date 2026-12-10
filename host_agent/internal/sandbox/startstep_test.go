package sandbox

import (
	"context"
	"errors"
	"reflect"
	"testing"
)

// recordedSteps keeps what it is told, one line each.
type recordedSteps struct{ told []string }

func (r *recordedSteps) Begin(step string) { r.told = append(r.told, "begin "+step) }
func (r *recordedSteps) End(step string, err error) {
	if err != nil {
		r.told = append(r.told, "fail "+step+": "+err.Error())
		return
	}
	r.told = append(r.told, "end "+step)
}
func (r *recordedSteps) Cached(step string) { r.told = append(r.told, "cached "+step) }
func (r *recordedSteps) Progress(step string, done, total int64) {
	r.told = append(r.told, "progress "+step)
}

func TestTheSetupStepsAContextCarriesAreToldAndOneWithoutIsToldNothing(t *testing.T) {
	steps := &recordedSteps{}
	ctx := WithSetupSteps(context.Background(), steps)
	end := BeginStep(ctx, StepPullImage)
	StepProgress(ctx, StepPullImage, 1, 2)
	end(nil)
	BeginStep(ctx, InstallStep("node", "22"))(errors.New("no network"))
	CachedStep(ctx, StepDownloadRunner)
	want := []string{"begin Pull the run image", "progress Pull the run image", "end Pull the run image", "begin Install node 22", "fail Install node 22: no network", "cached Download the runner"}
	if !reflect.DeepEqual(steps.told, want) {
		t.Fatalf("told %v", steps.told)
	}

	plain := context.Background()
	BeginStep(plain, StepPullImage)(nil)
	StepProgress(plain, StepPullImage, 1, 2)
	CachedStep(plain, StepPullImage)
}
