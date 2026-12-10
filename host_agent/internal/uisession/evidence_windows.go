package uisession

import "net/http"

// serveEvidence: a Windows host keeps no evidence for a sandbox.
func (s *Server) serveEvidence(writer http.ResponseWriter, request *http.Request) {
	http.Error(writer, "this host keeps no evidence", http.StatusNotFound)
}
