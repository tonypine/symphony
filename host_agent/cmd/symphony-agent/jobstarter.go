package main

import (
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"os/signal"
	"syscall"
)

// jobStarterName is the agent's own program under the name the job copy holds it at (jobvm.JobStarter): run so, it is the
// job starter, the program of each runner's launchd job in a job VM. macOS's screen grants are the job starter's (the job
// copy's recipe, jobvm.MakeJobCopy), so it starts the job as its child and stays, the responsible process of all the job starts:
// a program that replaced itself with the job would leave the grants behind.
const jobStarterName = "job-starter"

// startJob runs command (a program and its arguments) as the job starter's child, with its standard input, output and
// error, passes on the signals that end it, and answers how it ended: its status, or 128 and the signal's number.
func startJob(command []string, failures io.Writer) int {
	if len(command) == 0 {
		fmt.Fprintln(failures, "job-starter: no program to start")
		return 2
	}
	job := exec.Command(command[0], command[1:]...)
	job.Stdin, job.Stdout, job.Stderr = os.Stdin, os.Stdout, os.Stderr
	ending := make(chan os.Signal, 4)
	signal.Notify(ending, syscall.SIGTERM, syscall.SIGINT, syscall.SIGHUP)
	defer signal.Stop(ending)
	if err := job.Start(); err != nil {
		fmt.Fprintf(failures, "job-starter: %s could not start: %v\n", command[0], err)
		return 127
	}
	go func() {
		for received := range ending {
			_ = job.Process.Signal(received)
		}
	}()
	err := job.Wait()
	var exit *exec.ExitError
	switch {
	case err == nil:
		return 0
	case errors.As(err, &exit):
		if status, ok := exit.Sys().(syscall.WaitStatus); ok && status.Signaled() {
			return 128 + int(status.Signal())
		}
		return exit.ExitCode()
	}
	fmt.Fprintf(failures, "job-starter: waiting for %s: %v\n", command[0], err)
	return 1
}
