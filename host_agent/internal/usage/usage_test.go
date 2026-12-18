//go:build !windows

package usage

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"log"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/manifest"
)

// daemon is a Docker daemon on a Unix socket: its containers by id, and the folders of its volumes.
type daemon struct {
	mu         sync.Mutex
	containers map[string]*made
	volumes    map[string]string
	// host is the processors' counter, and down has every request refused.
	host  uint64
	down  bool
	asked []string
}

type made struct {
	project, service string
	cpu              uint64
	memoryMB, limit  uint64
	volumes          []string
	// silent does not answer its stats, and gone has none.
	silent, gone, oneOff bool
}

func (d *daemon) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	d.mu.Lock()
	defer d.mu.Unlock()
	d.asked = append(d.asked, r.URL.Path)
	if d.down {
		w.WriteHeader(http.StatusInternalServerError)
		_, _ = w.Write([]byte(`{"message":"the daemon is shutting down"}`))
		return
	}
	parts := strings.Split(strings.Trim(r.URL.Path, "/"), "/")
	answer := func(value any) { _ = json.NewEncoder(w).Encode(value) }
	switch {
	case r.URL.Path == "/containers/json":
		if filters := r.URL.Query().Get("filters"); filters != `{"label":["com.docker.compose.project"],"status":["running"]}` {
			w.WriteHeader(http.StatusBadRequest)
			return
		}
		list := []map[string]any{}
		for id, one := range d.containers {
			labels := map[string]string{"com.docker.compose.project": one.project, "com.docker.compose.service": one.service, "com.docker.compose.oneoff": "False"}
			if one.oneOff {
				labels["com.docker.compose.oneoff"] = "True"
			}
			mounts := []map[string]string{{"Type": "bind", "Source": "/srv/secret"}}
			for _, volume := range one.volumes {
				mounts = append(mounts, map[string]string{"Type": "volume", "Name": volume, "Source": ""})
			}
			list = append(list, map[string]any{"Id": id, "Labels": labels, "Mounts": mounts})
		}
		answer(list)
	case parts[0] == "volumes" && d.volumes[parts[1]] != "":
		answer(map[string]string{"Mountpoint": d.volumes[parts[1]]})
	case parts[0] == "containers" && d.containers[parts[1]] != nil:
		one := d.containers[parts[1]]
		switch {
		case parts[2] == "json":
			answer(map[string]any{"HostConfig": map[string]any{"Memory": one.limit << 20}})
		case one.gone:
			answer(map[string]any{"cpu_stats": map[string]any{}, "memory_stats": map[string]any{}})
		case one.silent || r.URL.RawQuery != "stream=false&one-shot=true":
			d.mu.Unlock()
			<-r.Context().Done()
			d.mu.Lock()
		default:
			answer(map[string]any{
				"cpu_stats":    map[string]any{"cpu_usage": map[string]any{"total_usage": one.cpu}, "system_cpu_usage": d.host, "online_cpus": 4},
				"memory_stats": map[string]any{"usage": (one.memoryMB + 100) << 20, "limit": 8 << 30, "stats": map[string]any{"inactive_file": 100 << 20}},
			})
		}
	default:
		w.WriteHeader(http.StatusNotFound)
	}
}

// pass moves the processors' counter by seconds of work of all of them, of which each container named takes a share in
// percent.
func (d *daemon) pass(seconds int, shares map[string]float64) {
	d.mu.Lock()
	defer d.mu.Unlock()
	worked := uint64(seconds) * 1e9 * 4
	d.host += worked
	for id, share := range shares {
		d.containers[id].cpu += uint64(float64(worked) * share / 100)
	}
}

// set changes the daemon between two requests.
func (d *daemon) set(change func()) {
	d.mu.Lock()
	defer d.mu.Unlock()
	change()
}

func (d *daemon) times(path string) (times int) {
	d.mu.Lock()
	defer d.mu.Unlock()
	for _, asked := range d.asked {
		if asked == path {
			times++
		}
	}
	return times
}

