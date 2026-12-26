//go:build linux

package apply

import (
	"context"
	"crypto/hmac"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"reflect"
	"strings"
	"syscall"
	"testing"
	"time"

	"github.com/tonypine/symphony/host_agent/internal/manifest"
)

const (
	serverImage = "versity/versitygw:v1.12.0@sha256:6c597c8e9f7aa4ea25ebc1c414349949d1b385a08eac84705e1ec2a876bb8158"
	testKeyID   = "test-key-id"
	testSecret  = "-test_secret-access_key"
)

// fileServer has the real server on a host whose volume is a plain folder that counts as mounted, which takes no root.
// It runs as the test's own user, for the test to read what it writes as the agent, root, does.
func (h *deployHost) fileServer(t *testing.T, name string) dataService {
	t.Helper()
	applier := h.Applier
	project := h.prefix + "-" + name
	mount := applier.volumeMount(project, fileStorageService)
	data := filepath.Join(mount, volumeFolder)
	compose, _ := json.Marshal(map[string]any{
		"name": project,
		"services": map[string]any{fileStorageService: map[string]any{
			"image": serverImage, "restart": "unless-stopped", "user": fmt.Sprintf("%d:%d", os.Getuid(), os.Getgid()),
			"entrypoint": []string{"/bin/sh", "-ec", `mkdir -p /data/buckets
export ROOT_ACCESS_KEY_ID="$$(cat /run/secrets/file_storage_access_key_id)" ROOT_SECRET_ACCESS_KEY="$$(cat /run/secrets/file_storage_secret_access_key)"
if [ -e /data/read-only ]; then export VGW_READ_ONLY=true; fi
exec /usr/local/bin/docker-entrypoint.sh`},
			"environment": map[string]string{"VGW_BACKEND": "posix", "VGW_BACKEND_ARG": "/data/buckets", "VGW_HEALTH": "/_/health"},
			"secrets":     []string{"file_storage_access_key_id", "file_storage_secret_access_key"},
			"volumes":     []string{"files:/data"},
			"ports":       []string{"127.0.0.1::7070"},
			"healthcheck": map[string]any{"test": []string{"CMD", "wget", "-q", "-O", "/dev/null", "http://127.0.0.1:7070/_/health"}, "interval": "1s", "retries": 30},
		}},
		"volumes": map[string]any{"files": map[string]any{"external": true, "name": project + "_data"}},
		"secrets": map[string]any{
			"file_storage_access_key_id":     map[string]any{"file": "./secrets/id"},
			"file_storage_secret_access_key": map[string]any{"file": "./secrets/key"},
		},
	})
	folder := filepath.Join(applier.Root, project)
	mounts, _ := os.ReadFile(applier.MountInfo)
	err := errors.Join(os.MkdirAll(data, 0o755), os.MkdirAll(filepath.Join(folder, "secrets"), 0o700),
		os.WriteFile(filepath.Join(folder, "compose.yml"), compose, 0o600),
		os.WriteFile(filepath.Join(folder, "secrets", "id"), []byte(testKeyID), 0o600), os.WriteFile(filepath.Join(folder, "secrets", "key"), []byte(testSecret), 0o600),
		os.WriteFile(applier.MountInfo, append(mounts, []byte("90 22 7:3 / "+mount+" rw - ext4 /dev/loop3 rw\n")...), 0o600),
		applier.ensureDockerVolume(context.Background(), project, manifest.Volume{Name: project + "_data", Service: fileStorageService}))
	if err != nil {
		t.Fatal(err)
	}
	needAttributes(t, data)
	if output, err := exec.Command("docker", "compose", "-p", project, "--project-directory", folder, "-f", filepath.Join(folder, "compose.yml"), "up", "-d", "--wait").CombinedOutput(); err != nil {
		t.Fatalf("%v: %s", err, output)
	}
	if err := applier.ensureBucket(context.Background(), project); err != nil {
		t.Fatal(err)
	}
	return dataService{project, fileStorageService, h.container(t, project, fileStorageService)}
}

func newFileHost(t *testing.T) *deployHost {
	t.Helper()
	h := newDeployHost(t)
	if exec.Command("docker", "image", "inspect", serverImage).Run() != nil {
		if output, err := exec.Command("docker", "pull", "-q", serverImage).CombinedOutput(); err != nil {
			t.Skipf("no %s: %s", serverImage, output)
		}
	}
	h.Applier.MountInfo = filepath.Join(filepath.Dir(h.Applier.Root), "mountinfo")
	return h
}

