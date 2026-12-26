// Package packagecache keeps the packages a host's sandboxes install, so each comes from the network once per host. The
// egress proxy hands it the requests addressed to the proxy itself under /packages/ (egress.Proxy.Packages). It answers
// from its folder and reads what it lacks from the registry itself: a sandbox names a path and gets the registry's own
// bytes, and never writes. It knows three public sources, npm's registry, Hex's and Playwright's browser downloads, and sends
// none anything of the client's but the path: no credential, no cookie. So no private package can be in it.
//
// A package file (an npm .tgz, a Hex .tar, a browser's .zip) never changes: it is read once, and passed on as it comes, as a
// browser is over 100 MB. Anything else (a package's versions) is asked for
// again each time with its ETag, and the copy here answers only while the registry does not. Every copy carries the SHA-256
// of its bytes, compared before it is served: one that does not match is dropped and read again. The package managers check
// what they get against their lockfile as they do with the registry itself.
package packagecache

import (
	"bufio"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"hash"
	"io"
	"io/fs"
	"log"
	"net"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/download"
)

// DefaultMaxBytes is the most disk the copies take before those unused longest go.
const DefaultMaxBytes = 10 << 30

// Variable names the cache's address in a sandbox's environment, for the runner (SymphonyElixir.Runner.PackageCache).
const Variable = "SYMPHONY_PACKAGE_CACHE"

const (
	pathPrefix       = "/packages/"
	unfinishedPrefix = "unfinished-"
	// digestLine is the length of a copy's first line: the SHA-256 of all that follows it, in hex.
	digestLine = 2*sha256.Size + 1
	// maxRefusalBytes is the most of a registry's refusal that is passed on.
	maxRefusalBytes = 1 << 20
)

// Environment is Variable set to the address of the cache behind the egress proxy at proxy ("http://<address>:<port>").
func Environment(proxy string) string {
	return Variable + "=" + proxy + strings.TrimSuffix(pathPrefix, "/")
}

type registry struct {
	host string
	// packageFile matches the paths of files that never change.
	packageFile *regexp.Regexp
	// negotiates says the registry answers a path in several forms, by Accept and Accept-Encoding.
	negotiates bool
}

// registries are the only ones the cache reads, by the name that follows /packages/.
var registries = map[string]registry{
	"npm":        {host: "registry.npmjs.org", packageFile: regexp.MustCompile(`^/[^/]+(/[^/]+)?/-/.+\.tgz$`), negotiates: true},
	"hex":        {host: "repo.hex.pm", packageFile: regexp.MustCompile(`^/tarballs/[^/]+\.tar$`)},
	"playwright": {host: "cdn.playwright.dev", packageFile: regexp.MustCompile(`\.zip$`)},
}

// passedHeaders are the headers of a registry's answer a client gets.
var passedHeaders = []string{"Content-Type", "Content-Encoding", "Etag", "Last-Modified", "Cache-Control", "Vary"}

// Cache is the package cache of a host, in the folder Root.
type Cache struct {
	Root string
	// MaxBytes is the most disk the copies take (DefaultMaxBytes when zero).
	MaxBytes int64
	// Transport carries the requests to the registries.
	Transport http.RoundTripper
	Log       *log.Logger

	// reading ends, by stopReading, as the cache is closed; the fetches go on under it.
	reading     context.Context
	stopReading context.CancelFunc

	mu      sync.Mutex
	fetches map[string]*fetch
	closed  bool
	// running counts the fetches that have not ended; none is added once closed is set.
	running sync.WaitGroup

	sizeMu sync.Mutex
	// keptBytes is at least what the copies take; it is read from the folder when measured is false.
	keptBytes int64
	measured  bool
}

// New is the cache in the folder root. What an agent that stopped was still writing there goes.
func New(root string, logger *log.Logger) *Cache {
	unfinished, _ := filepath.Glob(filepath.Join(root, unfinishedPrefix+"*"))
	for _, path := range unfinished {
		_ = os.Remove(path)
	}
	reading, stopReading := context.WithCancel(context.Background())
	return &Cache{Root: root, Log: logger, reading: reading, stopReading: stopReading, Transport: &http.Transport{
		Proxy:       http.ProxyFromEnvironment,
		DialContext: (&net.Dialer{Timeout: 10 * time.Second}).DialContext, TLSHandshakeTimeout: 10 * time.Second,
		ResponseHeaderTimeout: 30 * time.Second, IdleConnTimeout: 90 * time.Second,
		MaxIdleConnsPerHost: 16, ForceAttemptHTTP2: true,
		// The registry's bytes, as they are.
		DisableCompression: true,
	}}
}

