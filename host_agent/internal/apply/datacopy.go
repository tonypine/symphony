package apply

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"hash"
	"io"
	"log"
	"net/http"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/channel"
	"github.com/tonypine/symphony/host_agent/internal/commands"
)

// CopyType is the command stream's type of a copy of a site's data.
const CopyType = "data.copy"

// The sides of a copy.
const (
	copySends    = "sends"
	copyReceives = "receives"
)

const (
	incomingDatabase = "app_incoming"
	incomingRDB      = "/data/symphony-incoming.rdb"
	copyPieceBytes   = 512 << 10
	// maxSaid is how much of what a failed program printed is told: its end.
	maxSaid = 2 << 10
)

// CopyChannel is the agent channel's part a copy needs (channel.Client).
type CopyChannel interface {
	SendCopyPiece(ctx context.Context, copyID string, piece channel.CopyPiece) error
	CopyPiece(ctx context.Context, copyID string, number int64) (*channel.CopyPiece, error)
	KeepCopy(ctx context.Context, copyID string) error
	EndCopy(ctx context.Context, copyID string, result channel.CopyResult) error
}

// StreamRunner runs `docker` with args, its standard input from stdin and its output to stdout; the error says what it
// printed beside that.
type StreamRunner func(ctx context.Context, stdin io.Reader, stdout io.Writer, args ...string) error

// DockerStream is the StreamRunner of the machine's docker CLI.
func DockerStream(ctx context.Context, stdin io.Reader, stdout io.Writer, args ...string) error {
	command := dockerCommand(ctx, "docker", "", args...)
	var said bytes.Buffer
	command.Stdin, command.Stdout, command.Stderr = stdin, stdout, &said
	// A program that left its pipes open does not hold the copy.
	command.WaitDelay = 5 * time.Second
	if err := command.Run(); err != nil {
		return fmt.Errorf("%w: %s", err, toldOf(said.String()))
	}
	return nil
}

// toldOf is what of a failed program's output goes to Symphony, which keeps it and shows it: its end, without the
// lines Postgres puts a row's values in (a key's, a COPY line's, a statement's), nor the lines they go on over, up to
// the next message.
func toldOf(said string) string {
	kept := []string{}
	quoting := false
	for _, line := range strings.Split(strings.TrimSpace(said), "\n") {
		if startsMessage(line) || holdsValues(line) {
			quoting = holdsValues(line)
		}
		if !quoting {
			kept = append(kept, withoutQuotedValues(line))
		}
	}
	text := strings.Join(kept, "\n")
	if len(text) > maxSaid {
		text = strings.ToValidUTF8(text[len(text)-maxSaid:], "")
	}
	return text
}

// quoted is a text Postgres quotes in a message, with the word before it.
var quoted = regexp.MustCompile(`(\w+)?(\s*)("[^"]*"|'[^']*')`)

// namedBy are the words after which Postgres quotes a name, not a value: those names are told.
var namedBy = map[string]bool{
	"table": true, "relation": true, "column": true, "constraint": true, "index": true, "schema": true, "database": true,
	"role": true, "type": true, "sequence": true, "view": true, "function": true, "extension": true, "trigger": true,
}

// withoutQuotedValues is line with each value it quotes left out ("…"), the names it quotes kept.
func withoutQuotedValues(line string) string {
	return quoted.ReplaceAllStringFunc(line, func(found string) string {
		parts := quoted.FindStringSubmatch(found)
		if namedBy[strings.ToLower(parts[1])] {
			return found
		}
		mark := parts[3][:1]
		return parts[1] + parts[2] + mark + "…" + mark
	})
}

// valueLines begin the lines of a Postgres message that quote data: its detail, its context, its hint, the statement
// and the place in it.
var valueLines = []string{"DETAIL:", "CONTEXT:", "HINT:", "QUERY:", "LINE ", "COMMAND WAS:", "^"}

// messageStarts begin a line that starts a message of its own: a program's, or a level's of Postgres.
var messageStarts = []string{"PG_RESTORE:", "PG_DUMP:", "PSQL:", "ERROR:", "WARNING:", "FATAL:", "PANIC:", "NOTICE:", "INFO:", "LOG:"}

