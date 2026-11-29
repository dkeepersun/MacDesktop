package main

import (
	"bytes"
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/pem"
	"errors"
	"fmt"
	"io"
	"log"
	"math/big"
	"net"
	"net/http"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"time"

	"golang.org/x/crypto/bcrypt"
)

func TestSignalingServesHTTPSAndWSS(t *testing.T) {
	// An environment file from before D-10 still sets the access key. The Go service starts, says
	// it ignores the key, and tells a registration with it to sign in.
	const accessKey = "configured-test-key"
	t.Setenv("MAC_DESKTOP_ACCESS_KEY", accessKey)
	cert, key := selfSignedKeyPair(t, 1)
	configureTLSFiles(t, cert, key)
	logFile := captureServiceLogs(t)
	baseURL := "https://" + startGoService(t)
	assertServiceLog(t, logFile, "MAC_DESKTOP_ACCESS_KEY is no longer used and is ignored")
	client := trustedHTTPClient(t, nil, cert)

	t.Run("HTTPS admin asks the admin to sign in and sets a secure cookie", func(t *testing.T) {
		response, err := client.Get(baseURL + "/")
		if err != nil {
			t.Fatal(err)
		}
		body, _ := io.ReadAll(response.Body)
		response.Body.Close()
		if response.StatusCode != http.StatusOK || !strings.Contains(string(body), "管理员登录") {
			t.Fatalf("unauthenticated HTTPS admin returned %s without the admin login form", response.Status)
		}
		form := url.Values{"username": {adminUsername}, "password": {"wrong password"}}
		request, _ := http.NewRequest(http.MethodPost, baseURL+"/admin/login", strings.NewReader(form.Encode()))
		request.Header.Set("Content-Type", "application/x-www-form-urlencoded")
		request.Header.Set("Origin", baseURL)
		response, err = client.Do(request)
		if err != nil {
			t.Fatal(err)
		}
		response.Body.Close()
		if response.StatusCode != http.StatusUnauthorized {
			t.Fatalf("admin sign-in with a wrong password: %s", response.Status)
		}
		form.Set("password", initialAdminPassword)
		request, _ = http.NewRequest(http.MethodPost, baseURL+"/admin/login", strings.NewReader(form.Encode()))
		request.Header.Set("Content-Type", "application/x-www-form-urlencoded")
		request.Header.Set("Origin", baseURL)
		noRedirect := *client
		noRedirect.CheckRedirect = func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }
		response, err = noRedirect.Do(request)
		if err != nil {
			t.Fatal(err)
		}
		response.Body.Close()
		cookies := response.Cookies()
		if response.StatusCode != http.StatusSeeOther || len(cookies) != 1 || !cookies[0].Secure ||
			!cookies[0].HttpOnly || cookies[0].SameSite != http.SameSiteStrictMode {
			t.Fatalf("admin sign-in over HTTPS: %s, cookies %+v", response.Status, cookies)
		}
		signedIn, _ := http.NewRequest(http.MethodGet, baseURL+"/", nil)
		signedIn.AddCookie(cookies[0])
		response, err = client.Do(signedIn)
		if err != nil {
			t.Fatal(err)
		}
		body, _ = io.ReadAll(response.Body)
		response.Body.Close()
		if !strings.Contains(string(body), `action="/admin/logout"`) {
			t.Fatal("the admin's HTTPS session does not open the console")
		}
	})
	t.Run("WSS tells a registration with the access key to sign in", func(t *testing.T) {
		rejected := dialWebSocketPeer(t, baseURL, client)
		send(t, rejected, map[string]any{
			"type": typeRegisterController, "installationId": "controller-1", "name": "MacBook", "accessKey": accessKey,
		})
		expectUpgradeRequired(t, rejected, signInRequiredReason)
	})
	t.Run("WSS registers a signed-in device", func(t *testing.T) {
		controller := dialWebSocketPeer(t, baseURL, client)
		registerPeer(t, controller, typeRegisterController, "controller-1", "MacBook")
		expectDeviceList(t, controller, device{Role: roleController, InstallationID: "controller-1", Name: "MacBook", Online: true})
	})
}

