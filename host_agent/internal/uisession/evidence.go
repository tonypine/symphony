//go:build !windows

package uisession

import (
	"errors"
	"fmt"
	"io"
	"net/http"
	"path/filepath"
	"strconv"
	"strings"

	"golang.org/x/sys/unix"
)

// maxEvidenceBytes bounds one file read back: a picture, a tree or a report.
const maxEvidenceBytes = 64 << 20

// serveEvidence answers one file of a pass's evidence folder under EvidenceRoot. The adapter that
// wrote it is not trusted with the host: every step of the path is opened without following a link,
// and only a regular file is read.
func (s *Server) serveEvidence(writer http.ResponseWriter, request *http.Request) {
	if request.Method != http.MethodGet {
		http.Error(writer, "evidence is read with GET", http.StatusMethodNotAllowed)
		return
	}
	if s.EvidenceRoot == "" {
		http.Error(writer, "this sandbox's evidence is in the sandbox", http.StatusNotFound)
		return
	}
	pass := request.URL.Query().Get("pass")
	name := request.URL.Query().Get("name")
	if !passName.MatchString(pass) {
		http.Error(writer, fmt.Sprintf("%q is not a pass id", pass), http.StatusBadRequest)
		return
	}
	if !isRelativeInside(name) {
		http.Error(writer, fmt.Sprintf("%q is not a path inside the pass's evidence", name), http.StatusBadRequest)
		return
	}
	contents, err := readBeneath(s.EvidenceRoot, filepath.Join(pass, name))
	if err != nil {
		http.Error(writer, err.Error(), http.StatusNotFound)
		return
	}
	writer.Header().Set("Content-Type", "application/octet-stream")
	// A length, never chunks: the runner reads the body by it.
	writer.Header().Set("Content-Length", strconv.Itoa(len(contents)))
	_, _ = writer.Write(contents)
}

func isRelativeInside(name string) bool {
	return name != "" && !filepath.IsAbs(name) && !parentStep.MatchString(name) && !strings.ContainsRune(name, 0)
}

// readBeneath reads root/relative, opening each step with O_NOFOLLOW from the one before, so no link
// anywhere on the path leads outside root.
func readBeneath(root, relative string) ([]byte, error) {
	directory, err := unix.Open(root, unix.O_RDONLY|unix.O_DIRECTORY|unix.O_CLOEXEC, 0)
	if err != nil {
		return nil, fmt.Errorf("the evidence folder: %w", err)
	}
	parts := strings.Split(filepath.Clean(relative), "/")
	for _, part := range parts[:len(parts)-1] {
		next, err := unix.Openat(directory, part, unix.O_RDONLY|unix.O_DIRECTORY|unix.O_NOFOLLOW|unix.O_CLOEXEC, 0)
		unix.Close(directory)
		if err != nil {
			return nil, fmt.Errorf("%s: %w", relative, err)
		}
		directory = next
	}
	descriptor, err := unix.Openat(directory, parts[len(parts)-1], unix.O_RDONLY|unix.O_NOFOLLOW|unix.O_NONBLOCK|unix.O_CLOEXEC, 0)
	unix.Close(directory)
	if err != nil {
		return nil, fmt.Errorf("%s: %w", relative, err)
	}
	defer unix.Close(descriptor)
	var status unix.Stat_t
	if err := unix.Fstat(descriptor, &status); err != nil {
		return nil, err
	}
	if status.Mode&unix.S_IFMT != unix.S_IFREG {
		return nil, fmt.Errorf("%s is not a file", relative)
	}
	if status.Size > maxEvidenceBytes {
		return nil, fmt.Errorf("%s is larger than %d bytes", relative, maxEvidenceBytes)
	}
	contents := make([]byte, 0, status.Size)
	buffer := make([]byte, 64<<10)
	for {
		read, err := unix.Read(descriptor, buffer)
		if read > 0 {
			contents = append(contents, buffer[:read]...)
		}
		if read == 0 || errors.Is(err, io.EOF) {
			return contents, nil
		}
		if err != nil && !errors.Is(err, unix.EINTR) {
			return nil, err
		}
		if len(contents) > maxEvidenceBytes {
			return nil, fmt.Errorf("%s is larger than %d bytes", relative, maxEvidenceBytes)
		}
	}
}