func startsMessage(line string) bool {
	line = strings.ToUpper(strings.TrimSpace(line))
	for _, begins := range messageStarts {
		if strings.HasPrefix(line, begins) {
			return true
		}
	}
	return false
}

func holdsValues(line string) bool {
	line = strings.TrimSpace(line)
	for _, program := range []string{"pg_restore:", "pg_dump:", "psql:"} {
		line = strings.TrimSpace(strings.TrimPrefix(line, program))
	}
	line = strings.ToUpper(line)
	for _, begins := range valueLines {
		if strings.HasPrefix(line, begins) {
			return true
		}
	}
	return false
}

// DataCopier carries a site's data from one host to another through Symphony, which keeps none of it: the host the site
// is on sends a dump of each service, and the other writes it. Neither puts it in a file of its own or in a log.
//
// Nothing a site uses is ever copied over: the receiving side takes the data only where there is none, or where an
// earlier copy left its own, and postgres gets it under another name, which becomes the site's once all of it came and
// its SHA-256 is the sender's. A copy cut short leaves the site's database there without a table.
type DataCopier struct {
	Applier  Applier
	Symphony CopyChannel
	Stream   StreamRunner
	// Alone runs do with no pass of the agent beside it: Redis, or a file storage, is stopped while its data is put in
	// place.
	Alone func(do func() error) error
	Log   *log.Logger
	// LostAfter is how long Symphony may not answer before the copy ends (a minute when zero), RetryEvery the wait
	// between two tries (1 s when zero), AliveEvery the wait between two words that it goes on (10 s when zero), and
	// HealthyWithin how long Redis may take to be back.
	LostAfter, RetryEvery, AliveEvery, HealthyWithin time.Duration

	mu    sync.Mutex
	held  bool
	going map[string]*goingCopy
}

// goingCopy is the copy that runs for a project.
type goingCopy struct {
	id     string
	cancel context.CancelFunc
	done   chan struct{}
}

// copyRequest is what data.copy carries beside its type.
type copyRequest struct {
	CopyID   string   `json:"copy_id"`
	Side     string   `json:"side"`
	Project  string   `json:"project"`
	Services []string `json:"services"`
}

// Start takes a data.copy and answers at once. The same copy sent again goes on; another of the same project ends the
// one before it, which Symphony gave up.
func (c *DataCopier) Start(ctx context.Context, command commands.Command) error {
	var asked copyRequest
	if err := json.Unmarshal(command.Data, &asked); err != nil || asked.CopyID == "" || checkName(asked.Project) != nil ||
		len(asked.Services) == 0 || asked.Side != copySends && asked.Side != copyReceives {
		return commands.Decline("data.copy carries no copy, no project, no services or no side")
	}
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.held {
		return errors.New("the agent is updating itself: the copy starts on its new build")
	}
	before := c.going[asked.Project]
	if before != nil && before.id == asked.CopyID {
		return nil
	}
	if before != nil {
		before.cancel()
	}
	if c.going == nil {
		c.going = map[string]*goingCopy{}
	}
	ctx, cancel := context.WithCancel(ctx)
	copying := &goingCopy{id: asked.CopyID, cancel: cancel, done: make(chan struct{})}
	c.going[asked.Project] = copying
	go func() {
		defer cancel()
		if before != nil {
			<-before.done
		}
		c.run(ctx, asked)
		c.mu.Lock()
		defer c.mu.Unlock()
		close(copying.done)
		if c.going[asked.Project] == copying {
			delete(c.going, asked.Project)
		}
	}()
	return nil
}

// HoldForUpdate has no copy start until ReleaseUpdateHold; an error while one runs, which the agent's exit would end.
func (c *DataCopier) HoldForUpdate() error {
	c.mu.Lock()
	defer c.mu.Unlock()
	if len(c.going) > 0 {
		return commands.Decline("a site's data is being copied")
	}
	c.held = true
	return nil
}

// ReleaseUpdateHold lets copies start again.
func (c *DataCopier) ReleaseUpdateHold() {
	c.mu.Lock()
	defer c.mu.Unlock()
	c.held = false
}