func TestSignalingWithoutTLSFilesServesHTTP(t *testing.T) {
	t.Setenv("TLS_CERT_FILE", "")
	t.Setenv("TLS_KEY_FILE", "")
	t.Setenv("TLS_TRUST_ROOTS_FILE", "")
	address := startGoService(t)
	client := &http.Client{Timeout: 5 * time.Second}
	if state := assertAdminOK(t, client, "http://"+address); state != nil {
		t.Fatal("admin request unexpectedly used TLS")
	}
}

func TestSignalingReloadsTLSCertificateWithoutDisconnectingWebSockets(t *testing.T) {
	firstCert, firstKey := selfSignedKeyPair(t, 1)
	secondCert, secondKey := selfSignedKeyPair(t, 2)
	certPath, keyPath := configureTLSFiles(t, firstCert, firstKey)
	address := startGoService(t)
	client := trustedHTTPClient(t, tls.NewLRUClientSessionCache(1), firstCert, secondCert)
	assertServedCert(t, client, address, 1)

	controller := dialWebSocketPeer(t, "https://"+address, client)
	host := dialWebSocketPeer(t, "https://"+address, client)
	controllerDevice := device{Role: roleController, InstallationID: "controller-1", Name: "MacBook", Online: true}
	hostDevice := device{Role: roleHost, InstallationID: "host-1", Name: "Mac mini", Online: true}
	registerPeer(t, controller, typeRegisterController, controllerDevice.InstallationID, controllerDevice.Name)
	expectDeviceList(t, controller, controllerDevice)
	registerPeer(t, host, typeRegisterHost, hostDevice.InstallationID, hostDevice.Name)
	expectDeviceList(t, controller, controllerDevice, hostDevice)
	id := startSession(t, host, controller)

	replaceTLSFile(t, certPath, secondCert)
	replaceTLSFile(t, keyPath, secondKey)
	assertServedCert(t, client, address, 2)

	offer := sessionDescription{
		envelope: envelope{Type: typeOffer}, SessionID: id, SDP: "host offer",
	}
	send(t, host, offer)
	expect(t, controller, offer)
}

func TestSignalingLogsFailedTLSRenewalAndKeepsLastCertificate(t *testing.T) {
	firstCert, firstKey := selfSignedKeyPair(t, 1)
	secondCert, secondKey := selfSignedKeyPair(t, 2)
	certPath, keyPath := configureTLSFiles(t, firstCert, firstKey)
	logFile := captureServiceLogs(t)
	address := startGoService(t)
	client := trustedHTTPClient(t, nil, firstCert, secondCert)

	replaceTLSFile(t, certPath, secondCert)
	assertServedCert(t, client, address, 1)
	assertServiceLog(t, logFile, "TLS certificate reload failed", "private key does not match public key")

	replaceTLSFile(t, keyPath, secondKey)
	assertServedCert(t, client, address, 2)
}

func TestSignalingRejectsTLSRenewalOutsideLeafValidityPeriod(t *testing.T) {
	root := issueTestCertificate(t, 10, true, nil)
	first := issueTestCertificate(t, 1, false, &root)
	certPath, keyPath := configureTLSFiles(t, first.pem, first.keyPEM(t))
	logFile := captureServiceLogs(t)
	address := startGoService(t)
	client := trustedHTTPClient(t, nil, root.pem)
	assertServedCert(t, client, address, 1)

	for index, period := range invalidLeafValidityPeriods() {
		t.Run(period.reason, func(t *testing.T) {
			candidate := issueTestCertificateWithValidity(t, int64(index)+2, false, &root, period.notBefore, period.notAfter)
			replaceTLSFile(t, certPath, candidate.pem)
			replaceTLSFile(t, keyPath, candidate.keyPEM(t))
			assertServedCert(t, client, address, 1)
			assertServiceLog(t, logFile, "TLS certificate reload failed", certPath, "leaf certificate is "+period.reason,
				"NotBefore "+period.notBefore.Format(time.RFC3339), "NotAfter "+period.notAfter.Format(time.RFC3339))
		})
	}

	renewed := issueTestCertificate(t, 4, false, &root)
	replaceTLSFile(t, certPath, renewed.pem)
	replaceTLSFile(t, keyPath, renewed.keyPEM(t))
	assertServedCert(t, client, address, 4)
}