// Close breaks off the reads that go on and returns once nothing of the cache writes to its folder: a file not whole yet
// goes. What it is asked for afterwards comes from the copies, or is refused.
func (c *Cache) Close() {
	c.mu.Lock()
	c.closed = true
	c.mu.Unlock()
	c.stopReading()
	c.running.Wait()
}

// RegistryHost is the host of the registry a request's path names, false when it names none.
func (c *Cache) RegistryHost(path string) (string, bool) {
	known, _, ok := splitPath(path)
	return known.host, ok
}

func splitPath(path string) (registry, string, bool) {
	rest, ok := strings.CutPrefix(path, pathPrefix)
	if !ok {
		return registry{}, "", false
	}
	name, file, _ := strings.Cut(rest, "/")
	known, ok := registries[name]
	return known, "/" + file, ok
}

var pathSegment = regexp.MustCompile(`^[A-Za-z0-9@._~!*'()+-]+$`)

func isRegistryPath(path string) bool {
	if len(path) > 1024 {
		return false
	}
	for _, segment := range strings.Split(strings.TrimPrefix(path, "/"), "/") {
		if !pathSegment.MatchString(segment) || segment == "." || segment == ".." {
			return false
		}
	}
	return true
}

// file is one file of a registry, in one of its forms.
type file struct {
	host, path string
	// neverChanges is a package file's; any other is asked for again each time.
	neverChanges bool
	// accept and encoding are the form asked for.
	accept, encoding string
}

func (f file) url() string { return (&url.URL{Scheme: "https", Host: f.host, Path: f.path}).String() }

func (f file) key() string {
	digest := sha256.Sum256([]byte(strings.Join([]string{f.host, f.path, f.accept, f.encoding}, "\n")))
	return hex.EncodeToString(digest[:])
}

// abbreviated is the form of a package's versions the npm clients install from.
const abbreviated = "application/vnd.npm.install-v1+json"

// fileOf is the file a request asks for. Of its headers only the form is read, as one of the few there are.
func fileOf(known registry, path string, header http.Header) file {
	wanted := file{host: known.host, path: path, neverChanges: known.packageFile.MatchString(path)}
	if known.negotiates && !wanted.neverChanges {
		wanted.accept = "application/json"
		if strings.Contains(header.Get("Accept"), abbreviated) {
			wanted.accept = abbreviated
		}
		if strings.Contains(header.Get("Accept-Encoding"), "gzip") {
			wanted.encoding = "gzip"
		}
	}
	return wanted
}

// ServeHTTP answers a GET or a HEAD of a registry's file, under /packages/<registry>/. The registry's own address
// (/packages/npm/) answers 200 with nothing: the cache is there.
func (c *Cache) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	known, path, ok := splitPath(r.URL.Path)
	switch {
	case !ok:
		w.WriteHeader(http.StatusNotFound)
		return
	case r.Method != http.MethodGet && r.Method != http.MethodHead:
		w.WriteHeader(http.StatusMethodNotAllowed)
		return
	case path == "/":
		w.WriteHeader(http.StatusOK)
		return
	case !isRegistryPath(path):
		w.WriteHeader(http.StatusNotFound)
		return
	}
	wanted := fileOf(known, path, r.Header)
	if wanted.neverChanges && c.serveCopy(w, r, wanted) {
		return
	}
	got, brokeBefore, answered := c.shareRead(w, r, wanted)
	if brokeBefore {
		// The registry broke off before this request could read any of it: that failure is the earlier requests', and
		// this one gets a read of its own.
		got, _, answered = c.shareRead(w, r, wanted)
	}
	if answered {
		return
	}
	switch {
	case got.refusal != nil:
		got.refusal.write(w)
	case got.kept && c.serveCopy(w, r, wanted):
	default:
		c.relay(w, r, wanted, nothingSent)
	}
}

