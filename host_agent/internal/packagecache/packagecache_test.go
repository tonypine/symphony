package packagecache

import (
	"compress/gzip"
	"context"
	"errors"
	"fmt"
	"io"
	"log"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"
)

// fakeRegistries stand in for npm's and Hex's: the files each serves, by "<host><path>", and every request they got.
type fakeRegistries struct {
	server *httptest.Server

	mu       sync.Mutex
	files    map[string]string
	requests []*http.Request
	// answer, when set, answers in place of the files.
	answer http.HandlerFunc
}

func newRegistries(t *testing.T, files map[string]string) *fakeRegistries {
	t.Helper()
	f := &fakeRegistries{files: files}
	f.server = httptest.NewServer(f)
	t.Cleanup(f.server.Close)
	return f
}

func (f *fakeRegistries) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	f.mu.Lock()
	f.requests = append(f.requests, r)
	body, ok := f.files[r.Host+r.URL.Path]
	answer := f.answer
	f.mu.Unlock()
	if answer != nil {
		answer(w, r)
		return
	}
	if !ok {
		http.Error(w, "no such package", http.StatusNotFound)
		return
	}
	etag := fmt.Sprintf(`"%x"`, len(body)*31+int(body[len(body)-1]))
	w.Header().Set("Etag", etag)
	w.Header().Set("Set-Cookie", "session=1")
	if r.Header.Get("If-None-Match") == etag {
		w.WriteHeader(http.StatusNotModified)
		return
	}
	w.Header().Set("Content-Type", "application/octet-stream")
	_, _ = io.WriteString(w, body)
}

func (f *fakeRegistries) set(name, body string) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.files[name] = body
}

func (f *fakeRegistries) answerWith(answer http.HandlerFunc) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.answer = answer
}

func (f *fakeRegistries) asked() []*http.Request {
	f.mu.Lock()
	defer f.mu.Unlock()
	return append([]*http.Request(nil), f.requests...)
}

// RoundTrip carries a request for a registry to the stand-in, naming the registry as its host.
func (f *fakeRegistries) RoundTrip(request *http.Request) (*http.Response, error) {
	if request.URL.Scheme != "https" {
		return nil, fmt.Errorf("a registry was asked over %s", request.URL.Scheme)
	}
	address, _ := url.Parse(f.server.URL)
	carried := request.Clone(request.Context())
	carried.Host, carried.URL.Scheme, carried.URL.Host = request.URL.Host, address.Scheme, address.Host
	return (&http.Transport{DisableCompression: true, DisableKeepAlives: true}).RoundTrip(carried)
}

type said struct {
	mu   sync.Mutex
	text strings.Builder
}

func (s *said) Write(data []byte) (int, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.text.Write(data)
}

func newCache(t *testing.T, registries *fakeRegistries) (*Cache, *said) {
	t.Helper()
	logs := &said{}
	cache := New(filepath.Join(t.TempDir(), "packages"), log.New(logs, "", 0))
	cache.Transport = registries
	// Before the folder goes: a fetch outlives the request that began it.
	t.Cleanup(cache.Close)
	return cache, logs
}

func get(t *testing.T, cache *Cache, path string, headers ...string) *httptest.ResponseRecorder {
	t.Helper()
	request := httptest.NewRequest(http.MethodGet, "/packages"+path, nil)
	for i := 0; i < len(headers); i += 2 {
		request.Header.Set(headers[i], headers[i+1])
	}
	response := httptest.NewRecorder()
	cache.ServeHTTP(response, request)
	return response
}

func wantBody(t *testing.T, response *httptest.ResponseRecorder, body string) {
	t.Helper()
	if response.Code != http.StatusOK || response.Body.String() != body {
		t.Fatalf("%d %q, want %q", response.Code, response.Body, body)
	}
}

const (
	alphaFile = "/npm/alpha/-/alpha-1.0.0.tgz"
	alphaURL  = "registry.npmjs.org/alpha/-/alpha-1.0.0.tgz"
)

