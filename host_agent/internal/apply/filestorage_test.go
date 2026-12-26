//go:build !windows

package apply

import (
	"archive/tar"
	"bytes"
	"context"
	"crypto/sha256"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"log"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"syscall"
	"testing"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/channel"
	"github.com/tonypine/symphony/host_agent/internal/manifest"
)

// secretName is a file's name no error may say.
const secretName = "files/invoices/ana maria.pdf"

// needAttributes skips the test where the disk of dir keeps no attributes on its files.
func needAttributes(t *testing.T, dir string) {
	t.Helper()
	probe := filepath.Join(dir, "probe")
	if err := os.WriteFile(probe, nil, 0o600); err != nil {
		t.Fatal(err)
	}
	defer os.Remove(probe)
	if err := setFileAttribute(probe, "user.probe", "x"); err != nil {
		t.Skipf("the disk keeps no attributes on its files: %v", err)
	}
}

// putStored puts a file as the server stores one: with its ETag and its content type.
func putStored(t *testing.T, buckets, name, content string, mode fs.FileMode, changedAt time.Time) {
	t.Helper()
	path := filepath.Join(buckets, name)
	err := errors.Join(os.MkdirAll(filepath.Dir(path), 0o755), os.WriteFile(path, []byte(content), 0o600),
		setFileAttribute(path, "user.etag", fmt.Sprintf("%x", sha256.Sum256([]byte(content)))), setFileAttribute(path, "user.content-type", "image/png\x00\xff"),
		os.Chmod(path, mode), os.Chtimes(path, changedAt, changedAt))
	if err != nil {
		t.Fatal(err)
	}
}

// fillBuckets has a bucket with an owner, files, a folder that is a file of S3's, and what the server keeps for itself.
func fillBuckets(t *testing.T, buckets string) {
	t.Helper()
	at := time.Date(2026, 12, 1, 10, 30, 0, 123456789, time.UTC)
	putStored(t, buckets, secretName, strings.Repeat("invoice ", 100_000), 0o644, at)
	putStored(t, buckets, "files/empty", "", 0o400, at.Add(time.Hour))
	putStored(t, buckets, "files/.sgwtmp/multipart/ab/1", "part", 0o644, at)
	folder := filepath.Join(buckets, "files", "a folder")
	err := errors.Join(os.Mkdir(folder, 0o755), setFileAttribute(folder, "user.etag", "of a folder"),
		setFileAttribute(filepath.Join(buckets, "files"), "user.acl", "the owner"),
		os.MkdirAll(filepath.Join(buckets, ".vgwlocks"), 0o755), os.WriteFile(filepath.Join(buckets, ".vgwlocks", "1"), nil, 0o600),
		os.Chtimes(folder, at, at), os.Chmod(filepath.Join(buckets, "files", "invoices"), 0o750))
	if err != nil {
		t.Fatal(err)
	}
}

type storedFile struct {
	mode       fs.FileMode
	changedAt  time.Time
	content    string
	attributes map[string]string
}

func readStored(t *testing.T, folder string) map[string]storedFile {
	t.Helper()
	stored := map[string]storedFile{}
	err := walkFiles(context.Background(), folder, func(name, at string, info fs.FileInfo) error {
		one := storedFile{mode: info.Mode(), changedAt: info.ModTime().UTC()}
		var err, unread error
		one.attributes, err = readFileAttributes(at)
		if info.Mode().IsRegular() {
			var content []byte
			content, unread = os.ReadFile(at)
			one.content = string(content)
		}
		stored[name] = one
		return errors.Join(err, unread)
	})
	if err != nil {
		t.Fatal(err)
	}
	return stored
}

func TestAnArchiveOfTheFilesKeepsTheirBytesModesTimesAndAttributes(t *testing.T) {
	dir := t.TempDir()
	needAttributes(t, dir)
	buckets, copied := filepath.Join(dir, "buckets"), filepath.Join(dir, "copied")
	fillBuckets(t, buckets)
	var archive bytes.Buffer
	if err := archiveFiles(context.Background(), buckets, &archive); err != nil {
		t.Fatal(err)
	}
	if err := unpackFiles(&archive, copied); err != nil {
		t.Fatal(err)
	}
	want, got := readStored(t, buckets), readStored(t, copied)
	if len(want) != 12 || want[secretName].attributes["user.content-type"] != "image/png\x00\xff" {
		t.Fatalf("%d are stored: %v", len(want), want[secretName].attributes)
	}
	for name, one := range want {
		if !reflect.DeepEqual(got[name], one) {
			t.Errorf("%s came as %v %v %v, and was %v %v %v", name, got[name].mode, got[name].changedAt, got[name].attributes, one.mode, one.changedAt, one.attributes)
		}
	}
	if len(got) != len(want) {
		t.Errorf("%d came of %d", len(got), len(want))
	}
}