// shareRead joins the read of wanted and answers the request from it as it comes. When it could not, it gives the read's
// answer once it ended, and whether the read broke off before the request could read any of it. A request whose client went
// is answered.
func (c *Cache) shareRead(w http.ResponseWriter, r *http.Request, wanted file) (got answer, brokeBefore, answered bool) {
	going := c.join(wanted)
	select {
	case <-going.begun:
	case <-r.Context().Done():
		return answer{}, false, true
	}
	if going.coming != nil && c.serveComing(w, r, wanted, going.coming) {
		return answer{}, false, true
	}
	select {
	case <-going.done:
	case <-r.Context().Done():
		return answer{}, false, true
	}
	return going.answer, going.coming != nil && going.answer.refusal != nil, false
}

// serveCopy answers with the copy of wanted, false when there is none that is whole.
func (c *Cache) serveCopy(w http.ResponseWriter, r *http.Request, wanted file) bool {
	kept := c.open(wanted)
	if kept == nil {
		return false
	}
	defer kept.Close()
	// Its time is when it was last used, which outlives the agent.
	now := time.Now()
	_ = os.Chtimes(kept.file.Name(), now, now)
	for name, value := range kept.header {
		w.Header().Set(name, value)
	}
	http.ServeContent(w, r, "", time.Time{}, kept.body)
	return true
}

// answer is what a fetch came to: a copy kept, a refusal to pass on, or neither, when the copy could not be kept and each
// request reads the registry itself (relay).
type answer struct {
	kept    bool
	refusal *refusal
}

type refusal struct {
	status int
	header http.Header
	body   []byte
}

func (r *refusal) write(w http.ResponseWriter) {
	passHeaders(w.Header(), r.header)
	w.WriteHeader(r.status)
	_, _ = w.Write(r.body)
}

func passHeaders(to, from http.Header) {
	for _, name := range passedHeaders {
		if value := from.Get(name); value != "" {
			to.Set(name, value)
		}
	}
}

// fetch is one read of a file from its registry, which every request for it that comes meanwhile shares.
type fetch struct {
	// begun is closed once coming is set, or when the read ended with none.
	begun  chan struct{}
	coming *comingCopy
	// done is closed once answer is set.
	done   chan struct{}
	answer answer
}

// join is the read of wanted that goes on, or a new one. It is tied to no request, so a client that reads slowly, or goes,
// holds up no other; it ends with the cache (Close). A closed cache reads nothing more: its answer is a refusal.
func (c *Cache) join(wanted file) *fetch {
	key := wanted.key()
	c.mu.Lock()
	defer c.mu.Unlock()
	if going, ok := c.fetches[key]; ok {
		return going
	}
	going := &fetch{begun: make(chan struct{}), done: make(chan struct{})}
	if c.closed {
		going.answer = answer{refusal: &refusal{status: http.StatusBadGateway}}
		close(going.begun)
		close(going.done)
		return going
	}
	if c.fetches == nil {
		c.fetches = map[string]*fetch{}
	}
	c.fetches[key] = going
	c.running.Add(1)
	go func() {
		defer c.running.Done()
		var once sync.Once
		going.answer = c.fetch(wanted, func(coming *comingCopy) {
			once.Do(func() { going.coming = coming; close(going.begun) })
		})
		c.mu.Lock()
		delete(c.fetches, key)
		c.mu.Unlock()
		once.Do(func() { close(going.begun) })
		close(going.done)
	}()
	return going
}

// comingCopy is a package file while its registry sends it: requests read it from the disk behind the writes.
type comingCopy struct {
	path   string
	header http.Header
	// size is the body's, -1 when the registry does not say; bodyStart is where the body begins in the file at path.
	size, bodyStart int64

	mu sync.Mutex
	// written is how much of the body is on the disk; changed is closed, and made anew, each time it grows and as it ends.
	written int64
	changed chan struct{}
	ended   bool
	// stored is why the disk took no more, broken why the registry sent no more; both nil when the file is whole.
	stored, broken error
}

func (k *comingCopy) grew(length int64) {
	k.mu.Lock()
	defer k.mu.Unlock()
	k.written += length
	close(k.changed)
	k.changed = make(chan struct{})
}

