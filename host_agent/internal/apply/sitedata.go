package apply

import (
	"context"
	"errors"
	"fmt"
	"slices"
	"strings"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/manifest"
)

// The data services a site's data is in, as Symphony names them.
const (
	postgresService = "postgres"
	redisService    = "redis"
)

const (
	// connectionsWithin is how long the connections opened before a change of a database's writes have to come to rest
	// by themselves; one that is still busy then is ended.
	connectionsWithin = 5 * time.Second
	// restingFor is how long a connection has asked nothing when it is at rest: one just opened, or between two
	// questions of the same visit, is about to ask. Halfway through connectionsWithin, a moment between two is enough.
	restingFor = "1 second"
	// refusingWrites is how many replicas Redis asks for before it takes a write: more than it can have. One that
	// is being copied counts as a replica for a moment.
	refusingWrites = "1000000"
	// readOnlyDone is the comment of the site's role once its database is read-only.
	readOnlyDone = "symphony: read only"
	// copyMark is how a database or a Redis that a copy filled is known until it is a site's own: only such a one, or an
	// empty one, is ever copied over.
	copyMark = "symphony copy"
	// redisCopyMark is copyMark's file in the volume of a Redis.
	redisCopyMark = "/data/symphony-copy"
)

// dataService is the container of a service a site's data is in.
type dataService struct{ project, name, container string }

// SiteData brings the data of each site that is being moved, or was, to the state Symphony wants it in, and says how
// each one is.
//
// A postgres that is read-only is so by the setting of its role, which outlives a restart; a Redis is so until it is
// restarted, so each pass sets it again. A file storage is so by a mark in its volume, which its server reads as it starts,
// so it is restarted once. None makes a container anew. Data whose app (one of deploys) has a service
// that is to be idle and still runs keeps its writes: that service could not keep what it is doing.
func (a Applier) SiteData(ctx context.Context, wanted []manifest.SiteData, deploys []manifest.Deploy) []manifest.SiteDataReport {
	reports := make([]manifest.SiteDataReport, 0, len(wanted))
	for _, data := range wanted {
		report := manifest.SiteDataReport{ID: data.ID, Project: data.Project, State: data.State}
		if err := a.settle(ctx, data, deploys); err != nil {
			report.State, report.Error = manifest.SiteDataFailed, err.Error()
		} else {
			report.Enforced = data.Enforced
		}
		reports = append(reports, report)
	}
	return reports
}

func (a Applier) settle(ctx context.Context, data manifest.SiteData, deploys []manifest.Deploy) error {
	switch data.State {
	case manifest.SiteDataReadOnly:
		for _, deploy := range deploys {
			if deploy.Data != data.Project {
				continue
			}
			if busy, err := a.runningIdle(ctx, deploy); err != nil || len(busy) > 0 {
				return errors.Join(err, fmt.Errorf("%s still runs", strings.Join(serviceNames(busy), ", ")))
			}
		}
		if err := a.eachDataService(ctx, data, a.refuseWrites); err != nil || !data.Enforced {
			return err
		}
		return a.eachDataService(ctx, data, a.enforceReadOnly)
	case manifest.SiteDataWritable:
		return a.eachDataService(ctx, data, a.allowWrites)
	case manifest.SiteDataStopped:
		return a.stopData(ctx, data)
	case manifest.SiteDataRemoved:
		return a.removeData(ctx, data)
	}
	return fmt.Errorf("this agent knows no state %q of a site's data", data.State)
}

// runningIdle are the containers of deploy that run though they are to be idle.
func (a Applier) runningIdle(ctx context.Context, deploy manifest.Deploy) ([]listedContainer, error) {
	if len(deploy.Idle) == 0 {
		return nil, nil
	}
	containers, err := a.listed(ctx, deploy.Project.Name)
	return slices.DeleteFunc(containers, func(container listedContainer) bool {
		return !slices.Contains(deploy.Idle, container.service) || container.state != "running" && container.state != "restarting"
	}), err
}

func serviceNames(containers []listedContainer) []string {
	names := make([]string, 0, len(containers))
	for _, container := range containers {
		names = append(names, container.service)
	}
	return names
}