// s3 asks the server for something as an S3 client does, signed with its key.
func s3(t *testing.T, of dataService, method, key, content string) (*http.Response, string) {
	t.Helper()
	port, err := exec.Command("docker", "port", of.container, "7070/tcp").Output()
	if err != nil {
		t.Fatal(err)
	}
	host := strings.TrimSpace(strings.Split(string(port), "\n")[0])
	request, err := http.NewRequest(method, "http://"+host+"/"+fileStorageBucket+"/"+key, strings.NewReader(content))
	if err != nil {
		t.Fatal(err)
	}
	digest := func(text string) string {
		sum := sha256.Sum256([]byte(text))
		return hex.EncodeToString(sum[:])
	}
	at := time.Now().UTC().Format("20060102T150405Z")
	scope := at[:8] + "/us-east-1/s3/aws4_request"
	canonical := strings.Join([]string{method, request.URL.EscapedPath(), "", "host:" + host, "x-amz-content-sha256:" + digest(content), "x-amz-date:" + at, "",
		"host;x-amz-content-sha256;x-amz-date", digest(content)}, "\n")
	signature := []byte("AWS4" + testSecret)
	for _, part := range append(strings.Split(scope, "/"), "AWS4-HMAC-SHA256\n"+at+"\n"+scope+"\n"+digest(canonical)) {
		mac := hmac.New(sha256.New, signature)
		mac.Write([]byte(part))
		signature = mac.Sum(nil)
	}
	request.Header.Set("X-Amz-Date", at)
	request.Header.Set("X-Amz-Content-Sha256", digest(content))
	request.Header.Set("Content-Type", "image/png")
	request.Header.Set("Authorization", "AWS4-HMAC-SHA256 Credential="+testKeyID+"/"+scope+", SignedHeaders=host;x-amz-content-sha256;x-amz-date, Signature="+hex.EncodeToString(signature))
	response, err := http.DefaultClient.Do(request)
	if err != nil {
		t.Fatal(err)
	}
	defer response.Body.Close()
	body, err := io.ReadAll(response.Body)
	if err != nil {
		t.Fatal(err)
	}
	return response, string(body)
}

func TestTheFilesOfARealServerAreMovedToAnother(t *testing.T) {
	h := newFileHost(t)
	from, to := h.fileServer(t, "from"), h.fileServer(t, "to")
	ctx := context.Background()
	keys := map[string]string{"notes/first.png": "the first", "empty": "", "large": strings.Repeat("0123456789", 1<<20)}
	for key, content := range keys {
		if response, said := s3(t, from, http.MethodPut, key, content); response.StatusCode != http.StatusOK {
			t.Fatalf("PUT %s: %s: %s", key, response.Status, said)
		}
	}
	if err := h.Applier.refuseWrites(ctx, from); err != nil {
		t.Fatal(err)
	}
	if response, _ := s3(t, from, http.MethodPut, "late", "x"); response.StatusCode != http.StatusForbidden {
		t.Fatalf("a write to a server that refuses them: %s", response.Status)
	}

	way := newRelay()
	copier := &DataCopier{Applier: h.Applier, Symphony: way, Alone: func(do func() error) error { return do() }, Log: log.New(io.Discard, "", 0)}
	sent, err := copier.send(ctx, copyRequest{CopyID: "cpy_1", Project: from.project, Services: []string{fileStorageService}})
	if err != nil {
		t.Fatal(err)
	}
	received, err := copier.receive(ctx, copyRequest{CopyID: "cpy_1", Project: to.project, Services: []string{fileStorageService}})
	if err != nil || !reflect.DeepEqual(sent, received) || sent[fileStorageService].Counts["files"] != 3 {
		t.Fatalf("sent %+v, received %+v, %v", sent, received, err)
	}
	for key, content := range keys {
		want, _ := s3(t, from, http.MethodGet, key, "")
		got, body := s3(t, to, http.MethodGet, key, "")
		if got.StatusCode != http.StatusOK || body != content || got.Header.Get("ETag") == "" || got.Header.Get("ETag") != want.Header.Get("ETag") || got.Header.Get("Content-Type") != "image/png" {
			t.Errorf("%s: %s, %d bytes, ETag %s for %s, %s", key, got.Status, len(body), got.Header.Get("ETag"), want.Header.Get("ETag"), got.Header.Get("Content-Type"))
		}
	}
	if response, _ := s3(t, to, http.MethodPut, "early", "x"); response.StatusCode != http.StatusForbidden {
		t.Fatalf("a write to a copy: %s", response.Status)
	}
	if err := h.Applier.allowWrites(ctx, to); err != nil {
		t.Fatal(err)
	}
	if response, said := s3(t, to, http.MethodPut, "after", "x"); response.StatusCode != http.StatusOK {
		t.Fatalf("a write after the move: %s: %s", response.Status, said)
	}
}