func (k *comingCopy) end(stored, broken error) {
	k.mu.Lock()
	defer k.mu.Unlock()
	k.ended, k.stored, k.broken = true, stored, broken
	close(k.changed)
}

// open is the file as far as it came; nil once it ended, as it then takes its place in the cache or goes.
func (k *comingCopy) open() *os.File {
	k.mu.Lock()
	defer k.mu.Unlock()
	if k.ended {
		return nil
	}
	opened, err := os.Open(k.path)
	if err != nil {
		return nil
	}
	return opened
}

// serveComing answers with coming as it comes, false when it ended before this request could read it.
func (c *Cache) serveComing(w http.ResponseWriter, r *http.Request, wanted file, coming *comingCopy) bool {
	opened := coming.open()
	if opened == nil {
		return false
	}
	defer opened.Close()
	passHeaders(w.Header(), coming.header)
	if coming.size >= 0 {
		w.Header().Set("Content-Length", strconv.FormatInt(coming.size, 10))
	}
	w.WriteHeader(http.StatusOK)
	if r.Method == http.MethodHead {
		return true
	}
	for sent := int64(0); ; {
		coming.mu.Lock()
		written, changed, ended, stored, broken := coming.written, coming.changed, coming.ended, coming.stored, coming.broken
		coming.mu.Unlock()
		if sent < written {
			length, err := io.Copy(w, io.NewSectionReader(opened, coming.bodyStart+sent, written-sent))
			if err != nil {
				panic(http.ErrAbortHandler)
			}
			sent += length
			continue
		}
		switch {
		case !ended:
			// What came is the client's while the rest is on its way.
			_ = http.NewResponseController(w).Flush()
			select {
			case <-changed:
			case <-r.Context().Done():
				panic(http.ErrAbortHandler)
			}
		case stored != nil:
			// The disk is full: the rest comes straight from the registry.
			c.relay(w, r, wanted, sent)
			return true
		case broken != nil:
			panic(http.ErrAbortHandler)
		default:
			return true
		}
	}
}

func (c *Cache) fetch(wanted file, comes func(*comingCopy)) answer {
	etag := ""
	held := c.open(wanted)
	if held != nil {
		etag = held.header["Etag"]
		held.Close()
		if wanted.neverChanges {
			// The fetch that ended as this one was asked for.
			return answer{kept: true}
		}
	}
	var got answer
	err := download.Guarded(c.reading, 0, wanted.url(), func(ctx context.Context, moved func()) error {
		response, err := c.ask(ctx, wanted, etag)
		if err != nil {
			return err
		}
		defer response.Body.Close()
		body := download.Progress{Reader: response.Body, Moved: moved}
		switch {
		case response.StatusCode == http.StatusOK:
			got.kept, err = c.keep(wanted, response, body, comes)
			return err
		case response.StatusCode == http.StatusNotModified && held != nil:
			got.kept = true
			return nil
		case held != nil && (response.StatusCode >= 500 || response.StatusCode == http.StatusTooManyRequests):
			return fmt.Errorf("%s answered %s", wanted.host, response.Status)
		}
		said, err := io.ReadAll(io.LimitReader(body, maxRefusalBytes))
		got.refusal = &refusal{status: response.StatusCode, header: response.Header, body: said}
		return err
	})
	switch {
	case err == nil:
		return got
	case held != nil:
		c.Log.Printf("package cache: %s: %v; the copy here answers", wanted.url(), err)
		return answer{kept: true}
	}
	c.Log.Printf("package cache: %s: %v", wanted.url(), err)
	return answer{refusal: &refusal{status: http.StatusBadGateway}}
}

// ask requests wanted from its registry. What it sends is made here, none of it from a sandbox but the path.
func (c *Cache) ask(ctx context.Context, wanted file, etag string) (*http.Response, error) {
	request, err := http.NewRequestWithContext(ctx, http.MethodGet, wanted.url(), nil)
	if err != nil {
		return nil, err
	}
	request.Header.Set("User-Agent", "symphony-package-cache")
	for name, value := range map[string]string{"Accept": wanted.accept, "Accept-Encoding": wanted.encoding, "If-None-Match": etag} {
		if value != "" {
			request.Header.Set(name, value)
		}
	}
	client := http.Client{Transport: c.Transport, CheckRedirect: func(next *http.Request, before []*http.Request) error {
		if next.URL.Scheme != "https" || next.URL.Host != wanted.host || len(before) > 5 {
			return fmt.Errorf("%s leads to %s, which is not the registry", wanted.host, next.URL.Host)
		}
		return nil
	}}
	return client.Do(request)
}