func listen(t testing.TB, d *daemon) string {
	t.Helper()
	// A Unix socket's path is short: macOS's own temporary folders are too deep for one.
	folder, err := os.MkdirTemp("/tmp", "use")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { os.RemoveAll(folder) })
	socket := filepath.Join(folder, "docker.sock")
	listener, err := net.Listen("unix", socket)
	if err != nil {
		t.Fatal(err)
	}
	server := httptest.NewUnstartedServer(d)
	server.Listener.Close()
	server.Listener = listener
	server.Start()
	t.Cleanup(server.Close)
	return socket
}

// noon is the start of a quarter hour.
var noon = time.Date(2026, 12, 17, 12, 0, 0, 0, time.UTC)

// shop is a meter of a daemon with the data and the app of one environment, read once at noon.
func shop(t *testing.T) (*Meter, *daemon, *bytes.Buffer) {
	t.Helper()
	d := &daemon{host: 1e12, volumes: map[string]string{}, containers: map[string]*made{
		"db":  {project: "shop-production", service: "postgres", cpu: 5e9, memoryMB: 53, limit: 1024, volumes: []string{"shop_data"}},
		"web": {project: "shop-production-abc", service: "web-abc", cpu: 9e9, memoryMB: 80},
		// Not the environment's, as a ticket's services are not.
		"other": {project: "sandbox", service: "postgres", cpu: 1e9, memoryMB: 10},
		"ran":   {project: "shop-production", service: "postgres", cpu: 1e9, memoryMB: 900, oneOff: true},
	}}
	var logs bytes.Buffer
	m := New(listen(t, d), log.New(&logs, "", 0))
	m.Watch(map[string][]string{"shop-production": {"postgres"}, "shop-production-abc": {"web-abc"}})
	m.sample(context.Background(), noon)
	return m, d, &logs
}

const db, web = "shop-production/postgres", "shop-production-abc/web-abc"

func (m *Meter) reportedAt(t *testing.T, now time.Time) *manifest.Usage {
	t.Helper()
	usage, _ := m.Reported(now)
	if usage == nil {
		t.Fatal("no usage")
	}
	return usage
}

func percent(value *float64) string {
	if value == nil {
		return "none"
	}
	return fmt.Sprint(*value)
}

func TestUseIsAShareOfTheWholeHostAndMemoryLessTheFileCache(t *testing.T) {
	m, d, _ := shop(t)
	first := m.reportedAt(t, noon)
	// One reading says no CPU yet, and no 0 for it.
	if want := (manifest.ServiceUsage{MemoryMB: 53, LimitMB: 1024}); !reflect.DeepEqual(first.Now[db], want) || !reflect.DeepEqual(first.Now[web], manifest.ServiceUsage{MemoryMB: 80}) || len(first.Now) != 2 {
		t.Fatalf("now %+v", first.Now)
	}
	if first.Buckets[0].Services[db].CPUPercent != nil {
		t.Fatalf("buckets %+v", first.Buckets)
	}

	d.pass(5, map[string]float64{"db": 14, "web": 100})
	m.sample(context.Background(), noon.Add(5*time.Second))
	d.pass(5, map[string]float64{"db": 1.2})
	d.set(func() { d.containers["db"].memoryMB = 40 })
	m.sample(context.Background(), noon.Add(10*time.Second))
	usage := m.reportedAt(t, noon.Add(20*time.Second))
	if percent(usage.Now[db].CPUPercent) != "1.2" || percent(usage.Now[web].CPUPercent) != "0" {
		t.Fatalf("now %+v", usage.Now)
	}
	want := manifest.BucketServiceUsage{CPUPercent: &manifest.UsageRange{Last: 1.2, Highest: 14, HighestSecondsAgo: 15}, MemoryMB: manifest.UsageRange{Last: 40, Highest: 53, HighestSecondsAgo: 20}}
	if len(usage.Buckets) != 1 || usage.Buckets[0].SecondsAgo != 20 || !reflect.DeepEqual(usage.Buckets[0].Services[db], want) {
		t.Fatalf("buckets %+v, cpu %+v", usage.Buckets, usage.Buckets[0].Services[db].CPUPercent)
	}
	if usage.Buckets[0].Services[web].CPUPercent.Highest != 100 {
		t.Fatalf("web %+v", usage.Buckets[0].Services[web])
	}
	// The limit is asked for once.
	if times := d.times("/containers/db/json"); times != 1 {
		t.Fatalf("asked %d times", times)
	}
}

