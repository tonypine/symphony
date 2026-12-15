//go:build !windows

package macuser

import (
	"context"
	"encoding/json"
	"net/http"
	"strconv"
	"strings"
)

// PortHolderPath is the route a sandbox's runner asks which process listens on a TCP port of the
// host: GET /run/port-holder?port=N on its desktop socket. Seatbelt denies the runner any look at a
// process outside its sandbox, so the agent looks, outside it, with lsof and ps. The runner's app
// environment (SymphonyElixir.Runner.AppEnvironment) names the holder of the port its server needs
// in the fault it reports, and stops it only when its own record names that process group.
const PortHolderPath = "/run/port-holder"

// portHolder is one process listening on a port: the answer, or {"holder": null} for none.
type portHolder struct {
	PID     int    `json:"pid"`
	PGID    int    `json:"pgid"`
	User    string `json:"user"`
	Command string `json:"command"`
}

func (d *Driver) servePortHolder(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet {
		http.Error(w, "GET only", http.StatusMethodNotAllowed)
		return
	}
	port, err := strconv.Atoi(r.URL.Query().Get("port"))
	if err != nil || port < 1 || port > 65535 {
		http.Error(w, "port is a TCP port number", http.StatusBadRequest)
		return
	}
	ctx, cancel := context.WithTimeout(r.Context(), controlTimeout)
	defer cancel()
	holder, err := d.lookupPortHolder(ctx, port)
	if err != nil {
		http.Error(w, err.Error(), http.StatusInternalServerError)
		return
	}
	w.Header().Set("Content-Type", "application/json")
	if holder == nil {
		_, _ = w.Write([]byte(`{"holder":null}`))
		return
	}
	_ = json.NewEncoder(w).Encode(holder)
}

// lookupPortHolder is the process listening on port, nil when none does: lsof answers 1 when
// nothing listens, and a holder gone before ps reads it is none too.
func (d *Driver) lookupPortHolder(ctx context.Context, port int) (*portHolder, error) {
	pids, err := d.run(ctx, d.Tools.Lsof, "-nP", "-iTCP:"+strconv.Itoa(port), "-sTCP:LISTEN", "-t")
	if err != nil {
		if exitCode(err) == 1 {
			return nil, nil
		}
		return nil, err
	}
	fields := strings.Fields(string(pids))
	if len(fields) == 0 {
		return nil, nil
	}
	pid, err := strconv.Atoi(fields[0])
	if err != nil {
		return nil, nil
	}
	described, err := d.run(ctx, d.Tools.Ps, "-o", "pgid=,user=,comm=", "-p", strconv.Itoa(pid))
	if err != nil {
		return nil, nil
	}
	// pgid, user, then the command, which may hold spaces.
	parts := strings.Fields(string(described))
	if len(parts) < 3 {
		return nil, nil
	}
	pgid, err := strconv.Atoi(parts[0])
	if err != nil {
		return nil, nil
	}
	return &portHolder{PID: pid, PGID: pgid, User: parts[1], Command: strings.Join(parts[2:], " ")}, nil
}
