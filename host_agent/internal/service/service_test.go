package service

import (
	"context"
	"errors"
	"testing"
)

func TestRunRunsUntilTheRunEnds(t *testing.T) {
	want := errors.New("enrolment refused")
	var live bool
	if err := Run(func(ctx context.Context) error { live = ctx.Err() == nil; return want }); !errors.Is(err, want) {
		t.Fatalf("err = %v", err)
	}
	if !live {
		t.Fatal("the run's context is live while it runs")
	}
	if Name != "symphony-agent" {
		t.Fatal("the installer makes the symphony-agent service")
	}
}