func TestTheFilesAreCountedWithTheirAttributesAndWithoutTheServersOwn(t *testing.T) {
	dir := t.TempDir()
	needAttributes(t, dir)
	buckets := filepath.Join(dir, "buckets")
	if holds, err := holdsFiles(context.Background(), buckets); err != nil || holds {
		t.Fatalf("no folder holds %t, %v", holds, err)
	}
	fillBuckets(t, buckets)
	counts, err := countFiles(context.Background(), buckets)
	if err != nil || counts != (fileCounts{files: 2, bytes: 800_000, attributes: 4}) {
		t.Fatalf("counts %+v, %v", counts, err)
	}
	if held, err := measureFiles(context.Background(), buckets); err != nil || held != 800_004 {
		t.Fatalf("%d bytes, %v", held, err)
	}
	for name, want := range map[string]bool{"files/x": true, "files/.sgwtmp/x": false, ".vgwlocks/x": false, "files": false} {
		folder := filepath.Join(t.TempDir(), "buckets")
		if err := os.MkdirAll(filepath.Join(folder, name), 0o755); err != nil {
			t.Fatal(err)
		}
		if holds, err := holdsFiles(context.Background(), folder); err != nil || holds != want {
			t.Errorf("%s: holds %t, %v", name, holds, err)
		}
	}
}

func TestAnArchiveThatLeavesItsFolderIsRefused(t *testing.T) {
	for what, header := range map[string]tar.Header{
		"up":             {Typeflag: tar.TypeReg, Name: "../" + secretName},
		"up in between":  {Typeflag: tar.TypeReg, Name: "files/../../" + secretName},
		"round about":    {Typeflag: tar.TypeReg, Name: "files/../" + secretName},
		"absolute":       {Typeflag: tar.TypeReg, Name: "/" + secretName},
		"a link":         {Typeflag: tar.TypeSymlink, Name: "ana maria.pdf", Linkname: "/etc/passwd"},
		"a hard link":    {Typeflag: tar.TypeLink, Name: "ana maria.pdf", Linkname: "/etc/passwd"},
		"a device":       {Typeflag: tar.TypeChar, Name: "ana maria.pdf"},
		"the system's":   {Typeflag: tar.TypeReg, Name: "ana maria.pdf", PAXRecords: map[string]string{"SCHILY.xattr.security.capability": "x"}},
		"without folder": {Typeflag: tar.TypeReg, Name: secretName},
	} {
		dir := t.TempDir()
		var archive bytes.Buffer
		writer := tar.NewWriter(&archive)
		if err := errors.Join(writer.WriteHeader(&header), writer.Close()); err != nil {
			t.Fatal(err)
		}
		err := unpackFiles(&archive, filepath.Join(dir, "incoming"))
		if err == nil || strings.Contains(err.Error(), "ana maria") {
			t.Errorf("%s: %v", what, err)
		}
		if entries, _ := os.ReadDir(dir); len(entries) != 1 {
			t.Errorf("%s: left %v beside its folder", what, entries)
		}
	}
}

func TestAnErrorOfTheFilesNamesNone(t *testing.T) {
	dir := t.TempDir()
	needAttributes(t, dir)
	link := filepath.Join(dir, "ana maria.pdf")
	if err := os.Symlink("/etc/passwd", link); err != nil {
		t.Fatal(err)
	}
	if err := archiveFiles(context.Background(), dir, io.Discard); err == nil || strings.Contains(err.Error(), "ana maria") {
		t.Errorf("a link: %v", err)
	}
	for _, err := range []error{
		&fs.PathError{Op: "write", Path: link, Err: syscall.ENOSPC},
		&os.LinkError{Op: "rename", Old: link, New: link, Err: syscall.ENOSPC},
	} {
		if told := getErrorWithoutName(err); strings.Contains(told.Error(), "ana maria") || !errors.Is(told, syscall.ENOSPC) {
			t.Errorf("told %v", told)
		}
	}
	if os.Geteuid() == 0 {
		return // Root reads everything.
	}
	_ = os.Remove(link)
	if err := os.WriteFile(link, nil, 0); err != nil {
		t.Fatal(err)
	}
	if err := archiveFiles(context.Background(), dir, io.Discard); err == nil || strings.Contains(err.Error(), "ana maria") {
		t.Errorf("one that can't be read: %v", err)
	}
}

