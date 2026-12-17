package manifest

// Removal is an environment to take off the host: its Compose projects with their containers, networks and named
// volumes, and their folders under the agent's root. Nothing else goes. Projects are those Symphony started: one a
// person started under the same name is not taken. TakenOver are the projects a person started that Symphony took
// over, which go whoever started them. Attempt counts the times a person asked for it: a report says which it is of.
type Removal struct {
	ID        string   `json:"id"`
	Attempt   int      `json:"attempt,omitempty"`
	Projects  []string `json:"projects"`
	TakenOver []string `json:"taken_over,omitempty"`
}

// The states of a RemovalReport.
const (
	RemovalDone   = "done"
	RemovalFailed = "failed"
)

// RemovalReport is what became of a removal at the last pass; Error says why something of it is still there.
type RemovalReport struct {
	ID      string `json:"id"`
	Attempt int    `json:"attempt,omitempty"`
	State   string `json:"state"`
	Error   string `json:"error,omitempty"`
}