// Docker makes a bind's missing folder on the host's own disk by itself, and must not for a volume's.
func TestDockerStartsNothingOnAVolumeThatIsNotMounted(t *testing.T) {
	h := newDeployHost(t)
	project := h.prefix + "-unmounted"
	mount := h.Applier.volumeMount(project, fileStorageService)
	if err := os.MkdirAll(mount, 0o755); err != nil {
		t.Fatal(err)
	}
	volume := manifest.Volume{Name: project + "_data", Service: fileStorageService}
	if err := h.Applier.ensureDockerVolume(context.Background(), project, volume); err != nil {
		t.Fatal(err)
	}
	output, err := exec.Command("docker", "run", "--name", project, "-v", volume.Name+":/data", testImage, "touch", "/data/written").CombinedOutput()
	if err == nil || !strings.Contains(string(output), "no such file or directory") {
		t.Fatalf("%v: %s", err, output)
	}
	if entries, _ := os.ReadDir(mount); len(entries) != 0 {
		t.Fatalf("the host's own disk holds %v", entries)
	}
}

// It makes, mounts, fills, grows and removes a real image, which takes root and loop devices.
func TestARealVolumeHoldsItsSizeAndGrows(t *testing.T) {
	if lack := getLackForVolumes("linux", exec.LookPath, loopControl); lack != "" || os.Geteuid() != 0 {
		t.Skipf("needs root and loop devices: %s", lack)
	}
	h := newStorageHost(t)
	h.applier.RunProgram, h.applier.MountInfo = RunHostProgram, ""
	ctx := context.Background()
	t.Cleanup(func() { _ = h.applier.removeVolumeImages(ctx, previewProject) })
	h.apply(64)
	fill := func(name string, sizeMB int) error {
		file, err := os.Create(filepath.Join(h.data(), name))
		if err != nil {
			return err
		}
		_, err = file.Write(make([]byte, sizeMB<<20))
		return errors.Join(err, file.Sync(), file.Close())
	}
	if err := fill("fits", 30); err != nil {
		t.Fatal(err)
	}
	if err := fill("too large", 60); !errors.Is(err, syscall.ENOSPC) {
		t.Fatalf("60 MB more in 64: %v", err)
	}
	h.apply(256)
	if err := fill("too large", 60); err != nil {
		t.Fatalf("once it grew: %v", err)
	}
	if _, err := RunHostProgram(ctx, "umount", filepath.Dir(h.data())); err != nil {
		t.Fatal(err)
	}
	if err := h.applier.RestoreVolumes(ctx); err != nil || !exists(filepath.Join(h.data(), "fits")) {
		t.Fatalf("mounted again: %v", err)
	}

	// Files with no room here fail the copy, in words of their own, and leave nothing.
	from := newStorageHost(t)
	from.apply(200)
	from.put("files/large", strings.Repeat("x", 220<<20))
	way := newRelay()
	if _, err := from.copier(way).send(ctx, copyOfFiles); err != nil {
		t.Fatal(err)
	}
	if _, err := h.copier(way).receive(ctx, copyOfFiles); err == nil || err.Error() != "file-storage: the file storage here has no room for the files that come: raise its size limit" || exists(filepath.Join(h.data(), incomingFolder)) {
		t.Fatalf("a copy with no room: %v", err)
	}
	if err := h.applier.removeVolumeImages(ctx, previewProject); err != nil || exists(h.applier.volumesFolder(previewProject)) {
		t.Fatalf("removed: %v", err)
	}
}