// Its writes

func TestAFileStorageRefusesWritesAfterOneRestartAndTakesThemAgain(t *testing.T) {
	h := newStorageHost(t)
	h.apply(200)
	settle := func(state string) manifest.SiteDataReport {
		data := []manifest.SiteData{{ID: "mov_1", Project: previewProject, Services: []string{fileStorageService}, State: state, Enforced: state == manifest.SiteDataReadOnly}}
		return h.applier.SiteData(context.Background(), data, nil)[0]
	}
	for range 2 {
		if report := settle(manifest.SiteDataReadOnly); report.State != manifest.SiteDataReadOnly || !report.Enforced || !h.refuses {
			t.Fatalf("report %+v, refuses %t", report, h.refuses)
		}
	}
	if h.ran("restart") != 1 {
		t.Fatalf("changes %v", h.changes)
	}
	if err := writeMark(filepath.Join(h.data(), fileStorageCopyMark)); err != nil {
		t.Fatal(err)
	}
	for range 2 {
		if report := settle(manifest.SiteDataWritable); report.State != manifest.SiteDataWritable || h.refuses {
			t.Fatalf("report %+v, refuses %t", report, h.refuses)
		}
	}
	if h.ran("restart") != 2 || exists(filepath.Join(h.data(), fileStorageCopyMark)) {
		t.Fatalf("changes %v", h.changes)
	}

	// A server that takes writes all the same is no read-only one.
	h.stubborn = true
	if report := settle(manifest.SiteDataReadOnly); report.State != manifest.SiteDataFailed || report.Error != "file-storage: it still takes writes after its restart" {
		t.Fatalf("report %+v", report)
	}
}

func TestNothingIsReadOrWrittenWhileTheVolumeIsNotMounted(t *testing.T) {
	h := newStorageHost(t)
	h.apply(200)
	h.restartHost()
	h.containers[0].state = "running"
	of := dataService{previewProject, fileStorageService, "files-1"}
	copier := &DataCopier{Applier: h.applier}
	_, counting := copier.counts(context.Background(), of, "app")
	_, dumping := copier.dump(context.Background(), of)
	for what, err := range map[string]error{
		"refuse": h.applier.refuseWrites(context.Background(), of), "allow": h.applier.allowWrites(context.Background(), of),
		"count": counting, "dump": dumping, "bucket": h.applier.ensureBucket(context.Background(), previewProject),
		"receive": copier.receiveFiles(context.Background(), of, nil),
	} {
		if err == nil || err.Error() != "its volume is not mounted" {
			t.Errorf("%s: %v", what, err)
		}
	}
	if _, said := h.applier.dataBytes(context.Background(), of); said || exists(h.data()) {
		t.Error("it says how much it holds")
	}
}

// Its bucket