type testLeafValidityPeriod struct {
	reason              string
	notBefore, notAfter time.Time
}

func invalidLeafValidityPeriods() []testLeafValidityPeriod {
	now := time.Now().UTC().Truncate(time.Second)
	return []testLeafValidityPeriod{
		{"expired", now.Add(-3 * time.Hour), now.Add(-2 * time.Hour)},
		{"not yet valid", now.Add(2 * time.Hour), now.Add(3 * time.Hour)},
	}
}

func captureServiceLogs(t *testing.T) *os.File {
	t.Helper()
	logFile, err := os.Create(filepath.Join(t.TempDir(), "service.log"))
	if err != nil {
		t.Fatal(err)
	}
	previousOutput := log.Writer()
	log.SetOutput(logFile)
	t.Cleanup(func() {
		log.SetOutput(previousOutput)
		logFile.Close()
	})
	return logFile
}

func assertServiceLog(t *testing.T, logFile *os.File, diagnostics ...string) {
	t.Helper()
	logs, err := os.ReadFile(logFile.Name())
	if err != nil {
		t.Fatal(err)
	}
	assertDiagnostics(t, logs, diagnostics...)
}

func TestSignalingRejectsInvalidTLSFilesAtStartup(t *testing.T) {
	cert, key := selfSignedKeyPair(t, 1)
	binary := buildGoService(t)
	t.Setenv("MAC_DESKTOP_DATA_DIR", "")
	t.Setenv("TURN_URLS", "")
	t.Setenv("TURN_SHARED_SECRET", "")

	t.Run("missing path", func(t *testing.T) {
		configureTLSFiles(t, cert, key)
		t.Setenv("TLS_KEY_FILE", "")
		assertStartupFailure(t, binary, "TLS_CERT_FILE and TLS_KEY_FILE must be configured together")
	})
	for _, setting := range []string{"TLS_CERT_FILE", "TLS_KEY_FILE"} {
		t.Run("missing file/"+setting, func(t *testing.T) {
			configureTLSFiles(t, cert, key)
			path := os.Getenv(setting)
			if err := os.Remove(path); err != nil {
				t.Fatal(err)
			}
			assertStartupFailure(t, binary, path, "no such file or directory")
		})
	}
	t.Run("malformed certificate", func(t *testing.T) {
		certPath, _ := configureTLSFiles(t, []byte("not a certificate"), key)
		assertStartupFailure(t, binary, certPath, "PEM")
	})
	t.Run("malformed intermediate DER", func(t *testing.T) {
		badIntermediate := pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: []byte{1, 2, 3}})
		certPath, _ := configureTLSFiles(t, slices.Concat(cert, badIntermediate), key)
		assertStartupFailure(t, binary, certPath, "chain certificate 2")
	})
	t.Run("truncated intermediate PEM", func(t *testing.T) {
		certPath, _ := configureTLSFiles(t, append(cert, "-----BEGIN CERTIFICATE-----\nMIIC\n"...), key)
		assertStartupFailure(t, binary, certPath, "chain certificate 2", "PEM")
	})
	t.Run("invalid leaf signature", func(t *testing.T) {
		root := issueTestCertificate(t, 10, true, nil)
		intermediate := issueTestCertificate(t, 20, true, &root)
		leaf := issueTestCertificate(t, 1, false, &intermediate)
		chain := slices.Concat(leaf.withCorruptSignature(t), intermediate.pem)
		certPath, _ := configureTLSFiles(t, chain, leaf.keyPEM(t))
		assertStartupFailure(t, binary, certPath, "chain certificate 1", "signature")
	})
	t.Run("invalid self-signature", func(t *testing.T) {
		leaf := issueTestCertificate(t, 1, false, nil)
		certPath, _ := configureTLSFiles(t, leaf.withCorruptSignature(t), leaf.keyPEM(t))
		assertStartupFailure(t, binary, certPath, "chain certificate 1", "self-signature")
	})
	root := issueTestCertificate(t, 10, true, nil)
	t.Run("trust roots without TLS files", func(t *testing.T) {
		configureTLSTrustRoots(t, root.pem)
		t.Setenv("TLS_CERT_FILE", "")
		t.Setenv("TLS_KEY_FILE", "")
		assertStartupFailure(t, binary, "TLS_TRUST_ROOTS_FILE requires TLS_CERT_FILE and TLS_KEY_FILE")
	})
	t.Run("unusable trust roots file", func(t *testing.T) {
		configureTLSFiles(t, cert, key)
		path := configureTLSTrustRoots(t, []byte("not a certificate"))
		assertStartupFailure(t, binary, "TLS_TRUST_ROOTS_FILE", path, "no valid PEM certificates")
	})
	t.Run("missing intermediate", func(t *testing.T) {
		intermediate := issueTestCertificate(t, 20, true, &root)
		leaf := issueTestCertificate(t, 1, false, &intermediate)
		certPath, _ := configureTLSFiles(t, leaf.pem, leaf.keyPEM(t))
		configureTLSTrustRoots(t, root.pem)
		assertStartupFailure(t, binary, certPath, "TLS_TRUST_ROOTS_FILE", "missing or unrelated intermediate")
	})
	t.Run("unrelated issuer", func(t *testing.T) {
		intermediate := issueTestCertificate(t, 20, true, &root)
		leaf := issueTestCertificate(t, 1, false, &intermediate)
		certPath, _ := configureTLSFiles(t, slices.Concat(leaf.pem, root.pem), leaf.keyPEM(t))
		configureTLSTrustRoots(t, root.pem)
		assertStartupFailure(t, binary, certPath, "chain certificate 1", "issuer does not match subject of certificate 2")
	})
	for _, period := range invalidLeafValidityPeriods() {
		t.Run(period.reason, func(t *testing.T) {
			leaf := issueTestCertificateWithValidity(t, 1, false, &root, period.notBefore, period.notAfter)
			certPath, _ := configureTLSFiles(t, leaf.pem, leaf.keyPEM(t))
			assertStartupFailure(t, binary, certPath, "leaf certificate is "+period.reason,
				"NotBefore "+period.notBefore.Format(time.RFC3339), "NotAfter "+period.notAfter.Format(time.RFC3339))
		})
	}
}