// nothingSent is relay's sent for a client that has no answer yet, not even its headers.
const nothingSent = -1

// relay passes the registry's answer on, keeping nothing: for a copy that could not be kept. The client has
// the headers and the first sent bytes of the body already, or nothingSent.
func (c *Cache) relay(w http.ResponseWriter, r *http.Request, wanted file, sent int64) {
	started := sent != nothingSent
	err := download.Guarded(r.Context(), 0, wanted.url(), func(ctx context.Context, moved func()) error {
		response, err := c.ask(ctx, wanted, "")
		if err != nil {
			return err
		}
		defer response.Body.Close()
		body := download.Progress{Reader: response.Body, Moved: moved}
		if started {
			if response.StatusCode != http.StatusOK {
				return fmt.Errorf("%s answered %s", wanted.host, response.Status)
			}
			if _, err := io.CopyN(io.Discard, body, sent); err != nil {
				return err
			}
		} else {
			passHeaders(w.Header(), response.Header)
			if response.ContentLength >= 0 {
				w.Header().Set("Content-Length", strconv.FormatInt(response.ContentLength, 10))
			}
			w.WriteHeader(response.StatusCode)
			started = true
		}
		if r.Method == http.MethodHead {
			return nil
		}
		_, err = io.Copy(w, body)
		return err
	})
	if err == nil {
		return
	}
	if !started {
		w.WriteHeader(http.StatusBadGateway)
		return
	}
	// The client is told the answer broke off: it never takes a part for the whole.
	panic(http.ErrAbortHandler)
}

// A copy is a file: the SHA-256 of what follows, the copyHeader as JSON, each on a line, then the body.
type copyHeader struct {
	URL    string            `json:"url"`
	Header map[string]string `json:"header"`
}

type keptCopy struct {
	file   *os.File
	header map[string]string
	body   *io.SectionReader
}

func (k *keptCopy) Close() { k.file.Close() }

func (c *Cache) pathOf(wanted file) string {
	key := wanted.key()
	return filepath.Join(c.Root, key[:2], key)
}

// open is the copy of wanted, its bytes checked; nil when there is none. A damaged one goes.
func (c *Cache) open(wanted file) *keptCopy {
	path := c.pathOf(wanted)
	opened, err := os.Open(path)
	if err != nil {
		return nil
	}
	kept, err := read(opened)
	if err != nil {
		opened.Close()
		c.Log.Printf("package cache: the copy of %s is dropped: %v", wanted.url(), err)
		_ = os.Remove(path)
		return nil
	}
	return kept
}

func read(opened *os.File) (*keptCopy, error) {
	digest := make([]byte, digestLine)
	if _, err := io.ReadFull(opened, digest); err != nil {
		return nil, err
	}
	sum := sha256.New()
	reader := bufio.NewReader(io.TeeReader(opened, sum))
	line, err := reader.ReadBytes('\n')
	if err != nil {
		return nil, err
	}
	var header copyHeader
	if err := json.Unmarshal(line, &header); err != nil {
		return nil, err
	}
	length, err := io.Copy(io.Discard, reader)
	if err != nil {
		return nil, err
	}
	if string(digest) != hexLine(sum) {
		return nil, errors.New("its bytes are not the ones kept")
	}
	return &keptCopy{file: opened, header: header.Header, body: io.NewSectionReader(opened, int64(digestLine+len(line)), length)}, nil
}

func hexLine(sum hash.Hash) string { return hex.EncodeToString(sum.Sum(nil)) + "\n" }

// storage is the writes to a copy, which remember why one failed: a full disk is told from a registry that broke off.
type storage struct {
	file *os.File
	err  error
	// coming, when set, is told of what is written.
	coming *comingCopy
}

func (s *storage) Write(data []byte) (int, error) {
	n, err := s.file.Write(data)
	if s.coming != nil {
		s.coming.grew(int64(n))
	}
	if err != nil {
		s.err = err
	}
	return n, err
}