func (c *DataCopier) run(ctx context.Context, asked copyRequest) {
	c.Log.Printf("copy %s %s %s", asked.CopyID, asked.Side, asked.Project)
	carry := c.send
	if asked.Side == copyReceives {
		carry = c.receive
	}
	carried, giveUp := context.WithCancelCause(ctx)
	go c.keepAlive(carried, asked.CopyID, giveUp)
	services, err := carry(carried, asked)
	if err != nil && context.Cause(carried) != nil {
		err = context.Cause(carried)
	}
	giveUp(nil)
	result := channel.CopyResult{Services: services}
	if err != nil {
		result = channel.CopyResult{Error: strings.TrimSpace(err.Error())}
		c.Log.Printf("copy %s failed", asked.CopyID)
	} else {
		c.Log.Printf("copy %s done", asked.CopyID)
	}
	last, cancel := context.WithTimeout(context.WithoutCancel(ctx), 5*time.Second)
	defer cancel()
	if ctx.Err() == nil {
		last = ctx
	}
	if err := c.ask(last, func(ctx context.Context) error { return c.Symphony.EndCopy(ctx, asked.CopyID, result) }); err != nil {
		c.Log.Printf("copy %s: its end was not taken: %v", asked.CopyID, err)
	}
}

// keepAlive tells Symphony that the copy goes on, also while nothing of it comes or goes, and gives it up once Symphony
// did.
func (c *DataCopier) keepAlive(ctx context.Context, copyID string, giveUp context.CancelCauseFunc) {
	for pause(ctx, orDefault(c.AliveEvery, 10*time.Second)) == nil {
		if err := c.ask(ctx, func(ctx context.Context) error { return c.Symphony.KeepCopy(ctx, copyID) }); err != nil {
			giveUp(err)
			return
		}
	}
}

// Sending

func (c *DataCopier) send(ctx context.Context, asked copyRequest) (map[string]channel.CopiedService, error) {
	sent := map[string]channel.CopiedService{}
	number := int64(0)
	give := func(piece channel.CopyPiece) error {
		number++
		piece.Number = number
		return c.ask(ctx, func(ctx context.Context) error { return c.Symphony.SendCopyPiece(ctx, asked.CopyID, piece) })
	}
	for _, service := range asked.Services {
		container, err := c.running(ctx, asked.Project, service)
		if err != nil {
			return nil, err
		}
		of := dataService{asked.Project, service, container}
		copied, err := c.sendService(ctx, of, give)
		if err != nil {
			return nil, fmt.Errorf("%s: %w", service, err)
		}
		if copied.Counts, err = c.counts(ctx, of, "app"); err != nil {
			return nil, fmt.Errorf("%s: %w", service, err)
		}
		if err := give(channel.CopyPiece{Service: service, End: true, SHA256: copied.SHA256}); err != nil {
			return nil, err
		}
		sent[service] = copied
	}
	return sent, nil
}

// sendService gives Symphony all a service's dump prints. One that fails after it printed some has its end never sent.
func (c *DataCopier) sendService(ctx context.Context, of dataService, give func(channel.CopyPiece) error) (channel.CopiedService, error) {
	dump, err := c.dump(ctx, of)
	if err != nil {
		return channel.CopiedService{}, err
	}
	ctx, cancel := context.WithCancel(ctx)
	defer cancel()
	output, printed := io.Pipe()
	go func() { printed.CloseWithError(dump(ctx, printed)) }()
	defer output.Close()
	sum, copied := sha256.New(), channel.CopiedService{}
	buffer := make([]byte, copyPieceBytes)
	for {
		read, err := io.ReadFull(output, buffer)
		if read > 0 {
			sum.Write(buffer[:read])
			copied.Bytes += int64(read)
			if err := give(channel.CopyPiece{Service: of.name, Data: buffer[:read]}); err != nil {
				return copied, err
			}
		}
		switch {
		case errors.Is(err, io.EOF), errors.Is(err, io.ErrUnexpectedEOF):
			copied.SHA256 = hex.EncodeToString(sum.Sum(nil))
			return copied, nil
		case err != nil:
			return copied, err
		}
	}
}