func buildGoService(t *testing.T) string {
	t.Helper()
	binary := filepath.Join(t.TempDir(), "signaling")
	build := exec.CommandContext(t.Context(), "go", "build", "-o", binary, ".")
	if output, err := build.CombinedOutput(); err != nil {
		t.Fatalf("build Go service: %v\n%s", err, output)
	}
	return binary
}

func assertStartupFailure(t *testing.T, binary string, diagnostics ...string) {
	t.Helper()
	ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
	defer cancel()
	command := exec.CommandContext(ctx, binary, "-listen", "127.0.0.1:0")
	output, err := command.CombinedOutput()
	var exitErr *exec.ExitError
	if !errors.As(err, &exitErr) || exitErr.ExitCode() != 1 {
		t.Fatalf("startup error = %v; want exit status 1\n%s", err, output)
	}
	assertDiagnostics(t, output, diagnostics...)
}

func assertDiagnostics(t *testing.T, output []byte, diagnostics ...string) {
	t.Helper()
	for _, diagnostic := range diagnostics {
		if !bytes.Contains(output, []byte(diagnostic)) {
			t.Errorf("service output %q does not contain %q", output, diagnostic)
		}
	}
}

func TestSignalingRejectsCorruptTLSChain(t *testing.T) {
	root := issueTestCertificate(t, 10, true, nil)
	intermediate := issueTestCertificate(t, 20, true, &root)
	first := issueTestCertificate(t, 1, false, &intermediate)
	second := issueTestCertificate(t, 2, false, &intermediate)
	firstChain := slices.Concat(first.pem, intermediate.pem)
	secondChain := bytes.ReplaceAll(slices.Concat(second.pem, []byte("\n \t\n"), intermediate.pem, root.pem), []byte("\n"), []byte("\r\n"))
	truncated, _, _ := bytes.Cut(intermediate.pem, []byte("-----END CERTIFICATE-----"))
	badDER := pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: []byte{1, 2, 3}})

	cases := []struct {
		name        string
		replacement []byte
		certificate int
		diagnostic  string
	}{
		{"truncated PEM", slices.Concat(second.pem, truncated), 2, "malformed PEM block"},
		{"truncated PEM before valid PEM", slices.Concat(second.pem, truncated, intermediate.pem), 2, "malformed PEM block"},
		{"malformed DER", slices.Concat(second.pem, badDER), 2, "x509:"},
		{"invalid leaf signature", slices.Concat(second.withCorruptSignature(t), intermediate.pem), 1, "signature"},
		{"invalid intermediate signature", slices.Concat(second.pem, intermediate.withCorruptSignature(t), root.pem), 2, "signature"},
		{"incorrectly ordered issuers", slices.Concat(second.pem, root.pem, intermediate.pem), 1, "issuer does not match"},
	}
	for _, test := range cases {
		t.Run(test.name, func(t *testing.T) {
			certPath, keyPath := configureTLSFiles(t, firstChain, first.keyPEM(t))
			logFile := captureServiceLogs(t)
			address := startGoService(t)
			client := trustedHTTPClient(t, nil, root.pem)
			assertServedCert(t, client, address, 1)

			replaceTLSFile(t, certPath, test.replacement)
			replaceTLSFile(t, keyPath, second.keyPEM(t))
			assertServedCert(t, client, address, 1)
			assertServiceLog(t, logFile, "TLS certificate reload failed", certPath, fmt.Sprintf("chain certificate %d", test.certificate), test.diagnostic)

			replaceTLSFile(t, certPath, secondChain)
			assertServedCert(t, client, address, 2)
		})
	}
}

