//go:build !windows

package uisession

import (
	"errors"
	"fmt"
	"net/http"
	"path/filepath"
	"strconv"
	"strings"

	"github.com/tonypine/symphony/host_agent/internal/beneath"
)

// maxEvidenceBytes bounds one file read back: a picture, a tree or a report.
const maxEvidenceBytes = 64 << 20

// serveEvidence answers one file of a pass's evidence folder under EvidenceRoot. The adapter that
// wrote it is not trusted with the host: every step of the path is opened without following a link,
// and only a plain file of a user the adapters run as is read.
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
	users, err := s.EvidenceUsers(request.Context())
	if err == nil && len(users) == 0 {
		err = errors.New("no user whose adapter wrote evidence is left")
	}
	if err != nil {
		http.Error(writer, fmt.Sprintf("whose evidence to read: %v", err), http.StatusInternalServerError)
		return
	}
	contents, err := readEvidence(s.EvidenceRoot, pass, name, users)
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

// readEvidence reads relative, in the folder of pass under root, when it is a file of one of users.
func readEvidence(root, pass, relative string, users []int) ([]byte, error) {
	steps := strings.Split(filepath.Clean(relative), "/")
	last := len(steps) - 1
	folder, err := beneath.Open(root, append([]string{pass}, steps[:last]...)...)
	if err != nil {
		return nil, err
	}
	defer folder.Close()
	return folder.Read(steps[last], users, maxEvidenceBytes)
}