func TestAPackageFileComesFromItsRegistryOnce(t *testing.T) {
	registries := newRegistries(t, map[string]string{
		alphaURL: "alpha's bytes", "registry.npmjs.org/@scope/beta/-/beta-2.0.0.tgz": "beta's bytes", "repo.hex.pm/tarballs/jason-1.4.4.tar": "jason's bytes",
	})
	cache, _ := newCache(t, registries)
	for range 2 {
		wantBody(t, get(t, cache, alphaFile), "alpha's bytes")
		wantBody(t, get(t, cache, "/npm/@scope/beta/-/beta-2.0.0.tgz"), "beta's bytes")
		wantBody(t, get(t, cache, "/npm/@scope%2fbeta/-/beta-2.0.0.tgz"), "beta's bytes")
		wantBody(t, get(t, cache, "/hex/tarballs/jason-1.4.4.tar"), "jason's bytes")
	}
	if asked := registries.asked(); len(asked) != 3 {
		t.Fatalf("the registries were asked %d times", len(asked))
	}
	// Another agent on the same folder has them too.
	again := New(cache.Root, cache.Log)
	again.Transport = nil
	wantBody(t, get(t, again, alphaFile), "alpha's bytes")
}

func TestNothingOfTheClientReachesARegistryButThePath(t *testing.T) {
	registries := newRegistries(t, map[string]string{alphaURL: "alpha's bytes", "registry.npmjs.org/alpha": "alpha's versions"})
	cache, _ := newCache(t, registries)
	sent := []string{"Authorization", "Bearer npm-token", "Cookie", "a=b", "Npm-Auth-Type", "web", "X-Secret", "s", "User-Agent", "npm/11 workspaces/false ci/symphony",
		"Accept", abbreviated + "; q=1.0, secret/accept", "If-None-Match", `"mine"`}
	wantBody(t, get(t, cache, "/npm/alpha?token=s", sent...), "alpha's versions")
	response := get(t, cache, alphaFile, sent...)
	wantBody(t, response, "alpha's bytes")
	if response.Header().Get("Set-Cookie") != "" {
		t.Fatal("a registry's cookie was passed on")
	}
	for _, request := range registries.asked() {
		for name, values := range request.Header {
			switch value := strings.Join(values, ","); {
			case name == "Connection": // This test's own transport's.
			case name == "User-Agent" && value == "symphony-package-cache", name == "Accept" && value == abbreviated:
			default:
				t.Errorf("%s: %s: %s was sent", request.URL, name, value)
			}
		}
		if request.URL.RawQuery != "" {
			t.Errorf("the query %q was sent", request.URL.RawQuery)
		}
	}
}

func TestVersionsAreAskedForAgainAndTheCopyAnswersWhileTheRegistryDoesNot(t *testing.T) {
	const url = "registry.npmjs.org/alpha"
	registries := newRegistries(t, map[string]string{url: "1.0.0"})
	cache, logs := newCache(t, registries)
	wantBody(t, get(t, cache, "/npm/alpha"), "1.0.0")
	wantBody(t, get(t, cache, "/npm/alpha"), "1.0.0")
	asked := registries.asked()
	if len(asked) != 2 || asked[1].Header.Get("If-None-Match") == "" {
		t.Fatalf("asked %d times, the last with %v", len(asked), asked[len(asked)-1].Header)
	}
	registries.set(url, "1.0.0 1.1.0")
	response := get(t, cache, "/npm/alpha")
	wantBody(t, response, "1.0.0 1.1.0")
	if unchanged := get(t, cache, "/npm/alpha", "If-None-Match", response.Header().Get("Etag")); unchanged.Code != http.StatusNotModified {
		t.Fatalf("the client's own copy, still right: %d", unchanged.Code)
	}

	registries.answerWith(func(w http.ResponseWriter, _ *http.Request) { w.WriteHeader(http.StatusServiceUnavailable) })
	wantBody(t, get(t, cache, "/npm/alpha"), "1.0.0 1.1.0")
	registries.server.Close()
	wantBody(t, get(t, cache, "/npm/alpha"), "1.0.0 1.1.0")
	if !strings.Contains(logs.text.String(), "the copy here answers") {
		t.Fatalf("logs %q", logs.text.String())
	}
	if none := get(t, cache, "/npm/beta"); none.Code != http.StatusBadGateway {
		t.Fatalf("no copy and no registry: %d", none.Code)
	}
}