// dump is what writes all a service holds.
func (c *DataCopier) dump(ctx context.Context, of dataService) (func(ctx context.Context, out io.Writer) error, error) {
	container := of.container
	printedBy := func(args ...string) func(context.Context, io.Writer) error {
		return func(ctx context.Context, out io.Writer) error { return c.Stream(ctx, nil, out, args...) }
	}
	switch of.name {
	case postgresService:
		// A dump of one database leaves out what is set of it.
		settings, err := c.Applier.sql(ctx, container, "app", "SELECT count(*) FROM pg_db_role_setting s JOIN pg_database d ON d.oid = s.setdatabase WHERE d.datname = 'app'")
		if err != nil {
			return nil, err
		}
		if settings != "0" {
			return nil, errors.New("the database app has settings of its own (ALTER DATABASE app SET), which a copy would lose")
		}
		return printedBy("exec", container, "pg_dump", "-U", "app", "-d", "app", "--format=custom"), nil
	case redisService:
		return printedBy("exec", container, "sh", "-c", redisLogin+"exec redis-cli --rdb -"), nil
	case fileStorageService:
		data, err := c.Applier.fileStorageData(of.project)
		if err != nil {
			return nil, err
		}
		return func(ctx context.Context, out io.Writer) error {
			return archiveFiles(ctx, filepath.Join(data, bucketsFolder), out)
		}, nil
	}
	return nil, errors.New("Symphony can't copy it")
}

// Receiving

func (c *DataCopier) receive(ctx context.Context, asked copyRequest) (map[string]channel.CopiedService, error) {
	received := map[string]channel.CopiedService{}
	number := int64(0)
	for _, service := range asked.Services {
		container, err := c.running(ctx, asked.Project, service)
		if err != nil {
			return nil, err
		}
		of := dataService{asked.Project, service, container}
		incoming := &incomingService{sum: sha256.New()}
		incoming.next = func() (*channel.CopyPiece, error) {
			number++
			piece, err := c.piece(ctx, asked.CopyID, number)
			if err == nil && piece.Service != service {
				err = fmt.Errorf("a piece of %s came", piece.Service)
			}
			return piece, err
		}
		if err := c.receiveService(ctx, of, incoming); err != nil {
			return nil, fmt.Errorf("%s: %w", service, err)
		}
		// It takes no write before the site is switched to it, whatever the last pass found.
		if err := c.Applier.refuseWrites(ctx, of); err != nil {
			return nil, fmt.Errorf("%s: %w", service, err)
		}
		counts, err := c.counts(ctx, of, "app")
		if err != nil {
			return nil, fmt.Errorf("%s: %w", service, err)
		}
		received[service] = channel.CopiedService{SHA256: hex.EncodeToString(incoming.sum.Sum(nil)), Bytes: incoming.bytes, Counts: counts}
	}
	return received, nil
}

func (c *DataCopier) receiveService(ctx context.Context, of dataService, incoming *incomingService) error {
	switch of.name {
	case postgresService:
		return c.receivePostgres(ctx, of.container, incoming)
	case redisService:
		return c.receiveRedis(ctx, of.container, incoming)
	case fileStorageService:
		return c.receiveFiles(ctx, of, incoming)
	}
	return errors.New("Symphony can't copy it")
}

// incomingService is one service's bytes as they come. It ends (io.EOF) only once all of them came and their SHA-256 is
// the sender's.
type incomingService struct {
	next  func() (*channel.CopyPiece, error)
	sum   hash.Hash
	left  []byte
	bytes int64
	// ended is the error it ended with, io.EOF for all of it.
	ended error
}

func (s *incomingService) Read(into []byte) (int, error) {
	for len(s.left) == 0 {
		if s.ended != nil {
			return 0, s.ended
		}
		piece, err := s.next()
		switch {
		case err != nil:
			s.ended = err
		case piece.End && piece.SHA256 != hex.EncodeToString(s.sum.Sum(nil)):
			s.ended = errors.New("what came is not what was sent: its SHA-256 is another")
		case piece.End:
			s.ended = io.EOF
		default:
			s.sum.Write(piece.Data)
			s.bytes += int64(len(piece.Data))
			s.left = piece.Data
		}
	}
	read := copy(into, s.left)
	s.left = s.left[read:]
	return read, nil
}