func TestSignalingKeepsTLSChainWhenRenewalLacksTrustedIssuer(t *testing.T) {
	root := issueTestCertificate(t, 10, true, nil)
	upperIntermediate := issueTestCertificate(t, 20, true, &root)
	intermediate := issueTestCertificate(t, 21, true, &upperIntermediate)
	first := issueTestCertificate(t, 1, false, &intermediate)
	second := issueTestCertificate(t, 2, false, &intermediate)
	otherRoot := issueTestCertificate(t, 30, true, nil)
	otherLeaf := issueTestCertificate(t, 3, false, &otherRoot)
	certPath, keyPath := configureTLSFiles(t, slices.Concat(first.pem, intermediate.pem, upperIntermediate.pem), first.keyPEM(t))
	configureTLSTrustRoots(t, root.pem)
	address := startGoService(t)
	client := trustedHTTPClient(t, nil, root.pem)
	assertServedCert(t, client, address, 1)

	cases := []struct {
		name       string
		chain      []byte
		leaf       testCertificate
		diagnostic string
	}{
		{"leaf only", second.pem, second, `chain certificate 1 (issuer "CN=21") cannot reach a trusted root`},
		{"missing upper intermediate", slices.Concat(second.pem, intermediate.pem), second, `chain certificate 2 (issuer "CN=20") cannot reach a trusted root`},
		{"unrelated issuer", slices.Concat(second.pem, root.pem), second, "issuer does not match subject of certificate 2"},
		{"untrusted root in chain", slices.Concat(otherLeaf.pem, otherRoot.pem), otherLeaf, `chain certificate 2 (issuer "CN=30") cannot reach a trusted root`},
	}
	for _, test := range cases {
		t.Run(test.name, func(t *testing.T) {
			logFile := captureServiceLogs(t)
			replaceTLSFile(t, certPath, test.chain)
			replaceTLSFile(t, keyPath, test.leaf.keyPEM(t))
			assertServedCert(t, client, address, 1)
			assertServiceLog(t, logFile, "TLS certificate reload failed", certPath, test.diagnostic)
		})
	}

	replaceTLSFile(t, certPath, slices.Concat(second.pem, intermediate.pem, upperIntermediate.pem, root.pem))
	replaceTLSFile(t, keyPath, second.keyPEM(t))
	assertServedCert(t, client, address, 2)
}