func TestTheFormsOfAPackagesVersionsAreKeptApart(t *testing.T) {
	registries := newRegistries(t, nil)
	registries.answerWith(func(w http.ResponseWriter, r *http.Request) {
		body := "full"
		if r.Header.Get("Accept") == abbreviated {
			body = "abbreviated"
		}
		if r.Header.Get("Accept-Encoding") != "gzip" {
			_, _ = io.WriteString(w, body)
			return
		}
		w.Header().Set("Content-Encoding", "gzip")
		packed := gzip.NewWriter(w)
		_, _ = io.WriteString(packed, body)
		_ = packed.Close()
	})
	cache, _ := newCache(t, registries)
	for range 2 {
		wantBody(t, get(t, cache, "/npm/alpha"), "full")
		wantBody(t, get(t, cache, "/npm/alpha", "Accept", abbreviated+"; q=1.0, */*"), "abbreviated")
		response := get(t, cache, "/npm/alpha", "Accept-Encoding", "gzip, deflate, br")
		unpacked, err := gzip.NewReader(response.Body)
		if err != nil || response.Header().Get("Content-Encoding") != "gzip" {
			t.Fatalf("%v, %v", response.Header(), err)
		}
		if body, _ := io.ReadAll(unpacked); string(body) != "full" {
			t.Fatalf("body %q", body)
		}
	}
}

func TestARegistrysRefusalIsPassedOnAndNotKept(t *testing.T) {
	registries := newRegistries(t, map[string]string{})
	cache, _ := newCache(t, registries)
	if response := get(t, cache, alphaFile); response.Code != http.StatusNotFound || !strings.Contains(response.Body.String(), "no such package") {
		t.Fatalf("%d %q", response.Code, response.Body)
	}
	registries.set(alphaURL, "alpha's bytes")
	wantBody(t, get(t, cache, alphaFile), "alpha's bytes")
}

func TestARedirectAwayFromTheRegistryIsNotFollowed(t *testing.T) {
	registries := newRegistries(t, nil)
	registries.answerWith(func(w http.ResponseWriter, r *http.Request) {
		if r.Host != "registry.npmjs.org" {
			t.Errorf("%s was asked", r.Host)
		}
		http.Redirect(w, r, "https://elsewhere.example.com/alpha.tgz", http.StatusFound)
	})
	cache, _ := newCache(t, registries)
	if response := get(t, cache, alphaFile); response.Code != http.StatusBadGateway {
		t.Fatalf("%d", response.Code)
	}
}

func TestOnlyFilesOfTheKnownRegistriesAreAnswered(t *testing.T) {
	registries := newRegistries(t, map[string]string{})
	cache, _ := newCache(t, registries)
	for path, status := range map[string]int{
		"/npm/": http.StatusOK, "/hex": http.StatusOK, "/pypi/x": http.StatusNotFound, "/npm/../x": http.StatusNotFound,
		"/npm/a%2f..%2fb": http.StatusNotFound, "/npm/a//b": http.StatusNotFound, "/npm/a%20b": http.StatusNotFound, "/npm/a%0d%0ab": http.StatusNotFound,
		"/npm/" + strings.Repeat("a", 2000): http.StatusNotFound,
	} {
		if response := get(t, cache, path); response.Code != status {
			t.Errorf("%s: %d", path, response.Code)
		}
	}
	response := httptest.NewRecorder()
	cache.ServeHTTP(response, httptest.NewRequest(http.MethodPost, "/packages/npm/-/npm/v1/security/audits", nil))
	if response.Code != http.StatusMethodNotAllowed {
		t.Errorf("POST: %d", response.Code)
	}
	if asked := registries.asked(); len(asked) != 0 {
		t.Errorf("asked for %v", asked[0].URL)
	}
	for path, want := range map[string]string{"/packages/npm/x": "registry.npmjs.org", "/packages/hex/": "repo.hex.pm", "/packages/playwright/builds/x.zip": "cdn.playwright.dev", "/packages/x/y": "", "/npm/x": ""} {
		if host, ok := cache.RegistryHost(path); host != want || ok != (want != "") {
			t.Errorf("%s: %q, %t", path, host, ok)
		}
	}
}

