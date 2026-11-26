package main

import (
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"encoding/pem"
	"errors"
	"log"
	"math/big"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/coder/websocket"
)

func TestSignalingServesHTTPSAndWSS(t *testing.T) {
	const accessKey = "configured-test-key"
	t.Setenv("MAC_DESKTOP_ACCESS_KEY", accessKey)
	cert, key := selfSignedKeyPair(t, 1)
	configureTLSFiles(t, cert, key)
	address := startGoService(t)
	client := trustedHTTPClient(t, cert)

	assertAdminOK(t, client, "https://"+address)
	rejected := dialSecurePeer(t, address, client)
	registerPeer(t, rejected, typeRegisterController, "rejected", "Unknown")
	ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
	defer cancel()
	_, _, err := rejected.Read(ctx)
	if got := websocket.CloseStatus(err); got != 4003 {
		t.Fatalf("registration without an access key over WSS: close status = %d; want 4003 (%v)", got, err)
	}

	controller := dialSecurePeer(t, address, client)
	send(t, controller, registration{
		envelope: envelope{Type: typeRegisterController}, InstallationID: "controller-1", Name: "MacBook", AccessKey: accessKey,
	})
	expectDeviceList(t, controller, device{Role: roleController, InstallationID: "controller-1", Name: "MacBook", Online: true})
}

func TestSignalingWithoutTLSFilesServesHTTP(t *testing.T) {
	t.Setenv("TLS_CERT_FILE", "")
	t.Setenv("TLS_KEY_FILE", "")
	address := startGoService(t)
	client := &http.Client{Timeout: 5 * time.Second}
	if state := assertAdminOK(t, client, "http://"+address); state != nil {
		t.Fatal("admin request unexpectedly used TLS")
	}
}

func TestSignalingReloadsTLSCertificateWithoutDisconnectingWebSockets(t *testing.T) {
	t.Setenv("MAC_DESKTOP_ACCESS_KEY", "")
	firstCert, firstKey := selfSignedKeyPair(t, 1)
	secondCert, secondKey := selfSignedKeyPair(t, 2)
	certPath, keyPath := configureTLSFiles(t, firstCert, firstKey)
	address := startGoService(t)
	client := trustedHTTPClient(t, firstCert, secondCert)
	client.Transport.(*http.Transport).TLSClientConfig.ClientSessionCache = tls.NewLRUClientSessionCache(1)
	assertServedCert(t, client, address, 1)

	controller := dialSecurePeer(t, address, client)
	host := dialSecurePeer(t, address, client)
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
	address := startGoService(t)
	client := trustedHTTPClient(t, firstCert, secondCert)

	replaceTLSFile(t, certPath, secondCert)
	assertServedCert(t, client, address, 1)
	logs, err := os.ReadFile(logFile.Name())
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(string(logs), "TLS certificate reload failed") ||
		!strings.Contains(string(logs), "private key does not match public key") {
		t.Errorf("expected renewal failure and its cause in service logs, got %q", logs)
	}

	replaceTLSFile(t, keyPath, secondKey)
	assertServedCert(t, client, address, 2)
}

func TestSignalingRejectsInvalidTLSFilesAtStartup(t *testing.T) {
	cert, key := selfSignedKeyPair(t, 1)
	t.Run("missing path", func(t *testing.T) {
		configureTLSFiles(t, cert, key)
		t.Setenv("TLS_KEY_FILE", "")
		_, err := newSignalingServer(turnConfig{})
		if err == nil || !strings.Contains(err.Error(), "TLS_CERT_FILE and TLS_KEY_FILE") {
			t.Fatalf("startup error = %v; want guidance to configure both paths", err)
		}
	})
	t.Run("missing file", func(t *testing.T) {
		_, keyPath := configureTLSFiles(t, cert, key)
		if err := os.Remove(keyPath); err != nil {
			t.Fatal(err)
		}
		_, err := newSignalingServer(turnConfig{})
		if !errors.Is(err, os.ErrNotExist) || !strings.Contains(err.Error(), keyPath) {
			t.Fatalf("startup error = %v; want missing private key at %s", err, keyPath)
		}
	})
	t.Run("malformed certificate", func(t *testing.T) {
		certPath, _ := configureTLSFiles(t, []byte("not a certificate"), key)
		_, err := newSignalingServer(turnConfig{})
		if err == nil || !strings.Contains(err.Error(), certPath) || !strings.Contains(err.Error(), "PEM") {
			t.Fatalf("startup error = %v; want invalid PEM at %s", err, certPath)
		}
	})
}

