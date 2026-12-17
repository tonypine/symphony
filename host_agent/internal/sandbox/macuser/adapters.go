//go:build !windows

package macuser

import (
	"archive/tar"
	"compress/gzip"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"sync"
)

// The UI adapters of a macOS host (uisession). macOS has no Docker, so the agent reads an adapter's
// artifact, the image ghcr.io/tonypine/symphony-ui-adapter-<adapter>:<tree> (scripts/build-adapter.sh,
// release-publish.yml's adapter-images), straight from the registry: the darwin/arm64 manifest's layers,
// whose adapter/ folder it unpacks once per tree into AdapterRoot, root's and readable by all.
const (
	adapterRegistry   = "https://ghcr.io"
	adapterRepository = "tonypine/symphony-ui-adapter-"
	// maxAdapterBytes bounds an adapter's unpacked folder: its Node modules and nothing else.
	maxAdapterBytes = 2 << 30
)

// Media types of an image index and of an image manifest, OCI's and Docker's.
var (
	indexTypes    = []string{"application/vnd.oci.image.index.v1+json", "application/vnd.docker.distribution.manifest.list.v2+json"}
	manifestTypes = []string{"application/vnd.oci.image.manifest.v1+json", "application/vnd.docker.distribution.manifest.v2+json"}
)

// registryFetcher copies an adapter's folder out of its artifact in the registry, once per tree.
type registryFetcher struct {
	registry string
	root     string
	client   *http.Client
	mu       sync.Mutex
}

type descriptor struct {
	MediaType string `json:"mediaType"`
	Digest    string `json:"digest"`
	Platform  *struct {
		OS           string `json:"os"`
		Architecture string `json:"architecture"`
	} `json:"platform"`
}

type imageManifest struct {
	MediaType string       `json:"mediaType"`
	Manifests []descriptor `json:"manifests"`
	Layers    []descriptor `json:"layers"`
}

// Fetch answers the adapter's folder in the cache, unpacking it from its artifact when it is not there.
func (f *registryFetcher) Fetch(ctx context.Context, adapter, tree string) (string, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	folder := filepath.Join(f.root, adapter+"-"+tree)
	if _, err := os.Stat(filepath.Join(folder, "bin", "adapter")); err == nil {
		return folder, nil
	}
	if err := os.MkdirAll(f.root, 0o755); err != nil {
		return "", err
	}
	partial := folder + ".partial"
	if err := os.RemoveAll(partial); err != nil {
		return "", err
	}
	repository := adapterRepository + adapter
	token, err := f.token(ctx, repository)
	if err != nil {
		return "", fmt.Errorf("the registry's token: %w", err)
	}
	layers, err := f.darwinLayers(ctx, repository, tree, token)
	if err != nil {
		return "", err
	}
	for _, layer := range layers {
		if err := f.unpackLayer(ctx, repository, layer, token, partial); err != nil {
			os.RemoveAll(partial)
			return "", fmt.Errorf("unpacking the artifact: %w", err)
		}
	}
	if _, err := os.Stat(filepath.Join(partial, "bin", "adapter")); err != nil {
		os.RemoveAll(partial)
		return "", errors.New("the artifact holds no adapter/bin/adapter")
	}
	if err := os.Rename(partial, folder); err != nil {
		return "", err
	}
	return folder, nil
}

// token is the registry's anonymous pull token for repository (its images are public).
func (f *registryFetcher) token(ctx context.Context, repository string) (string, error) {
	query := url.Values{"scope": {"repository:" + repository + ":pull"}, "service": {strings.TrimPrefix(f.registry, "https://")}}
	var answer struct {
		Token string `json:"token"`
	}
	if err := f.getJSON(ctx, f.registry+"/token?"+query.Encode(), "", nil, &answer); err != nil {
		return "", err
	}
	return answer.Token, nil
}

// darwinLayers are the layers of the artifact's darwin/arm64 image.
func (f *registryFetcher) darwinLayers(ctx context.Context, repository, reference, token string) ([]descriptor, error) {
	for range 2 {
		var manifest imageManifest
		accept := append(append([]string{}, indexTypes...), manifestTypes...)
		if err := f.getJSON(ctx, f.registry+"/v2/"+repository+"/manifests/"+reference, token, accept, &manifest); err != nil {
			return nil, fmt.Errorf("the artifact's manifest: %w", err)
		}
		if len(manifest.Manifests) == 0 {
			return manifest.Layers, nil
		}
		reference = ""
		for _, entry := range manifest.Manifests {
			if entry.Platform != nil && entry.Platform.OS == "darwin" && entry.Platform.Architecture == "arm64" {
				reference = entry.Digest
			}
		}
		if reference == "" {
			return nil, errors.New("the artifact has no darwin/arm64 image")
		}
	}
	return nil, errors.New("the artifact's index names another index")
}