func TestAHeadIsAnsweredWithoutABody(t *testing.T) {
	cache, _ := newCache(t, newRegistries(t, map[string]string{alphaURL: "alpha's bytes"}))
	response := httptest.NewRecorder()
	cache.ServeHTTP(response, httptest.NewRequest(http.MethodHead, "/packages"+alphaFile, nil))
	if response.Code != http.StatusOK || response.Body.Len() != 0 || response.Header().Get("Content-Length") != "13" {
		t.Fatalf("%d %v %q", response.Code, response.Header(), response.Body)
	}
}

// The agent stops while a file is on its way: the read is broken off and nothing of it stays in the folder.
func TestAClosedCacheLeavesNoUnfinishedFileAndReadsNothingMore(t *testing.T) {
	const betaFile = "/npm/beta/-/beta-1.0.0.tgz"
	registries := newRegistries(t, map[string]string{"registry.npmjs.org/beta/-/beta-1.0.0.tgz": "beta's bytes"})
	cache, _ := newCache(t, registries)
	wantBody(t, get(t, cache, betaFile), "beta's bytes")
	ended := make(chan struct{})
	defer close(ended)
	registries.answerWith(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Length", "13")
		_, _ = io.WriteString(w, "alpha")
		w.(http.Flusher).Flush()
		select {
		case <-r.Context().Done():
		case <-ended:
		}
	})
	response := httptest.NewRecorder()
	cache.ServeHTTP(response, httptest.NewRequest(http.MethodHead, "/packages"+alphaFile, nil))
	if response.Code != http.StatusOK {
		t.Fatalf("%d", response.Code)
	}
	unfinished := func() []string {
		found, _ := filepath.Glob(filepath.Join(cache.Root, unfinishedPrefix+"*"))
		return found
	}
	if len(unfinished()) != 1 {
		t.Fatalf("on its way: %v", unfinished())
	}

	cache.Close()
	if left := unfinished(); len(left) != 0 {
		t.Fatalf("an unfinished file stays: %v", left)
	}
	wantBody(t, get(t, cache, betaFile), "beta's bytes")
	asked := len(registries.asked())
	if refused := get(t, cache, alphaFile); refused.Code != http.StatusBadGateway || len(registries.asked()) != asked {
		t.Fatalf("a file it lacks: %d, the registry asked %d times more", refused.Code, len(registries.asked())-asked)
	}
}

// Many ask for one file at once: its registry is asked once, and one that goes away takes it from no other.
func TestRequestsForOneFileShareOneFetch(t *testing.T) {
	registries := newRegistries(t, nil)
	release := make(chan struct{})
	registries.answerWith(func(w http.ResponseWriter, _ *http.Request) {
		<-release
		_, _ = io.WriteString(w, "alpha's bytes")
	})
	cache, _ := newCache(t, registries)
	server := httptest.NewServer(cache)
	defer server.Close()
	address := server.URL + "/packages" + alphaFile

	impatient := http.Client{Timeout: 50 * time.Millisecond}
	if response, err := impatient.Get(address); err == nil {
		t.Fatalf("answered %d before the registry did", response.StatusCode)
	}
	bodies := make(chan string)
	for range 8 {
		go func() {
			response, err := http.Get(address)
			if err != nil {
				bodies <- err.Error()
				return
			}
			defer response.Body.Close()
			body, _ := io.ReadAll(response.Body)
			bodies <- string(body)
		}()
	}
	close(release)
	for range 8 {
		if body := <-bodies; body != "alpha's bytes" {
			t.Errorf("body %q", body)
		}
	}
	if asked := registries.asked(); len(asked) != 1 {
		t.Fatalf("asked %d times", len(asked))
	}
}

// copiesOnceRead is the cache's copies once its reads are over: a request that comes as a read ends shares that read, and a
// copy that is gone by then is passed on from the registry without being kept again.
func copiesOnceRead(cache *Cache) []copyOnDisk {
	cache.running.Wait()
	copies, _ := cache.copies()
	return copies
}