// whole is why not all of it came, nil when it did. The program that wrote it may have stopped reading before its end.
func (s *incomingService) whole() error {
	if _, err := io.Copy(io.Discard, s); err != nil {
		return err
	}
	return nil
}

func (c *DataCopier) receivePostgres(ctx context.Context, container string, incoming *incomingService) error {
	// A copy of a move that failed may have left the site's account without its writes.
	if err := c.Applier.restoreAccount(ctx, container); err != nil {
		return err
	}
	if err := c.emptyOrCopied(ctx, container); err != nil {
		return err
	}
	drop := "DROP DATABASE IF EXISTS " + incomingDatabase + " WITH (FORCE)"
	sql := func(database string, statements ...string) error {
		for _, statement := range statements {
			if _, err := c.Applier.sql(ctx, container, database, statement); err != nil {
				return err
			}
		}
		return nil
	}
	err := sql(postgresService, drop, "CREATE DATABASE "+incomingDatabase+" OWNER app TEMPLATE template0", "COMMENT ON DATABASE "+incomingDatabase+" IS '"+copyMark+"'")
	if err == nil {
		restore := c.Stream(ctx, incoming, io.Discard, "exec", "-i", "-e", writesAllowed, container,
			"pg_restore", "-U", "app", "-d", incomingDatabase, "--exit-on-error", "--single-transaction")
		// What came is said first: a restore fails of a dump cut short too, in words of its own.
		if err = incoming.whole(); err == nil {
			err = restore
		}
	}
	if err == nil {
		err = sql(incomingDatabase, "ANALYZE")
	}
	if err == nil {
		// Between the two there is no database, as a copy that starts again finds.
		err = sql(postgresService, "DROP DATABASE IF EXISTS app WITH (FORCE)", "ALTER DATABASE "+incomingDatabase+" RENAME TO app")
	}
	if err != nil {
		after, cancel := context.WithTimeout(context.WithoutCancel(ctx), 30*time.Second)
		defer cancel()
		_, _ = c.Applier.sql(after, container, postgresService, drop)
	}
	return err
}

// emptyOrCopied fails when the database holds what is not a copy's.
func (c *DataCopier) emptyOrCopied(ctx context.Context, container string) error {
	there, err := c.Applier.sql(ctx, container, postgresService, "SELECT count(*) FROM pg_database WHERE datname = 'app'")
	if err != nil || there == "0" {
		return err
	}
	if marked, err := c.Applier.marked(ctx, container); err != nil || marked {
		return err
	}
	tables, err := c.Applier.sql(ctx, container, "app", "SELECT count(*) "+tablesOfTheSite)
	if err == nil && tables != "0" {
		err = fmt.Errorf("the database here already holds %s tables that are no copy's, and is kept", tables)
	}
	return err
}

// tablesOfTheSite are the tables that hold rows of their own: not Postgres's, a partitioned table's sum or an extension's.
const tablesOfTheSite = "FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace WHERE c.relkind = 'r' AND c.relpersistence <> 't' " +
	"AND n.nspname NOT IN ('pg_catalog', 'information_schema') AND n.nspname !~ '^pg_toast' " +
	"AND NOT EXISTS (SELECT 1 FROM pg_depend e WHERE e.classid = 'pg_class'::regclass AND e.objid = c.oid AND e.deptype = 'e')"