// A spike between two readings, a container that started again, one that is new and one that left.
func TestNoUseIsLostAsContainersComeAndGo(t *testing.T) {
	m, d, logs := shop(t)
	// web started again after the first reading: its counter began at 0, and it used 10% since.
	d.set(func() { d.containers["web"].cpu = 0 })
	d.pass(5, map[string]float64{"web": 10})
	// A new version's container started meanwhile, and used 30%.
	d.set(func() { d.containers["web2"] = &made{project: "shop-production-def", service: "web-def", memoryMB: 70} })
	d.pass(5, map[string]float64{"web2": 60, "web": 10})
	m.Watch(map[string][]string{"shop-production": {"postgres"}, "shop-production-abc": {"web-abc"}, "shop-production-def": {"web-def"}})
	m.sample(context.Background(), noon.Add(10*time.Second))
	usage := m.reportedAt(t, noon.Add(10*time.Second))
	if percent(usage.Now[web].CPUPercent) != "10" || percent(usage.Now["shop-production-def/web-def"].CPUPercent) != "30" {
		t.Fatalf("web %s, web2 %s", percent(usage.Now[web].CPUPercent), percent(usage.Now["shop-production-def/web-def"].CPUPercent))
	}

	// One that ran before it was watched did not use all its counter says just now.
	m.Watch(map[string][]string{"shop-production": {"postgres"}, "sandbox": {"postgres"}, "shop-production-def": {"web-def"}})
	d.set(func() { d.containers["db"].gone = true })
	d.set(func() { delete(d.containers, "web") })
	d.pass(5, nil)
	m.sample(context.Background(), noon.Add(15*time.Second))
	usage = m.reportedAt(t, noon.Add(15*time.Second))
	if percent(usage.Now["sandbox/postgres"].CPUPercent) != "none" {
		t.Fatalf("sandbox %+v", usage.Now["sandbox/postgres"])
	}
	if _, left := usage.Now[web]; left {
		t.Fatalf("now %+v", usage.Now)
	}
	// What it used stays in the quarter hour, and its going is no trouble.
	if usage.Buckets[0].Services[web].CPUPercent.Highest != 10 || logs.Len() > 0 {
		t.Fatalf("bucket %+v, logs %s", usage.Buckets[0].Services[web], logs)
	}
}

func TestAContainerThatDoesNotAnswerHoldsUpNoOtherAndIsLoggedOnce(t *testing.T) {
	m, d, logs := shop(t)
	m.engine.within = 30 * time.Millisecond
	d.set(func() { d.containers["db"].silent = true })
	for second := 5; second <= 20; second += 5 {
		d.pass(5, map[string]float64{"db": 40, "web": 20})
		m.sample(context.Background(), noon.Add(time.Duration(second)*time.Second))
	}
	usage := m.reportedAt(t, noon.Add(20*time.Second))
	if _, said := usage.Now[db]; said || percent(usage.Now[web].CPUPercent) != "20" {
		t.Fatalf("now %+v", usage.Now)
	}
	d.set(func() { d.containers["db"].silent = false })
	m.engine.within = answerWithin
	d.pass(5, nil)
	for second := 25; second <= 30; second += 5 {
		m.sample(context.Background(), noon.Add(time.Duration(second)*time.Second))
	}
	// What it used meanwhile is there, over the time it did not answer: 40% of 20 of 25 seconds.
	if usage := m.reportedAt(t, noon.Add(30*time.Second)); usage.Buckets[0].Services[db].CPUPercent.Highest != 32 {
		t.Fatalf("db %+v", usage.Buckets[0].Services[db].CPUPercent)
	}
	if told := logs.String(); strings.Count(told, "usage: shop-production/postgres can't be read: ") != 1 || strings.Count(told, "usage: shop-production/postgres can be read again") != 1 || strings.Count(told, "\n") != 2 {
		t.Fatalf("logs %s", told)
	}
}