func TestSignalingServesLeafSignedDirectlyByTrustedRoot(t *testing.T) {
	root := issueTestCertificate(t, 10, true, nil)
	leaf := issueTestCertificate(t, 1, false, &root)
	configureTLSFiles(t, leaf.pem, leaf.keyPEM(t))
	configureTLSTrustRoots(t, root.pem)
	address := startGoService(t)
	assertServedCert(t, trustedHTTPClient(t, nil, root.pem), address, 1)
}

func configureTLSTrustRoots(t *testing.T, roots []byte) string {
	t.Helper()
	path := filepath.Join(t.TempDir(), "roots.pem")
	if err := os.WriteFile(path, roots, 0600); err != nil {
		t.Fatal(err)
	}
	t.Setenv("TLS_TRUST_ROOTS_FILE", path)
	return path
}

func assertServedCert(t *testing.T, client *http.Client, address string, serial int64) {
	t.Helper()
	state := assertAdminOK(t, client, "https://"+address)
	if state == nil || len(state.PeerCertificates) == 0 {
		t.Fatal("expected a TLS peer certificate")
	}
	if got := state.PeerCertificates[0].SerialNumber; got.Cmp(big.NewInt(serial)) != 0 {
		t.Fatalf("certificate serial = %s; want %d", got, serial)
	}
}

func replaceTLSFile(t *testing.T, path string, data []byte) {
	t.Helper()
	replacement := path + ".next"
	if err := os.WriteFile(replacement, data, 0600); err != nil {
		t.Fatal(err)
	}
	if err := os.Rename(replacement, path); err != nil {
		t.Fatal(err)
	}
}

func startGoService(t *testing.T) string {
	t.Helper()
	t.Setenv("MAC_DESKTOP_DATA_DIR", "")
	server, err := newSignalingServer(turnConfig{})
	if err != nil {
		t.Fatal(err)
	}
	// The admin sign-in hashes the password. At the default cost that takes seconds under -race on a
	// loaded machine, longer than the test clients' timeout.
	server.accounts.passwordCost = bcrypt.MinCost
	server.signaling.accounts = testDeviceAccounts{next: server.accounts}
	listener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	stopped := make(chan error, 1)
	go func() { stopped <- serveSignaling(server, listener) }()
	t.Cleanup(func() {
		server.Close()
		listener.Close()
		select {
		case err := <-stopped:
			if !errors.Is(err, http.ErrServerClosed) {
				t.Errorf("serve: %v", err)
			}
		case <-time.After(5 * time.Second):
			t.Error("Go service did not stop")
		}
	})
	return listener.Addr().String()
}

func assertAdminOK(t *testing.T, client *http.Client, baseURL string) *tls.ConnectionState {
	t.Helper()
	request, err := http.NewRequestWithContext(t.Context(), http.MethodGet, baseURL+"/", nil)
	if err != nil {
		t.Fatal(err)
	}
	response, err := client.Do(request)
	if err != nil {
		t.Fatal(err)
	}
	defer response.Body.Close()
	if response.StatusCode != http.StatusOK {
		t.Fatalf("admin status = %d; want 200", response.StatusCode)
	}
	return response.TLS
}

func trustedHTTPClient(t *testing.T, cache tls.ClientSessionCache, certificates ...[]byte) *http.Client {
	t.Helper()
	roots := x509.NewCertPool()
	for _, cert := range certificates {
		if !roots.AppendCertsFromPEM(cert) {
			t.Fatal("could not trust test certificate")
		}
	}
	transport := &http.Transport{
		TLSClientConfig:   &tls.Config{RootCAs: roots, ClientSessionCache: cache},
		DisableKeepAlives: true,
	}
	t.Cleanup(transport.CloseIdleConnections)
	return &http.Client{Transport: transport, Timeout: 5 * time.Second}
}