func TestTheDataStepMakesTheBucketOnceTheDataIsHealthy(t *testing.T) {
	h := newStorageHost(t)
	h.apply(200)
	var healthyAt, madeAt int
	asked := 0
	run := h.applier.Run
	h.applier.Run = func(ctx context.Context, dir string, args ...string) ([]byte, error) {
		asked++
		output, err := run(ctx, dir, args...)
		command := strings.Join(args, " ")
		if strings.Contains(command, "{{.Status}}") && strings.Contains(command, "project="+previewProject+" ") {
			healthyAt = max(healthyAt, 0)
			if healthyAt == 0 {
				healthyAt = asked
				return bytes.ReplaceAll(output, []byte("Up (healthy)"), []byte("Up (health: starting)")), err
			}
		}
		if strings.Contains(command, "create-bucket") {
			madeAt = asked
		}
		return output, err
	}
	deployer := h.deployer(t, h.applier.Root, t.TempDir())
	deployer.Applier = h.applier
	secrets := filepath.Join(h.applier.Root, previewProject, "secrets")
	if err := errors.Join(os.MkdirAll(secrets, 0o700), os.WriteFile(filepath.Join(secrets, "file_storage_access_key_id"), []byte("the-key-id"), 0o600)); err != nil {
		t.Fatal(err)
	}
	deploy := func(id string) manifest.DeployReport {
		project := manifest.Project{Name: "shop-preview-" + id, Files: map[string]string{"compose.yml": "{}"}}
		if err := deployer.Converge(context.Background(), []manifest.Deploy{{ID: id, State: manifest.DeployRunning, Project: project, Data: previewProject, Migration: "migrate"}}, false, nil); err != nil {
			t.Fatal(err)
		}
		return deployer.report(id)
	}
	h.bucketFails = "api error AccessDenied for the-key-id"
	report := deploy("one")
	if healthyAt == 0 || madeAt < healthyAt+1 {
		t.Fatalf("the bucket was made at %d, and the data looked at first at %d", madeAt, healthyAt)
	}
	if report.State != manifest.DeployFailed || lastStep(report) != manifest.DeployStepData || report.Error != "The file storage's bucket could not be made: api error AccessDenied for …" {
		t.Fatalf("report %+v", report)
	}
	h.bucketFails, h.exit = "", map[string]string{"migrate": "0"}
	if report := deploy("two"); !exists(filepath.Join(h.data(), bucketsFolder, fileStorageBucket)) || lastStep(report) == manifest.DeployStepData {
		t.Fatalf("report %+v", report)
	}
	made := h.ran("create-bucket")
	if deploy("three"); h.ran("create-bucket") != made {
		t.Fatal("a bucket that is there was made again")
	}
}

func TestDataWithNoFileStorageGetsNoBucket(t *testing.T) {
	h := newStorageHost(t)
	h.containers = []thing{{id: "db-1", project: previewProject, service: postgresService, state: "running"}}
	if err := h.applier.ensureBucket(context.Background(), previewProject); err != nil || len(h.changes) != 0 {
		t.Fatalf("%v, changes %v", err, h.changes)
	}
}

// A copy

// newCopyOfFiles is the source of a copy and its target, each on a host of its own.
func newCopyOfFiles(t *testing.T) (from, to *storageHost) {
	from, to = newStorageHost(t), newStorageHost(t)
	from.apply(200)
	to.apply(200)
	needAttributes(t, from.data())
	fillBuckets(t, filepath.Join(from.data(), bucketsFolder))
	if err := os.MkdirAll(filepath.Join(to.data(), bucketsFolder, fileStorageBucket), 0o755); err != nil {
		t.Fatal(err)
	}
	return from, to
}

func (h *storageHost) copier(way *relay) *DataCopier {
	return &DataCopier{Applier: h.applier, Symphony: way, Alone: func(do func() error) error { return do() }, Log: log.New(io.Discard, "", 0)}
}

var copyOfFiles = copyRequest{CopyID: "cpy_1", Project: previewProject, Services: []string{fileStorageService}}

