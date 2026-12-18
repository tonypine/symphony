package heavy

import (
	"context"
	"encoding/json"
	"io"
	"net/http"
	"regexp"
)

// Path is where a sandbox's runner asks for a heavy step's turn, on its agent socket: POST {"name", "ticket", "at_once"?}.
// The answer switches the connection (101) to lines of JSON, {"waiting_for": ["SY-12's build"]} each time the steps it
// waits for change, then {"turn": true}. The turn is the connection's: closing it, in the wait or after, gives it back.
const Path = "/run/heavy-step"

// Upgrade is the protocol the connection switches to.
const Upgrade = "symphony-heavy-step"

// maxRequestBytes bounds the request's body.
const maxRequestBytes = 4 << 10

// What a sandbox says of itself is shown on other tickets: only words go.
var (
	stepName   = regexp.MustCompile(`^[A-Za-z][A-Za-z0-9 -]{0,59}$`)
	ticketName = regexp.MustCompile(`^[A-Za-z0-9#/_.-]{1,60}$`)
)

type request struct {
	Name   string `json:"name"`
	Ticket string `json:"ticket"`
	AtOnce bool   `json:"at_once"`
}

// Handler answers Path for the runner of sandbox holder.
func Handler(queue *Queue, holder string) http.Handler {
	return http.HandlerFunc(func(writer http.ResponseWriter, asked *http.Request) {
		if asked.Method != http.MethodPost {
			http.Error(writer, "a heavy step's turn is asked for with POST", http.StatusMethodNotAllowed)
			return
		}
		var step request
		if err := json.NewDecoder(io.LimitReader(asked.Body, maxRequestBytes)).Decode(&step); err != nil {
			http.Error(writer, "the request is not JSON: "+err.Error(), http.StatusBadRequest)
			return
		}
		if !stepName.MatchString(step.Name) || !ticketName.MatchString(step.Ticket) {
			http.Error(writer, "a heavy step needs its name and its ticket", http.StatusBadRequest)
			return
		}
		hijacker, ok := writer.(http.Hijacker)
		if !ok {
			http.Error(writer, "this connection cannot carry a heavy step's turn", http.StatusInternalServerError)
			return
		}
		connection, buffered, err := hijacker.Hijack()
		if err != nil {
			return
		}
		defer connection.Close()
		if _, err := io.WriteString(connection, "HTTP/1.1 101 Switching Protocols\r\nUpgrade: "+Upgrade+"\r\nConnection: Upgrade\r\n\r\n"); err != nil {
			return
		}
		ctx, cancel := context.WithCancel(context.Background())
		defer cancel()
		go func() {
			defer cancel()
			_, _ = io.Copy(io.Discard, buffered)
		}()
		lines := json.NewEncoder(connection)
		giveBack, err := queue.Wait(ctx, Step{Holder: holder, Name: step.Ticket + "'s " + step.Name, AtOnce: step.AtOnce}, func(running []string) {
			_ = lines.Encode(map[string]any{"waiting_for": running})
		})
		if err != nil {
			return
		}
		defer giveBack()
		if err := lines.Encode(map[string]any{"turn": true}); err != nil {
			return
		}
		<-ctx.Done()
	})
}