func (f *registryFetcher) getJSON(ctx context.Context, address, token string, accept []string, into any) error {
	body, err := f.get(ctx, address, token, accept)
	if err != nil {
		return err
	}
	defer body.Close()
	return json.NewDecoder(io.LimitReader(body, 4<<20)).Decode(into)
}

func (f *registryFetcher) get(ctx context.Context, address, token string, accept []string) (io.ReadCloser, error) {
	request, err := http.NewRequestWithContext(ctx, http.MethodGet, address, nil)
	if err != nil {
		return nil, err
	}
	if token != "" {
		request.Header.Set("Authorization", "Bearer "+token)
	}
	if len(accept) > 0 {
		request.Header.Set("Accept", strings.Join(accept, ", "))
	}
	response, err := f.client.Do(request)
	if err != nil {
		return nil, err
	}
	if response.StatusCode != http.StatusOK {
		response.Body.Close()
		return nil, fmt.Errorf("%s: %s", address, response.Status)
	}
	return response.Body, nil
}

// unpackLayer unpacks the adapter/ folder of one gzipped layer into folder: folders, files and links
// that stay inside it, nothing else.
func (f *registryFetcher) unpackLayer(ctx context.Context, repository string, layer descriptor, token, folder string) error {
	body, err := f.get(ctx, f.registry+"/v2/"+repository+"/blobs/"+layer.Digest, token, nil)
	if err != nil {
		return err
	}
	defer body.Close()
	unzipped, err := gzip.NewReader(body)
	if err != nil {
		return err
	}
	return unpackAdapter(tar.NewReader(unzipped), folder)
}

func unpackAdapter(archive *tar.Reader, folder string) error {
	if err := os.MkdirAll(folder, 0o755); err != nil {
		return err
	}
	folder, err := filepath.EvalSymlinks(folder)
	if err != nil {
		return err
	}
	var written int64
	for {
		header, err := archive.Next()
		if errors.Is(err, io.EOF) {
			return nil
		}
		if err != nil {
			return err
		}
		name := strings.TrimPrefix(filepath.Clean("/"+header.Name), "/")
		relative, inAdapter := strings.CutPrefix(name, "adapter/")
		if !inAdapter || relative == "" {
			continue
		}
		path := filepath.Join(folder, relative)
		if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
			return err
		}
		// A link unpacked before may stand on the path: the entry's folder, its links followed,
		// must still be the adapter's.
		parent, err := filepath.EvalSymlinks(filepath.Dir(path))
		if err != nil || !within(folder, parent) {
			return fmt.Errorf("%s is outside the adapter", relative)
		}
		path = filepath.Join(parent, filepath.Base(path))
		switch header.Typeflag {
		case tar.TypeDir:
			if err := os.MkdirAll(path, 0o755); err != nil {
				return err
			}
		case tar.TypeReg:
			written += header.Size
			if written > maxAdapterBytes {
				return fmt.Errorf("the adapter is larger than %d bytes", maxAdapterBytes)
			}
			if err := writeFile(path, archive, header.FileInfo().Mode()); err != nil {
				return err
			}
		case tar.TypeSymlink:
			target := filepath.Join(filepath.Dir(path), header.Linkname)
			if filepath.IsAbs(header.Linkname) || !within(folder, target) {
				return fmt.Errorf("%s links outside the adapter", relative)
			}
			if err := os.Symlink(header.Linkname, path); err != nil {
				return err
			}
		default:
			return fmt.Errorf("%s is neither a folder, a file nor a link", relative)
		}
	}
}

func within(folder, path string) bool { return path == folder || strings.HasPrefix(path, folder+"/") }

// writeFile writes a file root's, readable by all, executable by all when the artifact's was.
func writeFile(path string, contents io.Reader, mode os.FileMode) error {
	permissions := os.FileMode(0o644)
	if mode&0o111 != 0 {
		permissions = 0o755
	}
	file, err := os.OpenFile(path, os.O_WRONLY|os.O_CREATE|os.O_EXCL, permissions)
	if err != nil {
		return err
	}
	if _, err := io.Copy(file, contents); err != nil {
		file.Close()
		return err
	}
	return file.Close()
}