// damage changes the last byte of every copy in the cache.
func damage(t *testing.T, cache *Cache) {
	t.Helper()
	copies := copiesOnceRead(cache)
	if len(copies) == 0 {
		t.Fatal("no copy is kept")
	}
	for _, kept := range copies {
		data, err := os.ReadFile(kept.path)
		if err != nil {
			t.Fatal(err)
		}
		data[len(data)-1]++
		if err := os.WriteFile(kept.path, data, 0o600); err != nil {
			t.Fatal(err)
		}
	}
}

func TestADamagedCopyIsDroppedAndReadAgain(t *testing.T) {
	registries := newRegistries(t, map[string]string{alphaURL: "alpha's bytes"})
	cache, logs := newCache(t, registries)
	wantBody(t, get(t, cache, alphaFile), "alpha's bytes")
	damage(t, cache)
	wantBody(t, get(t, cache, alphaFile), "alpha's bytes")
	if asked := registries.asked(); len(asked) != 2 || !strings.Contains(logs.text.String(), "is dropped") {
		t.Fatalf("asked %d times, logs %q", len(asked), logs.text.String())
	}
	for _, left := range []string{"", "short", strings.Repeat("0", digestLine), strings.Repeat("0", digestLine) + "not json\n"} {
		if err := os.WriteFile(copiesOnceRead(cache)[0].path, []byte(left), 0o600); err != nil {
			t.Fatal(err)
		}
		wantBody(t, get(t, cache, alphaFile), "alpha's bytes")
	}
}

// The registry breaks off in the middle of a file: nothing of it is kept, and the next request reads it whole.
func TestAFileThatBreaksOffIsNotKept(t *testing.T) {
	registries := newRegistries(t, map[string]string{alphaURL: "alpha's bytes"})
	registries.answerWith(func(w http.ResponseWriter, _ *http.Request) {
		w.Header().Set("Content-Length", "13")
		_, _ = io.WriteString(w, "alpha")
	})
	cache, _ := newCache(t, registries)
	if body, err := getOverHTTP(t, cache, alphaFile); err == nil {
		t.Fatalf("a part of the file, %q, was given as the whole", body)
	}
	if copies, _ := cache.copies(); len(copies) != 0 {
		t.Fatalf("kept %v", copies)
	}
	registries.answerWith(nil)
	wantBody(t, get(t, cache, alphaFile), "alpha's bytes")
}

// joined is a request's context that calls then once, as the request first waits: it has joined its read by then.
type joined struct {
	context.Context
	once sync.Once
	then func()
}

func (j *joined) Done() <-chan struct{} {
	j.once.Do(j.then)
	return j.Context.Done()
}

// A read that broke off is still ending as a request joins it: the request gets a read of its own, not that one's failure.
func TestARequestThatJoinsABrokenReadReadsAgain(t *testing.T) {
	registries := newRegistries(t, map[string]string{alphaURL: "alpha's bytes"})
	cache, _ := newCache(t, registries)
	request := httptest.NewRequest(http.MethodGet, "/packages"+alphaFile, nil)
	known, path, _ := splitPath(request.URL.Path)
	key := fileOf(known, path, request.Header).key()

	broken := &fetch{begun: make(chan struct{}), done: make(chan struct{}), coming: &comingCopy{changed: make(chan struct{})}}
	broken.coming.end(nil, io.ErrUnexpectedEOF)
	broken.answer = answer{refusal: &refusal{status: http.StatusBadGateway}}
	close(broken.begun)
	cache.fetches = map[string]*fetch{key: broken}
	ctx := &joined{Context: context.Background(), then: func() {
		cache.mu.Lock()
		defer cache.mu.Unlock()
		delete(cache.fetches, key)
		close(broken.done)
	}}

	response := httptest.NewRecorder()
	cache.ServeHTTP(response, request.WithContext(ctx))
	wantBody(t, response, "alpha's bytes")
}