func (c *DataCopier) receiveRedis(ctx context.Context, container string, incoming *incomingService) error {
	shell := func(script string) (string, error) {
		output, err := c.Applier.Run(ctx, "", "exec", container, "sh", "-c", script)
		said := strings.TrimSpace(string(output))
		if err != nil {
			err = fmt.Errorf("%w: %s", err, said)
		}
		return said, err
	}
	marked, err := shell("if [ -e " + redisCopyMark + " ]; then echo marked; fi")
	if err != nil {
		return err
	}
	if marked == "" {
		keys, err := c.Applier.redis(ctx, container, "dbsize")
		if err != nil {
			return err
		}
		keyspace, err := c.Applier.redis(ctx, container, "info keyspace")
		if err != nil {
			return err
		}
		if keys != "0" || strings.Contains(keyspace, "keys=") {
			return errors.New("the Redis here already holds keys that are no copy's, and is kept")
		}
		if _, err := shell("touch " + redisCopyMark); err != nil {
			return err
		}
	}
	written := c.Stream(ctx, incoming, io.Discard, "exec", "-i", container, "sh", "-c", "cat > "+incomingRDB)
	if err := incoming.whole(); err != nil {
		after, cancel := context.WithTimeout(context.WithoutCancel(ctx), 30*time.Second)
		defer cancel()
		_, _ = c.Applier.Run(after, "", "exec", container, "rm", "-f", incomingRDB)
		return err
	}
	if written != nil {
		return written
	}
	return c.Alone(func() error { return c.loadRedis(ctx, container) })
}

// loadScript has a Redis of its own read the dump and write it as the append-only file the site's Redis starts from: it
// reads no dump beside such a file. That one answers on a socket only.
const loadScript = `set -e
cd /data
rm -rf appendonlydir dump.rdb
mv ` + incomingRDB + ` dump.rdb
redis-server --port 0 --unixsocket /tmp/load.sock --dir /data --dbfilename dump.rdb --appendonly no --save '' --daemonize yes --logfile /tmp/load.log
ask() { redis-cli -s /tmp/load.sock "$@" 2>&1; }
until [ "$(ask ping)" = PONG ]; do
  tries=$((${tries:-0} + 1))
  if [ "$tries" -gt 600 ] || { [ "$tries" -gt 5 ] && ! pidof redis-server >/dev/null; }; then tail -5 /tmp/load.log; exit 1; fi
  sleep 0.2
done
[ "$(ask config set appendonly yes)" = OK ]
until ask info persistence | tr -d '\r' | grep -qx aof_rewrite_in_progress:0 && ask info persistence | tr -d '\r' | grep -qx aof_rewrite_scheduled:0; do sleep 0.2; done
ask info persistence | tr -d '\r' | grep -qx aof_last_bgrewrite_status:ok
ask shutdown nosave >/dev/null || true
while pidof redis-server >/dev/null; do sleep 0.1; done
rm -f dump.rdb
`

// loadRedis puts the dump that came in the place of what the Redis holds, its container stopped meanwhile.
func (c *DataCopier) loadRedis(ctx context.Context, container string) error {
	image, err := c.Applier.Run(ctx, "", "inspect", "--format", "{{.Image}}", container)
	if err != nil {
		return fmt.Errorf("%w: %s", err, strings.TrimSpace(string(image)))
	}
	if output, err := c.Applier.Run(ctx, "", "stop", "-t", "30", container); err != nil {
		return fmt.Errorf("%w: %s", err, strings.TrimSpace(string(output)))
	}
	loaded := c.Stream(ctx, nil, io.Discard, "run", "--rm", "--network", "none", "--volumes-from", container, "--entrypoint", "sh",
		strings.TrimSpace(string(image)), "-c", "{ "+loadScript+"} >&2")
	// Started again whatever came of it, and the agent's own stop: the next copy needs it.
	after, cancel := context.WithTimeout(context.WithoutCancel(ctx), time.Minute)
	defer cancel()
	if output, err := c.Applier.Run(after, "", "start", container); err != nil {
		return errors.Join(loaded, fmt.Errorf("%w: %s", err, strings.TrimSpace(string(output))))
	}
	if loaded != nil {
		return loaded
	}
	deadline := time.Now().Add(orDefault(c.HealthyWithin, 2*time.Minute))
	for {
		said, err := c.Applier.redis(ctx, container, "ping")
		if err == nil && said == "PONG" {
			return nil
		}
		if time.Now().After(deadline) {
			return fmt.Errorf("it does not answer with the data that came: %s", said)
		}
		if err := pause(ctx, 200*time.Millisecond); err != nil {
			return err
		}
	}
}

// What both sides are compared by

