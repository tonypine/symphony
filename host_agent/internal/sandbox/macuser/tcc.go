//go:build !windows

package macuser

import (
	"context"
	"encoding/binary"
	"encoding/hex"
	"fmt"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"sort"
	"strings"
)

// A window test's runner (the UI test bundle's <id>.xctrunner app, signed ad hoc, so its code
// changes with every build) needs the OS's Accessibility, and Screen Recording to read the screen,
// to drive the desktop. The suite's manifest names the grants it needs (e2e.grants); the agent, root,
// writes them into the system's TCC database for the runner apps the job's build made, by bundle
// identifier (an identifier code requirement, as scripts/qa-vm/provision.sh does), once the job holds
// the desktop lock, and takes them back when its tests end. The system's database is writable only
// with System Integrity Protection off (the host VMs): the host offers CapabilityTCCGrants then, and
// a run whose suite needs grants goes only to such a host.

// CapabilityTCCGrants is offered while the agent can write the system's TCC database.
const CapabilityTCCGrants = "tcc-grants"

// DefaultTCCDatabase is the system's TCC database, where Accessibility and Screen Recording are.
const DefaultTCCDatabase = "/Library/Application Support/com.apple.TCC/TCC.db"

// tccServices are the grants a desktop job may ask for (e2e.grants), by their TCC service.
var tccServices = map[string]string{
	"accessibility":  "kTCCServiceAccessibility",
	"screen-capture": "kTCCServiceScreenCapture",
}

// runnerID is a UI test runner's bundle identifier: only those are ever granted.
var runnerID = regexp.MustCompile(`^[A-Za-z0-9][A-Za-z0-9.-]{0,200}\.xctrunner$`)

// tccWritable says whether the agent can write the system's TCC database.
func (d *Driver) tccWritable() bool {
	file, err := os.OpenFile(d.TCCDatabase, os.O_RDWR, 0)
	if err != nil {
		return false
	}
	file.Close()
	return true
}

// tccGrantServices are the TCC services of grants, sorted, or why one is not a grant a job asks for.
func tccGrantServices(grants []string) ([]string, error) {
	services := make([]string, 0, len(grants))
	for _, grant := range grants {
		service, found := tccServices[grant]
		if !found {
			names := make([]string, 0, len(tccServices))
			for name := range tccServices {
				names = append(names, name)
			}
			sort.Strings(names)
			return nil, fmt.Errorf("the desktop job asks for the grant %q, which is none a desktop job gets (%s)", grant, strings.Join(names, ", "))
		}
		if !slices.Contains(services, service) {
			services = append(services, service)
		}
	}
	sort.Strings(services)
	return services, nil
}

// identifierRequirement is the compiled code requirement `identifier "<id>"`, as `csreq -b` writes
// it: the requirement blob's magic and length, the expression form, the identifier operation and the
// identifier, its length first, padded to 4 bytes.
func identifierRequirement(id string) []byte {
	padded := (len(id) + 3) &^ 3
	blob := make([]byte, 20+padded)
	binary.BigEndian.PutUint32(blob[0:], 0xfade0c00)
	binary.BigEndian.PutUint32(blob[4:], uint32(len(blob)))
	binary.BigEndian.PutUint32(blob[8:], 1)
	binary.BigEndian.PutUint32(blob[12:], 2)
	binary.BigEndian.PutUint32(blob[16:], uint32(len(id)))
	copy(blob[20:], id)
	return blob
}

// testRunners are the bundle identifiers of the UI test runner apps (*-Runner.app) a build made in
// products (the run file's folder: one folder per configuration below it), each in the home.
func (d *Driver) testRunners(ctx context.Context, home, products string) ([]string, error) {
	apps, _ := filepath.Glob(filepath.Join(products, "*", "*-Runner.app"))
	var ids []string
	for _, app := range apps {
		resolved, err := filepath.EvalSymlinks(app)
		if err != nil || !strings.HasPrefix(resolved, home+"/") {
			continue
		}
		output, err := d.run(ctx, d.Tools.Plutil, "-extract", "CFBundleIdentifier", "raw", "-o", "-", filepath.Join(resolved, "Contents", "Info.plist"))
		if err != nil {
			return nil, fmt.Errorf("the bundle identifier of %s: %w", app, err)
		}
		id := strings.TrimSpace(string(output))
		if !runnerID.MatchString(id) {
			return nil, fmt.Errorf("%s's bundle identifier %q is not a UI test runner's (<id>.xctrunner)", app, id)
		}
		if !slices.Contains(ids, id) {
			ids = append(ids, id)
		}
	}
	if len(ids) == 0 {
		return nil, fmt.Errorf("no UI test runner (*-Runner.app) in %s to grant", products)
	}
	sort.Strings(ids)
	return ids, nil
}

// grantTCC gives each runner of ids each of services in the system's TCC database, and answers how
// to take back what it gave. A grant the database already held (provisioning's) is kept as it is and
// never taken back.
func (d *Driver) grantTCC(ctx context.Context, ticket string, services, ids []string) (revoke func(), err error) {
	type grant struct{ service, id string }
	var given []grant
	revoke = func() {
		for _, g := range given {
			if _, err := d.run(context.Background(), d.Tools.Sqlite3, d.TCCDatabase,
				fmt.Sprintf("DELETE FROM access WHERE service = '%s' AND client = '%s' AND client_type = 0", g.service, g.id)); err != nil {
				d.Log.Printf("sandbox %s: TCC: %s for %s could not be taken back after its desktop job: %v", ticket, g.service, g.id, err)
				continue
			}
			d.Log.Printf("sandbox %s: TCC: took back %s from %s after its desktop job's tests", ticket, g.service, g.id)
		}
	}
	for _, id := range ids {
		if !runnerID.MatchString(id) {
			revoke()
			return nil, fmt.Errorf("%q is not a UI test runner's bundle identifier", id)
		}
		csreq := hex.EncodeToString(identifierRequirement(id))
		for _, service := range services {
			held, err := d.run(ctx, d.Tools.Sqlite3, d.TCCDatabase,
				fmt.Sprintf("SELECT 1 FROM access WHERE service = '%s' AND client = '%s' AND client_type = 0 AND auth_value = 2", service, id))
			if err != nil {
				revoke()
				return nil, fmt.Errorf("the TCC database: %w", err)
			}
			if strings.TrimSpace(string(held)) == "1" {
				d.Log.Printf("sandbox %s: TCC: %s already holds %s (kept, never taken back)", ticket, id, service)
				continue
			}
			if _, err := d.run(ctx, d.Tools.Sqlite3, d.TCCDatabase, fmt.Sprintf(
				"INSERT OR REPLACE INTO access (service, client, client_type, auth_value, auth_reason, auth_version, csreq, flags, last_modified) "+
					"VALUES ('%s', '%s', 0, 2, 4, 1, X'%s', 0, CAST(strftime('%%s', 'now') AS INTEGER))", service, id, csreq)); err != nil {
				revoke()
				return nil, fmt.Errorf("granting %s to %s in the TCC database: %w", service, id, err)
			}
			given = append(given, grant{service, id})
			d.Log.Printf("sandbox %s: TCC: granted %s to %s (identifier requirement) for its desktop job's tests", ticket, service, id)
		}
	}
	return revoke, nil
}