// keep writes the registry's answer as the copy of wanted: whole, or not at all. False when it can't be stored; the error is
// the registry's, which broke off. A package file is given to comes as its body begins.
func (c *Cache) keep(wanted file, response *http.Response, body io.Reader, comes func(*comingCopy)) (bool, error) {
	if response.ContentLength > c.maxBytes() {
		return false, nil
	}
	size, stored, broken := c.write(wanted, response, body, comes)
	if broken != nil {
		return false, broken
	}
	if stored != nil {
		c.Log.Printf("package cache: %s can't be kept: %v", wanted.url(), stored)
		return false, nil
	}
	c.makeRoom(size)
	return true, nil
}

func (c *Cache) write(wanted file, response *http.Response, body io.Reader, comes func(*comingCopy)) (size int64, stored, broken error) {
	path := c.pathOf(wanted)
	if err := os.MkdirAll(filepath.Dir(path), 0o700); err != nil {
		return 0, err, nil
	}
	unfinished, err := os.CreateTemp(c.Root, unfinishedPrefix)
	if err != nil {
		return 0, err, nil
	}
	defer os.Remove(unfinished.Name())
	defer unfinished.Close()
	passed := http.Header{}
	passHeaders(passed, response.Header)
	kept := copyHeader{URL: wanted.url(), Header: map[string]string{}}
	for name := range passed {
		kept.Header[name] = passed.Get(name)
	}
	line, err := json.Marshal(kept)
	if err != nil {
		return 0, err, nil
	}
	line = append(line, '\n')
	if _, err := unfinished.Write(append(make([]byte, digestLine), line...)); err != nil {
		return 0, err, nil
	}
	sum := sha256.New()
	sum.Write(line)
	bodyStart := int64(digestLine + len(line))
	disk := &storage{file: unfinished}
	if wanted.neverChanges {
		disk.coming = &comingCopy{path: unfinished.Name(), header: passed, size: response.ContentLength, bodyStart: bodyStart, changed: make(chan struct{})}
		defer func() { disk.coming.end(stored, broken) }()
		comes(disk.coming)
	}
	length, err := io.Copy(io.MultiWriter(disk, sum), body)
	if disk.err != nil {
		return 0, disk.err, nil
	}
	if err != nil {
		return 0, nil, err
	}
	if _, err := unfinished.WriteAt([]byte(hexLine(sum)), 0); err != nil {
		return 0, err, nil
	}
	if err := unfinished.Close(); err != nil {
		return 0, err, nil
	}
	return bodyStart + length, os.Rename(unfinished.Name(), path), nil
}

func (c *Cache) maxBytes() int64 {
	if c.MaxBytes > 0 {
		return c.MaxBytes
	}
	return DefaultMaxBytes
}

// makeRoom counts size more bytes kept and, past the limit, removes the copies unused longest until a tenth of it is free, so
// that not every copy after it looks through the folder.
func (c *Cache) makeRoom(size int64) {
	c.sizeMu.Lock()
	defer c.sizeMu.Unlock()
	if c.keptBytes += size; c.measured && c.keptBytes <= c.maxBytes() {
		return
	}
	copies, total := c.copies()
	if total > c.maxBytes() {
		sort.Slice(copies, func(i, j int) bool { return copies[i].usedAt.Before(copies[j].usedAt) })
		for _, unused := range copies {
			if total <= c.maxBytes()/10*9 {
				break
			}
			if err := os.Remove(unused.path); err != nil {
				c.Log.Printf("package cache: %v", err)
				continue
			}
			total -= unused.size
		}
	}
	c.keptBytes, c.measured = total, true
}

type copyOnDisk struct {
	path   string
	size   int64
	usedAt time.Time
}

func (c *Cache) copies() (copies []copyOnDisk, total int64) {
	_ = filepath.WalkDir(c.Root, func(path string, entry fs.DirEntry, err error) error {
		if err != nil || entry.IsDir() || strings.HasPrefix(entry.Name(), unfinishedPrefix) {
			return nil
		}
		if info, err := entry.Info(); err == nil {
			copies = append(copies, copyOnDisk{path: path, size: info.Size(), usedAt: info.ModTime()})
			total += info.Size()
		}
		return nil
	})
	return copies, total
}