func TestADaemonThatDoesNotAnswerLeavesUsageOutOfTheReport(t *testing.T) {
	m, d, logs := shop(t)
	d.set(func() { d.down = true })
	for second := 5; second <= 20; second += 5 {
		m.sample(context.Background(), noon.Add(time.Duration(second)*time.Second))
	}
	if usage, _ := m.Reported(noon.Add(5 * time.Second)); usage == nil {
		t.Fatal("one reading that failed is not bridged")
	}
	if usage, _ := m.Reported(noon.Add(20 * time.Second)); usage != nil {
		t.Fatalf("usage %+v", usage)
	}
	d.set(func() { d.down = false })
	m.sample(context.Background(), noon.Add(25*time.Second))
	if usage := m.reportedAt(t, noon.Add(25*time.Second)); usage.Now[db].MemoryMB != 53 || len(usage.Buckets) != 1 {
		t.Fatalf("usage %+v", usage)
	}
	if told := logs.String(); strings.Count(told, "\n") != 2 || !strings.Contains(told, "the containers can't be read: the Docker daemon answered 500") || !strings.Contains(told, "the containers can be read again") {
		t.Fatalf("logs %s", told)
	}

	never := New("/nonexistent/docker.sock", log.New(logs, "", 0))
	never.Watch(map[string][]string{"shop": {"web"}})
	never.sample(context.Background(), noon)
	if usage, _ := never.Reported(noon); usage != nil {
		t.Fatalf("usage %+v", usage)
	}
}

func TestNothingIsAskedWhenNothingIsWatched(t *testing.T) {
	d := &daemon{containers: map[string]*made{}}
	m := New(listen(t, d), log.New(&bytes.Buffer{}, "", 0))
	m.sample(context.Background(), noon)
	if usage, _ := m.Reported(noon); usage != nil || len(d.asked) != 0 {
		t.Fatalf("usage %+v, asked %v", usage, d.asked)
	}
}

// secondsAgo are the buckets a report made at now holds.
func secondsAgo(m *Meter, now time.Time) (ago []int, sent Sent) {
	usage, sent := m.Reported(now)
	if usage != nil {
		for _, bucket := range usage.Buckets {
			ago = append(ago, bucket.SecondsAgo)
		}
	}
	return ago, sent
}

func TestAQuarterHourIsSentUntilAReportThatHeldAllOfItWasAccepted(t *testing.T) {
	m, d, _ := shop(t)
	at := func(seconds int) time.Time { return noon.Add(time.Duration(seconds) * time.Second) }
	sample := func(seconds int) {
		d.pass(5, nil)
		m.sample(context.Background(), at(seconds))
	}
	_, early := secondsAgo(m, at(890))
	sample(895)
	// Accepted when the quarter hour was over, though it was sent before its last reading.
	m.Accepted(early, at(901))
	sample(905)
	ago, sent := secondsAgo(m, at(910))
	if !reflect.DeepEqual(ago, []int{910, 10}) {
		t.Fatalf("buckets %v", ago)
	}
	// Not accepted, as when Symphony is off: sent again.
	if ago, _ := secondsAgo(m, at(911)); len(ago) != 2 {
		t.Fatalf("buckets %v", ago)
	}
	m.Accepted(sent, at(911))
	if ago, _ := secondsAgo(m, at(912)); !reflect.DeepEqual(ago, []int{12}) {
		t.Fatalf("buckets %v", ago)
	}
	// The quarter hour that runs is sent though it was accepted.
	_, sent = secondsAgo(m, at(912))
	m.Accepted(sent, at(913))
	if ago, _ := secondsAgo(m, at(914)); !reflect.DeepEqual(ago, []int{14}) {
		t.Fatalf("buckets %v", ago)
	}

	// A day and more without a report keeps the last day.
	for quarter := 2; quarter < 120; quarter++ {
		sample(quarter * 900)
	}
	ago, sent = secondsAgo(m, at(119*900))
	if len(ago) != 96 || ago[0] != 95*900 || ago[95] != 0 {
		t.Fatalf("%d buckets, %v", len(ago), ago)
	}
	m.Accepted(sent, at(119*900))
	if ago, _ := secondsAgo(m, at(119*900)); !reflect.DeepEqual(ago, []int{0}) {
		t.Fatalf("buckets %v", ago)
	}
}