func (a Applier) eachDataService(ctx context.Context, data manifest.SiteData, do func(ctx context.Context, of dataService) error) error {
	for _, service := range data.Services {
		container, err := a.containerOf(ctx, data.Project, service)
		if err != nil {
			return err
		}
		if container.state != "running" {
			return fmt.Errorf("%s of %s does not run", service, data.Project)
		}
		if err := do(ctx, dataService{data.Project, service, container.id}); err != nil {
			return fmt.Errorf("%s: %w", service, err)
		}
	}
	return nil
}

func (a Applier) refuseWrites(ctx context.Context, of dataService) error {
	switch of.name {
	case postgresService:
		return a.setRole(ctx, of.container, "ALTER ROLE app SET default_transaction_read_only = on", readOnlyDone)
	case redisService:
		return a.redisWrites(ctx, of.container, refusingWrites)
	case fileStorageService:
		return a.refuseFileWrites(ctx, of.project, of.container)
	}
	return errors.New("Symphony can't stop its writes")
}

func (a Applier) allowWrites(ctx context.Context, of dataService) error {
	container := of.container
	switch of.name {
	case postgresService:
		if err := a.restoreAccount(ctx, container); err != nil {
			return err
		}
		if marked, err := a.marked(ctx, container); err != nil {
			return err
		} else if marked {
			if _, err := a.sql(ctx, container, postgresService, "COMMENT ON DATABASE app IS NULL"); err != nil {
				return err
			}
		}
		if err := a.setRole(ctx, container, "ALTER ROLE app RESET default_transaction_read_only", "symphony: writable"); err != nil {
			return err
		}
		// Every connection of before is gone, those of the account that only read with them.
		_, err := a.sql(ctx, container, postgresService, "DROP ROLE IF EXISTS "+readerRole)
		return err
	case redisService:
		if output, err := a.Run(ctx, "", "exec", container, "rm", "-f", redisCopyMark); err != nil {
			return fmt.Errorf("%w: %s", err, strings.TrimSpace(string(output)))
		}
		return a.redisWrites(ctx, container, "0")
	case fileStorageService:
		return a.allowFileWrites(ctx, of.project, container)
	}
	return errors.New("Symphony can't allow its writes")
}

// The roles a Postgres has beside the site's own while its read-only state is enforced.
const (
	// ownerRole is the site's own account, the superuser that owns all of it, under the name it has meanwhile.
	ownerRole = "symphony_owner"
	// switchRole carries the change out, since no session renames its own role. It has no password, so only the
	// container's own socket lets it in, and it is dropped once the site has its account back.
	switchRole = "symphony_switch"
	// readerRole is the account that only read, from when the site has its own back until the connections opened with it
	// are gone: a role that is dropped fails what they are asking.
	readerRole = "symphony_reader"
)

// takeAccount puts an account that reads everything and may write nothing in the place of the site's, under its name and
// password, in one transaction: the site's own is the server's first superuser, which nothing in SQL keeps from writing
// and which Postgres lets no one demote.
const takeAccount = `DO $$ DECLARE verifier text := (SELECT rolpassword FROM pg_authid WHERE rolname = 'app'); BEGIN
ALTER ROLE app RENAME TO ` + ownerRole + `;
EXECUTE format('CREATE ROLE app LOGIN BYPASSRLS PASSWORD %L', verifier);
GRANT pg_read_all_data TO app;
ALTER ROLE app SET default_transaction_read_only = on;
COMMENT ON ROLE app IS '` + readOnlyDone + `';
END $$`

// giveAccountBack gives the site's own account its name again, in one transaction. The one that only read stays, as
// readerRole; one an earlier move left goes.
const giveAccountBack = "DROP ROLE IF EXISTS " + readerRole + "; ALTER ROLE app RENAME TO " + readerRole + "; ALTER ROLE " + ownerRole + " RENAME TO app"