// A folder that can't be written, or a file larger than the cache: each request gets the registry's own answer.
func TestWhatCannotBeKeptIsPassedOn(t *testing.T) {
	registries := newRegistries(t, map[string]string{alphaURL: "alpha's bytes"})
	unwritable, logs := newCache(t, registries)
	if err := os.WriteFile(unwritable.Root, nil, 0o600); err != nil {
		t.Fatal(err)
	}
	small, _ := newCache(t, registries)
	small.MaxBytes = 5
	for _, cache := range []*Cache{unwritable, small} {
		response := get(t, cache, alphaFile)
		wantBody(t, response, "alpha's bytes")
		if response.Header().Get("Content-Type") != "application/octet-stream" || response.Header().Get("Set-Cookie") != "" {
			t.Fatalf("headers %v", response.Header())
		}
		if copies, _ := cache.copies(); len(copies) > 1 || (cache == small && len(copies) != 0) {
			t.Fatalf("kept %v", copies)
		}
	}
	if !strings.Contains(logs.text.String(), "can't be kept") {
		t.Fatalf("logs %q", logs.text.String())
	}

	registries.answerWith(func(w http.ResponseWriter, _ *http.Request) {
		w.Header().Set("Content-Length", "13")
		_, _ = io.WriteString(w, "alpha")
	})
	if body, err := getOverHTTP(t, small, alphaFile); err == nil {
		t.Fatalf("a part of the file, %q, was given as the whole", body)
	}
}

// getOverHTTP is the body a client gets from the cache, or why it did not get it whole.
func getOverHTTP(t *testing.T, cache *Cache, path string) (string, error) {
	t.Helper()
	server := httptest.NewUnstartedServer(cache)
	server.Config.ErrorLog = cache.Log
	server.Start()
	defer server.Close()
	response, err := http.Get(server.URL + "/packages" + path)
	if err != nil {
		return "", err
	}
	defer response.Body.Close()
	body, err := io.ReadAll(response.Body)
	if err == nil && response.StatusCode != http.StatusOK {
		// The read had ended before the request got to it: no file, and the client is told so.
		err = errors.New(response.Status)
	}
	return string(body), err
}

// A browser is over 100 MB: its bytes reach the client as they come, with the length it compares them to, and the next
// sandbox gets it from the copy.
func TestABrowserOfPlaywrightsIsPassedOnAsItComesAndKept(t *testing.T) {
	registries := newRegistries(t, nil)
	rest := make(chan struct{})
	registries.answerWith(func(w http.ResponseWriter, r *http.Request) {
		if r.Host != "cdn.playwright.dev" || r.URL.Path != "/builds/cft/140.0/linux64/chrome-linux64.zip" {
			t.Errorf("%s%s was asked for", r.Host, r.URL.Path)
		}
		w.Header().Set("Content-Length", "16")
		_, _ = io.WriteString(w, "chromium")
		w.(http.Flusher).Flush()
		<-rest
		_, _ = io.WriteString(w, " headed!")
	})
	cache, _ := newCache(t, registries)
	server := httptest.NewServer(cache)
	defer server.Close()
	address := server.URL + "/packages/playwright/builds/cft/140.0/linux64/chrome-linux64.zip"
	// Two at once, each given the length and what came so far while the rest is still on its way.
	var coming []*http.Response
	for range 2 {
		response, err := http.Get(address)
		if err != nil {
			t.Fatal(err)
		}
		defer response.Body.Close()
		if response.StatusCode != http.StatusOK || response.ContentLength != 16 {
			t.Fatalf("%d, %d bytes", response.StatusCode, response.ContentLength)
		}
		coming = append(coming, response)
	}
	close(rest)
	for _, response := range coming {
		if body, err := io.ReadAll(response.Body); err != nil || string(body) != "chromium headed!" {
			t.Fatalf("%q, %v", body, err)
		}
	}
	registries.server.CloseClientConnections()
	response := get(t, cache, "/playwright/builds/cft/140.0/linux64/chrome-linux64.zip")
	wantBody(t, response, "chromium headed!")
	if response.Header().Get("Content-Length") != "16" || len(registries.asked()) != 1 {
		t.Fatalf("%v, asked %d times", response.Header(), len(registries.asked()))
	}
}

