package agent

import (
	"encoding/json"
	"net/url"
	"os"
	"path/filepath"

	"github.com/tonypine/symphony/host_agent/internal/commands"
)

// commandAgentAddress is Symphony telling the agent its agent channel moved to another address
// (Symphony's address switched): the agent stores it as its channel's address and, once Symphony
// has the ack, reconnects there. Symphony takes the old address down only once the host's command
// stream connected at the new one.
const commandAgentAddress = "agent.address"

// addressCommand is what agent.address carries beside its type.
type addressCommand struct {
	URL string `json:"url"`
}

// MoveAddress carries out agent.address: it stores the new address in the agent's configuration
// (config/url), so a restart starts there too. A command without an http(s) address is declined;
// one the agent cannot store is refused, and tried again.
func (a *Agent) MoveAddress(command commands.Command) error {
	address, ok := agentAddress(command)
	if !ok {
		return commands.Decline("agent.address carries no http(s) address of the agent channel")
	}
	if err := writeText(filepath.Join(a.ConfigDir, "url"), address); err != nil {
		return err
	}
	a.Log.Printf("agent.address to=%s outcome=stored: the agent reconnects there once Symphony has the ack", address)
	return nil
}

// reconnectAtAddress is told of each command Symphony has the answer to: after an agent.address
// the agent stored, the channel's client and the command stream move to the new address, and the
// stream connects there at once.
func (a *Agent) reconnectAtAddress(command commands.Command, outcome error) {
	if command.Type != commandAgentAddress || outcome != nil {
		return
	}
	address, ok := agentAddress(command)
	if !ok {
		return
	}
	a.machine.mu.Lock()
	a.client.Move(address)
	a.machine.mu.Unlock()
	a.commandStream.Move(address)
	if a.Board != nil {
		a.Board.Record("Symphony's address moved", address)
	}
}

// commandAnswered is the command stream's Answered: an update the agent installed restarts it, an
// address it stored moves its channel.
func (a *Agent) commandAnswered(command commands.Command, outcome error) {
	a.restartAfterUpdate(command, outcome)
	a.reconnectAtAddress(command, outcome)
}

func agentAddress(command commands.Command) (string, bool) {
	var fields addressCommand
	if err := json.Unmarshal(command.Data, &fields); err != nil {
		return "", false
	}
	parsed, err := url.Parse(fields.URL)
	if err != nil || (parsed.Scheme != "https" && parsed.Scheme != "http") || parsed.Host == "" {
		return "", false
	}
	return fields.URL, true
}

// writeText replaces path's content with text, through a file beside it, so a reader never finds
// it half written.
func writeText(path, text string) error {
	temporary := path + ".new"
	if err := os.WriteFile(temporary, []byte(text+"\n"), 0o600); err != nil {
		return err
	}
	return os.Rename(temporary, path)
}