// enforceReadOnly has a read-only Postgres refuse every write of the site's account, whatever it asks for. A Redis
// refuses them by refuseWrites already: only a change of its configuration, or a restart until the next pass, lets one by.
// So does a file storage, whatever its keys ask for.
func (a Applier) enforceReadOnly(ctx context.Context, of dataService) error {
	if of.name != postgresService {
		return nil
	}
	container := of.container
	roles, err := a.switchRoles(ctx, container)
	if err != nil {
		return err
	}
	if !slices.Contains(roles, ownerRole) {
		if !slices.Contains(roles, switchRole) {
			if _, err := a.sql(ctx, container, postgresService, "CREATE ROLE "+switchRole+" SUPERUSER LOGIN"); err != nil {
				return err
			}
		}
		if _, err := a.sqlAs(ctx, switchRole, container, postgresService, takeAccount); err != nil {
			return err
		}
	}
	// A session keeps the account it was opened with, the superuser's too; one left by an agent that stopped here as well.
	_, err = a.sqlAs(ctx, switchRole, container, postgresService,
		"SELECT count(pg_terminate_backend(pid)) FROM pg_stat_activity WHERE usename = '"+ownerRole+"'")
	return err
}

// restoreAccount gives the site its own account back, when enforceReadOnly took it. What reads meanwhile goes on
// reading: its connections are ended with the others opened before the change (renewConnections).
func (a Applier) restoreAccount(ctx context.Context, container string) error {
	roles, err := a.switchRoles(ctx, container)
	if err != nil || len(roles) == 0 {
		return err
	}
	if slices.Contains(roles, ownerRole) {
		if _, err := a.sqlAs(ctx, switchRole, container, postgresService, giveAccountBack); err != nil {
			return err
		}
	}
	_, err = a.sql(ctx, container, postgresService, "DROP ROLE "+switchRole)
	return err
}

// switchRoles are those of ownerRole and switchRole that the Postgres has.
func (a Applier) switchRoles(ctx context.Context, container string) ([]string, error) {
	said, err := a.sql(ctx, container, postgresService, "SELECT rolname FROM pg_roles WHERE rolname IN ('"+ownerRole+"', '"+switchRole+"')")
	return strings.Fields(said), err
}

// marked says whether the site's database is a copy that no site has written in.
func (a Applier) marked(ctx context.Context, container string) (bool, error) {
	said, err := a.sql(ctx, container, postgresService, "SELECT shobj_description(oid, 'pg_database') FROM pg_database WHERE datname = 'app'")
	return said == copyMark, err
}

// setRole changes the setting of the site's role and has every connection opened before it opened again, since a
// connection keeps the setting it began with. The role's comment says it was carried through: an agent that stopped
// between the two does both again.
func (a Applier) setRole(ctx context.Context, container, change, done string) error {
	said, err := a.sql(ctx, container, postgresService, "SELECT coalesce(shobj_description('app'::regrole, 'pg_authid'), '')")
	if err != nil || said == done {
		return err
	}
	if _, err := a.sql(ctx, container, postgresService, change); err != nil {
		return err
	}
	changed, err := a.sql(ctx, container, postgresService, "SELECT clock_timestamp()")
	if err != nil {
		return err
	}
	if err := a.renewConnections(ctx, container, changed); err != nil {
		return err
	}
	_, err = a.sql(ctx, container, postgresService, "COMMENT ON ROLE app IS '"+done+"'")
	return err
}

// renewConnections ends the connections of the site opened before the moment before: each once it is at rest, and those
// still busy after connectionsWithin all the same.
func (a Applier) renewConnections(ctx context.Context, container, before string) error {
	old := "pg_stat_activity WHERE backend_type = 'client backend' AND pid <> pg_backend_pid() AND backend_start < '" + before + "'"
	began := time.Now()
	for {
		ended := " AND state = 'idle'"
		switch waited := time.Since(began); {
		case waited > connectionsWithin:
			ended = ""
		case waited < connectionsWithin/2:
			ended += " AND state_change < clock_timestamp() - interval '" + restingFor + "'"
		}
		if _, err := a.sql(ctx, container, postgresService, "SELECT count(pg_terminate_backend(pid)) FROM "+old+ended); err != nil {
			return err
		}
		left, err := a.sql(ctx, container, postgresService, "SELECT count(*) FROM "+old)
		if err != nil || left == "0" {
			return err
		}
		if time.Since(began) > 3*connectionsWithin {
			return fmt.Errorf("%s of its connections do not end", left)
		}
		if err := pause(ctx, 200*time.Millisecond); err != nil {
			return err
		}
	}
}

