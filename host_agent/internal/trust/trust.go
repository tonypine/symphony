// Package trust is what the agent trusts Symphony's certificate by. A Symphony that serves hosts
// with its own certificate authority (no Tailscale Serve, no public certificate) hands that CA to a
// host as it enrols: whatever installs the agent (cloud-init's user-data, a Mac host VM's
// provisioning script, a CI job) writes the CA's PEM to <config dir>/ca.pem beside `url`. With it,
// every call the agent makes to Symphony trusts the system's roots and that CA, and each sandbox's
// runner trusts the bundle WriteBundle writes. Without it nothing changes: the system's roots only.
package trust

import (
	"crypto/tls"
	"crypto/x509"
	"errors"
	"fmt"
	"net/http"
	"os"
	"path/filepath"
)

// CAFile is the CA's file in the agent's config folder.
const CAFile = "ca.pem"

// BundleFile is the bundle WriteBundle writes in the agent's config folder: the system's roots and
// Symphony's CA, for the sandboxes.
const BundleFile = "ca-bundle.pem"

// SystemBundles are where a system keeps its roots as one PEM file, the first there wins: Debian
// and Ubuntu, Fedora and RHEL, then macOS and the BSDs.
var SystemBundles = []string{
	"/etc/ssl/certs/ca-certificates.crt",
	"/etc/pki/tls/certs/ca-bundle.crt",
	"/etc/ssl/cert.pem",
}

// Trust is Symphony's CA, when the config folder holds one.
type Trust struct {
	// CA is the CA's PEM, nil when Symphony's certificate is a public one.
	CA []byte
	// CAPath is the file the CA was read from.
	CAPath string
	pool   *x509.CertPool
}

// Load reads <configDir>/ca.pem. None is no CA: a Trust that trusts the system's roots only. One
// that holds no certificate is an error, naming the file.
func Load(configDir string) (*Trust, error) {
	path := filepath.Join(configDir, CAFile)
	data, err := os.ReadFile(path)
	if errors.Is(err, os.ErrNotExist) {
		return &Trust{}, nil
	}
	if err != nil {
		return nil, err
	}
	trust, err := FromPEM(data)
	if err != nil {
		return nil, fmt.Errorf("%s holds no certificate", path)
	}
	trust.CAPath = path
	return trust, nil
}

// FromPEM is a Trust of the system's roots and the CA in data (a Windows installer carries it after
// its program); empty data is the system's roots only, and data that holds no certificate an error.
func FromPEM(data []byte) (*Trust, error) {
	if len(data) == 0 {
		return &Trust{}, nil
	}
	pool, err := x509.SystemCertPool()
	if err != nil || pool == nil {
		pool = x509.NewCertPool()
	}
	if !pool.AppendCertsFromPEM(data) {
		return nil, errors.New("the CA holds no certificate")
	}
	return &Trust{CA: data, pool: pool}, nil
}

// HasCA says whether Symphony's own CA is trusted besides the system's roots.
func (t *Trust) HasCA() bool { return t != nil && len(t.CA) > 0 }

// Transport is http.DefaultTransport's settings (its proxy from the environment among them), trusting
// the system's roots and the CA; http.DefaultTransport itself when there is no CA.
func (t *Trust) Transport() *http.Transport {
	if !t.HasCA() {
		return http.DefaultTransport.(*http.Transport)
	}
	transport := http.DefaultTransport.(*http.Transport).Clone()
	transport.TLSClientConfig = &tls.Config{RootCAs: t.pool, MinVersion: tls.VersionTLS12}
	return transport
}

// Apply has client trust the CA, keeping its other settings; a nil client is left alone.
func (t *Trust) Apply(client *http.Client) {
	if client != nil && t.HasCA() {
		client.Transport = t.Transport()
	}
}

// WriteBundle writes, when there is a CA, the first of systemBundles there followed by the CA to
// path (0644, readable by every sandbox user), and answers path; with no CA it writes nothing and
// answers "".
func (t *Trust) WriteBundle(path string, systemBundles []string) (string, error) {
	if !t.HasCA() {
		return "", nil
	}
	var system []byte
	for _, candidate := range systemBundles {
		if data, err := os.ReadFile(candidate); err == nil {
			system = data
			break
		}
	}
	if system == nil {
		return "", fmt.Errorf("no system CA bundle in %v to add Symphony's CA to", systemBundles)
	}
	bundle := append(append([]byte{}, system...), '\n')
	bundle = append(bundle, t.CA...)
	temporary := path + ".new"
	if err := os.WriteFile(temporary, bundle, 0o644); err != nil {
		return "", err
	}
	if err := os.Chmod(temporary, 0o644); err != nil {
		return "", err
	}
	return path, os.Rename(temporary, path)
}