func TestTheFilesAreCopiedWholeAndACopyIsOnlyCopiedOver(t *testing.T) {
	from, to := newCopyOfFiles(t)
	for range 2 {
		way := newRelay()
		sent, err := from.copier(way).send(context.Background(), copyOfFiles)
		if err != nil {
			t.Fatal(err)
		}
		received, err := to.copier(way).receive(context.Background(), copyOfFiles)
		if err != nil || !reflect.DeepEqual(sent, received) {
			t.Fatalf("sent %+v, received %+v, %v", sent, received, err)
		}
		if counts := sent[fileStorageService].Counts; !reflect.DeepEqual(counts, map[string]int64{"files": 2, "bytes": 800_000, "attributes": 4}) {
			t.Fatalf("counts %v", counts)
		}
		if !reflect.DeepEqual(readStored(t, filepath.Join(from.data(), bucketsFolder)), readStored(t, filepath.Join(to.data(), bucketsFolder))) {
			t.Fatal("what came is not what was sent")
		}
	}
	if !to.refuses || to.containers[0].state != "running" || exists(filepath.Join(to.data(), incomingFolder)) {
		t.Fatalf("refuses %t, server %s", to.refuses, to.containers[0].state)
	}
	held := from.applier.DataBytes(context.Background())
	if len(held) != 0 {
		t.Fatalf("the double lists no running container, and says %v", held)
	}
	facts := []manifest.ProjectFacts{{Name: previewProject, Containers: []manifest.ContainerFacts{{ID: "files-1", Service: fileStorageService, State: "running"}}}}
	from.applier.PutDataSizes(context.Background(), facts)
	if size := facts[0].Containers[0].DataBytes; size == nil || *size != 800_004 {
		t.Fatalf("size %v", size)
	}

	// Once it takes writes it is a site's own.
	of := dataService{previewProject, fileStorageService, "files-1"}
	if err := to.applier.allowWrites(context.Background(), of); err != nil {
		t.Fatal(err)
	}
	way := newRelay()
	if _, err := from.copier(way).send(context.Background(), copyOfFiles); err != nil {
		t.Fatal(err)
	}
	if _, err := to.copier(way).receive(context.Background(), copyOfFiles); err == nil || err.Error() != "file-storage: the file storage here already holds files that are no copy's, and is kept" {
		t.Fatalf("copied over a site's files: %v", err)
	}
	if to.read("files/empty") != "" {
		t.Fatal("the site's file went")
	}
}

func TestAFileThatCameWhileACopyCameIsKept(t *testing.T) {
	from, to := newCopyOfFiles(t)
	way := newRelay()
	if _, err := from.copier(way).send(context.Background(), copyOfFiles); err != nil {
		t.Fatal(err)
	}
	copier := to.copier(way)
	copier.Alone = func(do func() error) error {
		to.put("files/late", "a site's")
		return do()
	}
	_, err := copier.receive(context.Background(), copyOfFiles)
	if err == nil || !strings.Contains(err.Error(), "are no copy's, and is kept") || to.read("files/late") != "a site's" || to.containers[0].state != "running" || exists(filepath.Join(to.data(), incomingFolder)) {
		t.Fatalf("%v, late %q, server %s", err, to.read("files/late"), to.containers[0].state)
	}
}

func TestACopyOfFilesCutShortLeavesTheBucketAsItWas(t *testing.T) {
	from, to := newCopyOfFiles(t)
	before := readStored(t, filepath.Join(from.data(), bucketsFolder))
	for what, way := range map[string]*relay{
		"cut": {pieces: map[int64]channel.CopyPiece{}, lose: 2},
		"altered": {pieces: map[int64]channel.CopyPiece{}, alter: func(piece *channel.CopyPiece) {
			if piece.End {
				piece.SHA256 = "another"
			}
		}},
	} {
		_, _ = from.copier(way).send(context.Background(), copyOfFiles)
		_, err := to.copier(way).receive(context.Background(), copyOfFiles)
		if want := map[string]string{"cut": "the copy was given up", "altered": "its SHA-256 is another"}[what]; err == nil || !strings.Contains(err.Error(), want) {
			t.Fatalf("%s: %v", what, err)
		}
		holds, err := holdsFiles(context.Background(), filepath.Join(to.data(), bucketsFolder))
		if err != nil || holds || exists(filepath.Join(to.data(), incomingFolder)) || exists(filepath.Join(to.data(), fileStorageCopyMark)) || to.ran("stop") != 0 {
			t.Fatalf("%s: holds %t, %v, changes %v", what, holds, err, to.changes)
		}
	}
	if !reflect.DeepEqual(before, readStored(t, filepath.Join(from.data(), bucketsFolder))) {
		t.Fatal("the source changed")
	}
}

func TestAnUnknownServiceIsNeitherCountedNorCopied(t *testing.T) {
	ran := 0
	copier := &DataCopier{Applier: Applier{Run: func(context.Context, string, ...string) ([]byte, error) {
		ran++
		return nil, nil
	}}}
	of := dataService{previewProject, "mysql", "db-1"}
	_, counting := copier.counts(context.Background(), of, "app")
	_, dumping := copier.dump(context.Background(), of)
	if counting == nil || dumping == nil || copier.receiveService(context.Background(), of, nil) == nil || ran != 0 {
		t.Fatalf("counted %v, dumped %v, ran %d commands", counting, dumping, ran)
	}
}