// sql runs statement on database as the site's user, over the container's own socket, and answers what it printed.
// The setting that has a site's database read-only does not hold for it.
func (a Applier) sql(ctx context.Context, container, database, statement string) (string, error) {
	return a.sqlAs(ctx, "app", container, database, statement)
}

func (a Applier) sqlAs(ctx context.Context, role, container, database, statement string) (string, error) {
	output, err := a.Run(ctx, "", "exec", "-e", writesAllowed, container, "psql", "-X", "-q", "-v", "ON_ERROR_STOP=1", "-U", role, "-d", database, "-tAc", statement)
	said := strings.TrimSpace(string(output))
	if err != nil {
		return "", fmt.Errorf("%w: %s", err, said)
	}
	return said, nil
}

const writesAllowed = "PGOPTIONS=-c default_transaction_read_only=off"

func (a Applier) redisWrites(ctx context.Context, container, replicas string) error {
	said, err := a.redis(ctx, container, "config set min-replicas-to-write "+replicas)
	if err == nil && said != "OK" {
		err = errors.New(said)
	}
	return err
}

// redis runs one command on the site's Redis and answers what it printed, an error it answered too.
func (a Applier) redis(ctx context.Context, container, command string) (string, error) {
	output, err := a.Run(ctx, "", "exec", container, "sh", "-c", redisLogin+"redis-cli "+command)
	said := strings.TrimSpace(string(output))
	if err != nil {
		return "", fmt.Errorf("%w: %s", err, said)
	}
	return said, nil
}

// redisLogin gives redis-cli the password of the service's file, which is then in no command.
const redisLogin = `export REDISCLI_AUTH="$(cat /run/secrets/redis_password)"; `

// removeData removes the containers, the volumes and the networks of data a site left behind, as a person asked, with
// the images of the volumes. Only it and Remove take a volume away. It stops for a container that still runs: such data is not left behind.
func (a Applier) removeData(ctx context.Context, data manifest.SiteData) error {
	if err := checkName(data.Project); err != nil {
		return err
	}
	containers, err := a.listed(ctx, data.Project)
	if err != nil {
		return err
	}
	for _, container := range containers {
		if container.state == "running" || container.state == "restarting" {
			return fmt.Errorf("%s of %s runs, so its data is kept", container.service, data.Project)
		}
	}
	for _, container := range containers {
		if output, err := a.Run(ctx, "", "rm", container.id); err != nil {
			return fmt.Errorf("%s: %w: %s", container.service, err, strings.TrimSpace(string(output)))
		}
	}
	for _, kind := range []string{"volume", "network"} {
		names, err := a.labelled(ctx, kind, data.Project)
		if err != nil {
			return err
		}
		for _, name := range names {
			if output, err := a.Run(ctx, "", kind, "rm", name); err != nil {
				return fmt.Errorf("the %s %s: %w: %s", kind, name, err, strings.TrimSpace(string(output)))
			}
		}
	}
	return a.removeVolumeImages(ctx, data.Project)
}

// stopData stops the containers of data that a site no longer uses. They, their volumes and their files stay.
func (a Applier) stopData(ctx context.Context, data manifest.SiteData) error {
	if err := checkName(data.Project); err != nil {
		return err
	}
	if err := a.markStopped(data.Project); err != nil {
		return err
	}
	containers, err := a.listed(ctx, data.Project)
	if err != nil {
		return err
	}
	for _, container := range containers {
		if container.state != "running" && container.state != "restarting" {
			continue
		}
		if output, err := a.Run(ctx, "", "stop", "-t", "60", container.id); err != nil {
			return fmt.Errorf("%s: %w: %s", container.service, err, strings.TrimSpace(string(output)))
		}
	}
	return nil
}