func TestSignalingRejectsCorruptTLSChain(t *testing.T) {
	firstCert, firstKey := selfSignedKeyPair(t, 1)
	secondCert, secondKey := selfSignedKeyPair(t, 2)
	badIntermediate := pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: []byte{1, 2, 3}})
	corruptChain := append(secondCert, badIntermediate...)

	t.Run("startup", func(t *testing.T) {
		certPath, _ := configureTLSFiles(t, corruptChain, secondKey)
		_, err := newSignalingServer(turnConfig{})
		if err == nil || !strings.Contains(err.Error(), certPath) || !strings.Contains(err.Error(), "chain certificate 2") {
			t.Fatalf("startup error = %v; want invalid second certificate at %s", err, certPath)
		}
	})
	t.Run("renewal", func(t *testing.T) {
		certPath, keyPath := configureTLSFiles(t, firstCert, firstKey)
		address := startGoService(t)
		client := trustedHTTPClient(t, firstCert, secondCert)
		replaceTLSFile(t, certPath, corruptChain)
		replaceTLSFile(t, keyPath, secondKey)
		assertServedCert(t, client, address, 1)
	})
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
	server, err := newSignalingServer(turnConfig{})
	if err != nil {
		t.Fatal(err)
	}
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

func assertAdminOK(t *testing.T, client *http.Client, address string) *tls.ConnectionState {
	t.Helper()
	response, err := client.Get(address + "/")
	if err != nil {
		t.Fatal(err)
	}
	defer response.Body.Close()
	if response.StatusCode != http.StatusOK {
		t.Fatalf("admin status = %d; want 200", response.StatusCode)
	}
	return response.TLS
}

func dialSecurePeer(t *testing.T, address string, client *http.Client) *websocket.Conn {
	t.Helper()
	connection, _, err := websocket.Dial(t.Context(), "wss://"+address+"/ws", &websocket.DialOptions{HTTPClient: client})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { connection.CloseNow() })
	return connection
}

func trustedHTTPClient(t *testing.T, certificates ...[]byte) *http.Client {
	t.Helper()
	roots := x509.NewCertPool()
	for _, cert := range certificates {
		if !roots.AppendCertsFromPEM(cert) {
			t.Fatal("could not trust test certificate")
		}
	}
	transport := &http.Transport{TLSClientConfig: &tls.Config{RootCAs: roots}, DisableKeepAlives: true}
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
	return certPath, keyPath
}

func selfSignedKeyPair(t *testing.T, serial int64) (cert, key []byte) {
	t.Helper()
	privateKey, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	now := time.Now()
	template := &x509.Certificate{
		SerialNumber: big.NewInt(serial),
		NotBefore:    now.Add(-time.Hour),
		NotAfter:     now.Add(time.Hour),
		IPAddresses:  []net.IP{net.IPv4(127, 0, 0, 1)},
	}
	der, err := x509.CreateCertificate(rand.Reader, template, template, &privateKey.PublicKey, privateKey)
	if err != nil {
		t.Fatal(err)
	}
	privateDER, err := x509.MarshalECPrivateKey(privateKey)
	if err != nil {
		t.Fatal(err)
	}
	return pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: der}),
		pem.EncodeToMemory(&pem.Block{Type: "EC PRIVATE KEY", Bytes: privateDER})
}