func TestStorageIsTheDiskUnderTheVolumesOfAContainer(t *testing.T) {
	m, d, logs := shop(t)
	folder := t.TempDir()
	if err := os.MkdirAll(filepath.Join(folder, "base"), 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(folder, "base", "1"), make([]byte, 3<<20), 0o600); err != nil {
		t.Fatal(err)
	}
	d.set(func() { d.volumes["shop_data"] = folder })
	containers := m.sample(context.Background(), noon)
	m.measureStorage(context.Background(), containers)
	// The folders take a little: rounded up.
	if usage := m.reportedAt(t, noon); len(usage.StorageMB) != 1 || usage.StorageMB[db] < 3 || usage.StorageMB[db] > 4 {
		t.Fatalf("storage %v", usage.StorageMB)
	}
	d.set(func() { d.volumes["shop_data"] = "/nonexistent/volume" })
	for range 2 {
		m.measureStorage(context.Background(), containers)
	}
	if told := logs.String(); strings.Count(told, "\n") != 1 || !strings.Contains(told, "the storage of shop-production/postgres can't be read") {
		t.Fatalf("logs %s", told)
	}
	// An environment that left the host takes no storage.
	m.Watch(map[string][]string{"shop-production-abc": {"web-abc"}})
	m.sample(context.Background(), noon.Add(5*time.Second))
	if usage := m.reportedAt(t, noon.Add(5*time.Second)); len(usage.StorageMB) != 0 {
		t.Fatalf("storage %v", usage.StorageMB)
	}
}

func TestRunReadsAtOnceAndEndsWithItsContext(t *testing.T) {
	m, d, _ := shop(t)
	d.set(func() { d.volumes["shop_data"] = t.TempDir() })
	ctx, cancel := context.WithCancel(context.Background())
	ended := make(chan struct{})
	go func() {
		m.Run(ctx)
		close(ended)
	}()
	for deadline := time.Now().Add(5 * time.Second); ; time.Sleep(5 * time.Millisecond) {
		if usage, _ := m.Reported(time.Now()); usage != nil && usage.Now[db].MemoryMB == 53 && d.times("/volumes/shop_data") == 1 {
			break
		}
		if time.Now().After(deadline) {
			t.Fatal("nothing was read")
		}
	}
	cancel()
	<-ended
}

// BenchmarkSample is one reading of an ordinary host: ten watched containers.
func BenchmarkSample(b *testing.B) {
	d := &daemon{host: 1e12, containers: map[string]*made{}}
	watched := map[string][]string{}
	for i := range 10 {
		name := fmt.Sprintf("shop-%d", i)
		d.containers[name] = &made{project: name, service: "web", memoryMB: 50, cpu: 1e9}
		watched[name] = []string{"web"}
	}
	m := New(listen(b, d), log.New(&bytes.Buffer{}, "", 0))
	m.Watch(watched)
	b.ReportAllocs()
	b.ResetTimer()
	for range b.N {
		d.pass(5, nil)
		m.sample(context.Background(), noon)
	}
}