// The disk fills up in the middle of a file: the client gets the rest from the registry itself.
func TestTheRestOfAFileTheDiskHasNoRoomForComesFromTheRegistry(t *testing.T) {
	cache, _ := newCache(t, newRegistries(t, map[string]string{alphaURL: "alpha's bytes"}))
	onDisk := filepath.Join(t.TempDir(), "unfinished")
	if err := os.WriteFile(onDisk, []byte("headalpha"), 0o600); err != nil {
		t.Fatal(err)
	}
	for _, written := range []int64{5, 0} {
		coming := &comingCopy{path: onDisk, size: 13, bodyStart: 4, changed: make(chan struct{})}
		coming.grew(written)
		wanted := fileOf(registries["npm"], "/alpha/-/alpha-1.0.0.tgz", nil)
		server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			if !cache.serveComing(w, r, wanted, coming) {
				t.Error("not answered")
			}
		}))
		defer server.Close()
		response, err := http.Get(server.URL)
		if err != nil {
			t.Fatal(err)
		}
		defer response.Body.Close()
		coming.end(errors.New("no space left on device"), nil)
		if body, err := io.ReadAll(response.Body); err != nil || string(body) != "alpha's bytes" {
			t.Fatalf("%q, %v", body, err)
		}
	}
}

// Past the limit the files unused longest go. When one was last used is on the disk: another agent, started since, knows it.
func TestTheFilesUnusedLongestGoPastTheLimit(t *testing.T) {
	files := map[string]string{}
	for _, name := range []string{"a", "b", "c", "d"} {
		files["registry.npmjs.org/"+name+"/-/"+name+"-1.0.0.tgz"] = strings.Repeat(name, 10_000)
	}
	registries := newRegistries(t, files)
	cache, _ := newCache(t, registries)
	path := func(name string) string { return "/npm/" + name + "/-/" + name + "-1.0.0.tgz" }
	for _, name := range []string{"a", "b", "c"} {
		wantBody(t, get(t, cache, path(name)), strings.Repeat(name, 10_000))
	}
	// Each was used an hour after the one before it; then the oldest is used again.
	copies, _ := cache.copies()
	if len(copies) != 3 {
		t.Fatalf("%d copies", len(copies))
	}
	for _, kept := range copies {
		data, _ := os.ReadFile(kept.path)
		usedAt := time.Now().Add(-time.Duration('z'-data[len(data)-1]) * time.Hour)
		if err := os.Chtimes(kept.path, usedAt, usedAt); err != nil {
			t.Fatal(err)
		}
	}
	if err := os.WriteFile(filepath.Join(cache.Root, unfinishedPrefix+"1"), nil, 0o600); err != nil {
		t.Fatal(err)
	}
	cache = New(cache.Root, cache.Log)
	cache.Transport, cache.MaxBytes = registries, 35_000
	t.Cleanup(cache.Close)
	wantBody(t, get(t, cache, path("a")), strings.Repeat("a", 10_000))
	wantBody(t, get(t, cache, path("d")), strings.Repeat("d", 10_000))

	// Room is made once the file is kept, which the client does not wait for.
	cache.Close()
	copies, total := cache.copies()
	left := ""
	for _, kept := range copies {
		data, _ := os.ReadFile(kept.path)
		left += string(data[len(data)-1])
	}
	if len(left) != 3 || strings.Contains(left, "b") || total > cache.MaxBytes {
		t.Fatalf("left %q, %d bytes", left, total)
	}
	if unfinished, _ := filepath.Glob(filepath.Join(cache.Root, unfinishedPrefix+"*")); len(unfinished) != 0 {
		t.Fatalf("an unfinished file stays: %v", unfinished)
	}
	if cache.maxBytes() != 35_000 || (&Cache{}).maxBytes() != 10<<30 {
		t.Fatal("the limit is not 10 GiB unless set")
	}
}

func TestTheAddressASandboxIsTold(t *testing.T) {
	if got := Environment("http://172.30.0.1:3128"); got != "SYMPHONY_PACKAGE_CACHE=http://172.30.0.1:3128/packages" {
		t.Fatal(got)
	}
}
