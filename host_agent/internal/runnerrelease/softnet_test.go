package runnerrelease

import (
	"archive/tar"
	"bytes"
	"context"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"testing"
)

func TestSoftnetIsDownloadedByItsVersion(t *testing.T) {
	var asked string
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		asked = r.URL.Path
		_, _ = w.Write([]byte("tarball"))
	}))
	defer server.Close()
	var out bytes.Buffer
	if err := SoftnetDownload(server.URL+"/", server.Client(), 0)(context.Background(), "0.26.0", "darwin-arm64", &out); err != nil {
		t.Fatal(err)
	}
	if asked != "/0.26.0/softnet.tar.gz" || out.String() != "tarball" {
		t.Fatalf("asked %s, got %s", asked, out.String())
	}
}

// softnet's tarball holds its program at its root, beside its licence and readme.
func softnetTarball(t *testing.T) []byte {
	return tarball(t,
		entry{name: "LICENSE", kind: tar.TypeReg, body: "licence"},
		entry{name: "README.md", kind: tar.TypeReg, body: "readme"},
		entry{name: "softnet", kind: tar.TypeReg, body: "a universal binary", mode: 0o755},
	)
}

func TestFetchSoftnetKeepsTheCheckedProgramInAFolderOfItsVersion(t *testing.T) {
	data := softnetTarball(t)
	cache := &Cache{Root: t.TempDir()}
	calls := 0
	download := func(_ context.Context, version, _ string, out io.Writer) error {
		calls++
		_, err := out.Write(data)
		return err
	}
	folder, err := cache.FetchSoftnet(context.Background(), "0.26.0", "darwin-arm64", digest(data), download)
	if err != nil {
		t.Fatal(err)
	}
	if folder != filepath.Join(cache.Root, "0.26.0") {
		t.Fatalf("folder %s", folder)
	}
	info, err := os.Stat(filepath.Join(folder, SoftnetExecutable))
	if err != nil || info.Mode().Perm() != 0o755 {
		t.Fatalf("program %v, err = %v", info, err)
	}
	if _, err := cache.FetchSoftnet(context.Background(), "0.26.0", "darwin-arm64", digest(data), download); err != nil || calls != 1 {
		t.Fatalf("fetched %d times, err = %v", calls, err)
	}
}

func TestFetchSoftnetRefusesWhatItCannotTrustAndKeepsNothing(t *testing.T) {
	data := softnetTarball(t)
	for name, c := range map[string]struct {
		version, digest string
		served          []byte
		want            string
	}{
		"not a version": {version: "../x", digest: digest(data), served: data, want: "not a version of softnet"},
		"wrong digest":  {version: "0.26.0", digest: digest([]byte("other")), served: data, want: "SHA-256"},
		"no program in it": {version: "0.26.0", digest: digest(tarball(t, entry{name: "README.md", kind: tar.TypeReg, body: "readme"})),
			served: tarball(t, entry{name: "README.md", kind: tar.TypeReg, body: "readme"}), want: "holds no softnet"},
	} {
		t.Run(name, func(t *testing.T) {
			cache := &Cache{Root: t.TempDir()}
			_, err := cache.FetchSoftnet(context.Background(), c.version, "darwin-arm64", c.digest, writing(c.served))
			if err == nil || !bytes.Contains([]byte(err.Error()), []byte(c.want)) {
				t.Fatalf("err = %v, want %q", err, c.want)
			}
			entries, _ := os.ReadDir(cache.Root)
			for _, entry := range entries {
				if entry.Name() == "0.26.0" {
					t.Fatal("kept a folder of the version")
				}
			}
		})
	}
}
