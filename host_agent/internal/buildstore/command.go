//go:build unix

package buildstore

import (
	"errors"
	"flag"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strings"
	"time"
)

// CommandName is the name this program has as the build store's command.
const CommandName = "symphony-build"

const usage = `Usage: symphony-build --artifact <path> [options] -- <command> [arguments...]
       symphony-build --keep <folder> [--clean] -- <command> [arguments...]

Runs a build once per source tree. Asked for again on the same sources, platform and tools, it puts back what the build
left instead of running it. A command with no --artifact, such as the tests, runs every time, on its --keep folders.

  --artifact <path>   a file or folder the build leaves (repeat for several)
  --input <path>      only these paths feed the build (repeat; default: the whole repository)
  --env <name>        a variable whose value the build depends on (repeat)
  --keep <folder>     the compiler's own folder, kept per branch between GitHub jobs (repeat)
  --clean             only a build made with its --keep folders emptied
`

type repeated []string

func (r *repeated) String() string         { return strings.Join(*r, ", ") }
func (r *repeated) Set(value string) error { *r = append(*r, value); return nil }

// Main is the command: its exit status is the build's.
func Main(arguments []string, stdin io.Reader, stdout, stderr io.Writer) int {
	build, err := parse(arguments, stderr)
	if errors.Is(err, flag.ErrHelp) {
		return 0
	}
	if err != nil {
		fmt.Fprintf(stderr, "symphony-build: %v\n\n%s", err, usage)
		return 2
	}
	store := Store{
		Dir: os.Getenv(StoreVariable), KeptDir: os.Getenv(KeptVariable), Stdin: stdin, Stdout: stdout, Stderr: stderr,
		Tools: ToolVersions, FreeBytes: FreeBytes, Now: time.Now,
	}
	if store.Dir == "" {
		home, err := os.UserHomeDir()
		if err != nil {
			fmt.Fprintf(stderr, "symphony-build: %v\n", err)
			return 2
		}
		store.Dir = filepath.Join(home, ".symphony", "builds")
	}
	return store.Run(build)
}

func parse(arguments []string, stderr io.Writer) (Build, error) {
	var artifacts, inputs, variables, kept repeated
	flags := flag.NewFlagSet(CommandName, flag.ContinueOnError)
	flags.SetOutput(io.Discard)
	flags.Var(&artifacts, "artifact", "")
	flags.Var(&inputs, "input", "")
	flags.Var(&variables, "env", "")
	flags.Var(&kept, "keep", "")
	clean := flags.Bool("clean", false, "")
	if err := flags.Parse(arguments); err != nil {
		if errors.Is(err, flag.ErrHelp) {
			fmt.Fprint(stderr, usage)
		}
		return Build{}, err
	}
	if len(artifacts) == 0 && len(kept) == 0 {
		return Build{}, errors.New("it needs at least one --artifact, or a --keep")
	}
	if flags.NArg() == 0 {
		return Build{}, errors.New("it needs the build's command")
	}
	for _, paths := range []repeated{artifacts, inputs, kept} {
		for index, path := range paths {
			// "." and a path out of the folder would clear or read what is not the build's.
			if !filepath.IsLocal(path) || filepath.Clean(path) == "." {
				return Build{}, fmt.Errorf("%q is not a path inside the build's folder", path)
			}
			paths[index] = filepath.Clean(path)
		}
	}
	dir, err := os.Getwd()
	if err != nil {
		return Build{}, err
	}
	return Build{Dir: dir, Command: flags.Args(), Artifacts: artifacts, Inputs: inputs, Env: variables, Kept: kept, Clean: *clean}, nil
}
