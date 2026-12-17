package manifest

// Removal is an environment to take off the host: its Compose projects with their containers, networks and named
// volumes, and their folders under the agent's root. Nothing else goes.
type Removal struct {
	ID       string   `json:"id"`
	Projects []string `json:"projects"`
}

// The states of a RemovalReport.
const (
	RemovalDone   = "done"
	RemovalFailed = "failed"
)

// RemovalReport is what became of a removal at the last pass; Error says why something of it is still there.
type RemovalReport struct {
	ID    string `json:"id"`
	State string `json:"state"`
	Error string `json:"error,omitempty"`
}