// counts are the rows of each table of database, the keys of each Redis database, or the files, their bytes and their
// attributes.
func (c *DataCopier) counts(ctx context.Context, of dataService, database string) (map[string]int64, error) {
	switch of.name {
	case postgresService:
		return c.countRows(ctx, of.container, database)
	case redisService:
		return c.countKeys(ctx, of.container)
	case fileStorageService:
		data, err := c.Applier.fileStorageData(of.project)
		if err != nil {
			return nil, err
		}
		counted, err := countFiles(ctx, filepath.Join(data, bucketsFolder))
		if err != nil {
			return nil, err
		}
		return map[string]int64{"files": counted.files, "bytes": counted.bytes, "attributes": counted.attributes}, nil
	}
	return nil, errors.New("Symphony can't count what it holds")
}

// countKeys leaves out the keys that expire: some do between the two counts.
func (c *DataCopier) countKeys(ctx context.Context, container string) (map[string]int64, error) {
	counts := map[string]int64{}
	said, err := c.Applier.redis(ctx, container, "info keyspace")
	if err != nil {
		return nil, err
	}
	for _, line := range strings.Fields(said) {
		name, figures, found := strings.Cut(line, ":keys=")
		if !found {
			continue
		}
		var keys, expiring int64
		if _, err := fmt.Sscanf(figures, "%d,expires=%d", &keys, &expiring); err != nil {
			return nil, fmt.Errorf("redis says %q", line)
		}
		if keys > expiring {
			counts[name] = keys - expiring
		}
	}
	return counts, nil
}

func (c *DataCopier) countRows(ctx context.Context, container, database string) (map[string]int64, error) {
	counts := map[string]int64{}
	said, err := c.Applier.sql(ctx, container, database, "SELECT (xpath('/row/rows/text()', query_to_xml(format('SELECT count(*) AS rows FROM %I.%I', n.nspname, c.relname), false, true, '')))[1]::text"+
		" || ' ' || format('%I.%I', n.nspname, c.relname) "+tablesOfTheSite)
	if err != nil {
		return nil, err
	}
	for _, line := range strings.Split(said, "\n") {
		rows, table, found := strings.Cut(line, " ")
		if !found {
			continue
		}
		if counts[table], err = strconv.ParseInt(rows, 10, 64); err != nil {
			return nil, fmt.Errorf("postgres says %q", line)
		}
	}
	return counts, nil
}

func (c *DataCopier) running(ctx context.Context, project, service string) (string, error) {
	container, err := c.Applier.containerOf(ctx, project, service)
	if err != nil {
		return "", err
	}
	if container.state != "running" {
		return "", fmt.Errorf("%s of %s does not run", service, project)
	}
	return container.id, nil
}

// Symphony

func (c *DataCopier) piece(ctx context.Context, copyID string, number int64) (*channel.CopyPiece, error) {
	for {
		var piece *channel.CopyPiece
		err := c.ask(ctx, func(ctx context.Context) (err error) {
			piece, err = c.Symphony.CopyPiece(ctx, copyID, number)
			return err
		})
		if err != nil || piece != nil {
			return piece, err
		}
	}
}

// ask sends a request until Symphony takes it: at once again while it has no room (503), and every RetryEvery while it
// does not answer, for LostAfter. A refusal of the copy itself is final.
func (c *DataCopier) ask(ctx context.Context, send func(context.Context) error) error {
	began := time.Now()
	for {
		wait := orDefault(c.RetryEvery, time.Second)
		err := send(ctx)
		if err == nil {
			return nil
		}
		if ctx.Err() != nil {
			return ctx.Err()
		}
		var refused *channel.RefusedError
		if errors.As(err, &refused) && refused.Code != "" {
			if refused.Status != http.StatusServiceUnavailable {
				return errors.New(refused.Message)
			}
			// Symphony waited already before it said so.
			began, wait = time.Now(), 50*time.Millisecond
		} else if errors.Is(err, channel.ErrUnauthorized) || time.Since(began) > orDefault(c.LostAfter, time.Minute) {
			return fmt.Errorf("Symphony does not answer: %w", err)
		}
		if err := pause(ctx, wait); err != nil {
			return err
		}
	}
}