func configureTLSFiles(t *testing.T, cert, key []byte) (certPath, keyPath string) {
	t.Helper()
	dir := t.TempDir()
	certPath = filepath.Join(dir, "cert.pem")
	keyPath = filepath.Join(dir, "key.pem")
	for path, data := range map[string][]byte{certPath: cert, keyPath: key} {
		if err := os.WriteFile(path, data, 0600); err != nil {
			t.Fatal(err)
		}
	}
	t.Setenv("TLS_CERT_FILE", certPath)
	t.Setenv("TLS_KEY_FILE", keyPath)
	t.Setenv("TLS_TRUST_ROOTS_FILE", "")
	return certPath, keyPath
}

func selfSignedKeyPair(t *testing.T, serial int64) (cert, key []byte) {
	t.Helper()
	leaf := issueTestCertificate(t, serial, false, nil)
	return leaf.pem, leaf.keyPEM(t)
}

type testCertificate struct {
	template   *x509.Certificate
	privateKey *ecdsa.PrivateKey
	pem        []byte
}

func issueTestCertificate(t *testing.T, serial int64, isCA bool, issuer *testCertificate) testCertificate {
	t.Helper()
	now := time.Now()
	return issueTestCertificateWithValidity(t, serial, isCA, issuer, now.Add(-time.Hour), now.Add(time.Hour))
}

func issueTestCertificateWithValidity(t *testing.T, serial int64, isCA bool, issuer *testCertificate, notBefore, notAfter time.Time) testCertificate {
	t.Helper()
	privateKey, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	serialNumber := big.NewInt(serial)
	template := &x509.Certificate{
		SerialNumber:          serialNumber,
		Subject:               pkix.Name{CommonName: serialNumber.String()},
		NotBefore:             notBefore,
		NotAfter:              notAfter,
		BasicConstraintsValid: true,
		IsCA:                  isCA,
	}
	if isCA {
		template.KeyUsage = x509.KeyUsageCertSign
	} else {
		template.IPAddresses = []net.IP{net.IPv4(127, 0, 0, 1)}
	}
	if issuer == nil {
		issuer = &testCertificate{template: template, privateKey: privateKey}
	}
	der, err := x509.CreateCertificate(rand.Reader, template, issuer.template, &privateKey.PublicKey, issuer.privateKey)
	if err != nil {
		t.Fatal(err)
	}
	return testCertificate{
		template: template, privateKey: privateKey,
		pem: pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: der}),
	}
}

func (cert testCertificate) keyPEM(t *testing.T) []byte {
	t.Helper()
	privateDER, err := x509.MarshalECPrivateKey(cert.privateKey)
	if err != nil {
		t.Fatal(err)
	}
	return pem.EncodeToMemory(&pem.Block{Type: "EC PRIVATE KEY", Bytes: privateDER})
}

func (cert testCertificate) withCorruptSignature(t *testing.T) []byte {
	t.Helper()
	block, _ := pem.Decode(cert.pem)
	// The signature is the final DER field. Leave the certificate body and key intact.
	block.Bytes[len(block.Bytes)-1] ^= 1
	return pem.EncodeToMemory(block)
}

func TestTheConsoleSeesTheExpiryOfTheCertificateBeingServed(t *testing.T) {
	now := time.Now()
	first := issueTestCertificateWithValidity(t, 1, false, nil, now.Add(-time.Hour), now.Add(10*24*time.Hour))
	second := issueTestCertificateWithValidity(t, 2, false, nil, now.Add(-time.Hour), now.Add(90*24*time.Hour))
	certPath, keyPath := configureTLSFiles(t, first.pem, first.keyPEM(t))
	config, expiry, err := loadTLSConfig()
	if err != nil {
		t.Fatal(err)
	}
	if want := first.template.NotAfter.Truncate(time.Second); !expiry().Equal(want) {
		t.Fatalf("expiry = %v; want %v", expiry(), want)
	}
	// A renewal counts once a handshake has loaded it.
	replaceTLSFile(t, certPath, second.pem)
	replaceTLSFile(t, keyPath, second.keyPEM(t))
	if _, err := config.GetCertificate(&tls.ClientHelloInfo{}); err != nil {
		t.Fatal(err)
	}
	if want := second.template.NotAfter.Truncate(time.Second); !expiry().Equal(want) {
		t.Fatalf("expiry after renewal = %v; want %v", expiry(), want)
	}
}
