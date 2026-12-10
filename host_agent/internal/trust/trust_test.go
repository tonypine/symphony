package trust

import (
	"bytes"
	"crypto/tls"
	"crypto/x509"
	"encoding/pem"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// symphony is an HTTPS server whose certificate no system trusts, as Symphony's own CA's, with its CA's PEM.
func symphony(t *testing.T) (*httptest.Server, []byte) {
	t.Helper()
	server := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) { _, _ = w.Write([]byte("ok")) }))
	t.Cleanup(server.Close)
	return server, pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: server.Certificate().Raw})
}

func TestNoCAIsTheSystemsRootsAsToday(t *testing.T) {
	trust, err := Load(t.TempDir())
	if err != nil || trust.HasCA() || trust.Transport() != http.DefaultTransport {
		t.Fatalf("%+v %v", trust, err)
	}
	client := &http.Client{}
	trust.Apply(client)
	if client.Transport != nil {
		t.Fatal("a client changed with no CA")
	}
	if path, err := trust.WriteBundle(filepath.Join(t.TempDir(), BundleFile), SystemBundles); path != "" || err != nil {
		t.Fatalf("%q %v", path, err)
	}
	server, _ := symphony(t)
	if _, err := (&http.Client{Transport: trust.Transport()}).Get(server.URL); err == nil {
		t.Fatal("an unknown CA was trusted")
	}
}

func TestTheCAInTheConfigFolderIsTrustedByTheAgentsCalls(t *testing.T) {
	server, ca := symphony(t)
	config := t.TempDir()
	if err := os.WriteFile(filepath.Join(config, CAFile), ca, 0o644); err != nil {
		t.Fatal(err)
	}
	trust, err := Load(config)
	if err != nil || !trust.HasCA() {
		t.Fatalf("%+v %v", trust, err)
	}
	client := &http.Client{}
	trust.Apply(client)
	response, err := client.Get(server.URL)
	if err != nil {
		t.Fatal(err)
	}
	response.Body.Close()
	transport := client.Transport.(*http.Transport)
	if transport.TLSClientConfig.MinVersion != tls.VersionTLS12 || transport.Proxy == nil {
		t.Fatalf("tls %+v, proxy kept %t", transport.TLSClientConfig, transport.Proxy != nil)
	}
}

func TestACAFileWithNoCertificateIsRefusedByName(t *testing.T) {
	config := t.TempDir()
	_ = os.WriteFile(filepath.Join(config, CAFile), []byte("not a certificate"), 0o644)
	if _, err := Load(config); err == nil || !strings.Contains(err.Error(), "ca.pem holds no certificate") {
		t.Fatalf("%v", err)
	}
}

func TestTheSandboxBundleIsTheSystemsRootsThenTheCA(t *testing.T) {
	_, ca := symphony(t)
	config := t.TempDir()
	_ = os.WriteFile(filepath.Join(config, CAFile), ca, 0o644)
	trust, err := Load(config)
	if err != nil {
		t.Fatal(err)
	}
	system := filepath.Join(t.TempDir(), "system.pem")
	_ = os.WriteFile(system, []byte("SYSTEM ROOTS"), 0o600)
	path, err := trust.WriteBundle(filepath.Join(config, BundleFile), []string{"/nonexistent", system})
	if err != nil || path != filepath.Join(config, BundleFile) {
		t.Fatalf("%q %v", path, err)
	}
	data, _ := os.ReadFile(path)
	if !bytes.HasPrefix(data, []byte("SYSTEM ROOTS\n")) || !bytes.HasSuffix(data, ca) {
		t.Fatalf("bundle %q", data)
	}
	if info, _ := os.Stat(path); info.Mode().Perm() != 0o644 {
		t.Fatalf("mode %v", info.Mode())
	}
	// The CA in it parses as a certificate a runner's TLS would read.
	block, _ := pem.Decode(data[len("SYSTEM ROOTS\n"):])
	if _, err := x509.ParseCertificate(block.Bytes); err != nil {
		t.Fatal(err)
	}
	if _, err := trust.WriteBundle(path, []string{"/nonexistent"}); err == nil {
		t.Fatal("a bundle with no system roots")
	}
}

func TestTheCAAnInstallerCarriesIsTrustedByItsCalls(t *testing.T) {
	server, ca := symphony(t)
	trust, err := FromPEM(ca)
	if err != nil || !trust.HasCA() || trust.CAPath != "" {
		t.Fatalf("%+v %v", trust, err)
	}
	client := &http.Client{}
	trust.Apply(client)
	if response, err := client.Get(server.URL); err != nil {
		t.Fatal(err)
	} else {
		response.Body.Close()
	}
	if none, err := FromPEM(nil); err != nil || none.HasCA() {
		t.Fatalf("%+v %v", none, err)
	}
	if _, err := FromPEM([]byte("not a certificate")); err == nil {
		t.Fatal("a CA with no certificate was taken")
	}
}
