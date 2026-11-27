package main

import (
	"context"
	"fmt"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/coder/websocket"
)

func configureTestRegistry(t *testing.T) string {
	t.Helper()
	dir := t.TempDir()
	t.Setenv("MAC_DESKTOP_DATA_DIR", dir)
	t.Setenv("MAC_DESKTOP_ACCESS_KEY", "")
	t.Setenv("TLS_CERT_FILE", "")
	t.Setenv("TLS_KEY_FILE", "")
	t.Setenv("TLS_TRUST_ROOTS_FILE", "")
	return dir
}

func startRegistryTestServer(t *testing.T) *httptest.Server {
	t.Helper()
	server, err := newSignalingServer(turnConfig{})
	if err != nil {
		t.Fatal(err)
	}
	var requests sync.WaitGroup
	testServer := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		requests.Add(1)
		defer requests.Done()
		server.Handler.ServeHTTP(w, r)
	}))
	t.Cleanup(func() {
		testServer.Close()
		requests.Wait() // httptest does not wait for hijacked WebSockets.
	})
	return testServer
}

func TestSignalingRestoresRegistrationsButNotSessions(t *testing.T) {
	configureTestRegistry(t)
	initial := startRegistryTestServer(t)
	host := dialPeer(t, initial)
	controller := dialPeer(t, initial)
	hostDevice := device{Role: roleHost, InstallationID: "host-1", Name: "Mac mini", Online: true}
	controllerDevice := device{Role: roleController, InstallationID: "controller-1", Name: "MacBook", Online: true}
	registerPeer(t, controller, typeRegisterController, controllerDevice.InstallationID, controllerDevice.Name)
	expectDeviceList(t, controller, controllerDevice)
	registerPeer(t, host, typeRegisterHost, hostDevice.InstallationID, hostDevice.Name)
	expectDeviceList(t, controller, controllerDevice, hostDevice)
	oldSession := startSession(t, host, controller)

	// Load a fresh instance before either old connection can record a disconnect.
	restarted := startRegistryTestServer(t)
	observer := dialPeer(t, restarted)
	observerDevice := device{Role: roleController, InstallationID: "observer", Name: "Observer", Online: true}
	registerPeer(t, observer, typeRegisterController, observerDevice.InstallationID, observerDevice.Name)
	hostDevice.Online = false
	controllerDevice.Online = false
	expectDeviceList(t, observer, controllerDevice, observerDevice, hostDevice)
	requestSession(t, observer)
	expect(t, observer, sessionRejected{envelope: envelope{Type: typeSessionRejected}, Reason: reasonHostDisconnected})

	host = dialPeer(t, restarted)
	hostDevice.Online = true
	hostDevice.Name = "Renamed Mac mini"
	registerPeer(t, host, typeRegisterHost, hostDevice.InstallationID, hostDevice.Name)
	expectDeviceList(t, observer, controllerDevice, observerDevice, hostDevice)
	if newSession := startSession(t, host, observer); newSession == oldSession {
		t.Fatal("a session from before restart was reused")
	}
}

func TestSignalingPreservesOfflineRetentionAcrossRestart(t *testing.T) {
	configureTestRegistry(t)
	initial := startRegistryTestServer(t)
	controllerDevice := device{Role: roleController, InstallationID: "controller-1", Name: "MacBook", Online: true}
	controller := dialPeer(t, initial)
	registerPeer(t, controller, typeRegisterController, controllerDevice.InstallationID, controllerDevice.Name)
	devices := []device{controllerDevice}
	expectDeviceList(t, controller, devices...)
	// These hosts stay online longer than the others. Their registration time
	// must not make them older than hosts that already disconnected.
	for i := 65; i <= 66; i++ {
		host := dialPeer(t, initial)
		id := fmt.Sprintf("host-%02d", i)
		registerPeer(t, host, typeRegisterHost, id, id)
		devices = append(devices, device{Role: roleHost, InstallationID: id, Name: id, Online: true})
		expectDeviceList(t, controller, devices...)
	}
	for i := range 65 {
		host := dialPeer(t, initial)
		id := fmt.Sprintf("host-%02d", i)
		registerPeer(t, host, typeRegisterHost, id, id)
		insertAt := len(devices) - 2
		devices = slices.Insert(devices, insertAt, device{Role: roleHost, InstallationID: id, Name: id, Online: true})
		expectDeviceList(t, controller, devices...)
		if err := host.Close(websocket.StatusNormalClosure, ""); err != nil {
			t.Fatal(err)
		}
		devices[insertAt].Online = false
		if i == 64 {
			devices = slices.Delete(devices, 1, 2)
		}
		expectDeviceList(t, controller, devices...)
	}

	restarted := startRegistryTestServer(t)
	controller = dialPeer(t, restarted)
	registerPeer(t, controller, typeRegisterController, controllerDevice.InstallationID, controllerDevice.Name)
	for i := 1; i < len(devices); i++ {
		devices[i].Online = false
	}
	expectDeviceList(t, controller, devices...)

	host := dialPeer(t, restarted)
	registerPeer(t, host, typeRegisterHost, "host-66", "host-66")
	devices[len(devices)-1].Online = true
	expectDeviceList(t, controller, devices...)
	if err := host.Close(websocket.StatusNormalClosure, ""); err != nil {
		t.Fatal(err)
	}
	devices[len(devices)-1].Online = false
	devices = slices.Delete(devices, 1, 3)
	expectDeviceList(t, controller, devices...)
}

func TestSignalingRejectsCorruptRegistryAtStartup(t *testing.T) {
	const valid = `{"role":"host","installationId":"host-1","name":"Mac mini","lastSeen":"2026-01-01T00:00:00Z"}`
	for _, test := range []struct {
		name string
		data string
		want string
	}{
		{name: "truncated JSON", data: "[" + valid, want: "unexpected end of JSON input"},
		{name: "null file", data: "null", want: "expected a device array"},
		{name: "incomplete device", data: `[{"role":"host","installationId":"host-1"}]`, want: "invalid device at entry 1"},
		{name: "duplicate device", data: "[" + valid + "," + valid + "]", want: "duplicate device at entry 2"},
	} {
		t.Run(test.name, func(t *testing.T) {
			path := filepath.Join(configureTestRegistry(t), "devices.json")
			if err := os.WriteFile(path, []byte(test.data), 0600); err != nil {
				t.Fatal(err)
			}
			_, err := newSignalingServer(turnConfig{})
			if err == nil || !strings.Contains(err.Error(), path) || !strings.Contains(err.Error(), test.want) {
				t.Fatalf("startup error = %v; want %q and registry path", err, test.want)
			}
		})
	}

	t.Run("dangling registry symlink", func(t *testing.T) {
		dir := configureTestRegistry(t)
		path := filepath.Join(dir, "devices.json")
		if err := os.Symlink(filepath.Join(dir, "missing-backup.json"), path); err != nil {
			t.Fatal(err)
		}
		_, err := newSignalingServer(turnConfig{})
		if err == nil || !strings.Contains(err.Error(), path) {
			t.Fatalf("startup error = %v; want error identifying the registry path", err)
		}
	})
}

func TestSignalingSaveFailureKeepsExistingRegistrationAndSession(t *testing.T) {
	dir := configureTestRegistry(t)
	server := startRegistryTestServer(t)
	host, controller := dialPeer(t, server), dialPeer(t, server)
	hostDevice := device{Role: roleHost, InstallationID: "host-1", Name: "Mac mini", Online: true}
	controllerDevice := device{Role: roleController, InstallationID: "controller-1", Name: "MacBook", Online: true}
	registerPeer(t, controller, typeRegisterController, controllerDevice.InstallationID, controllerDevice.Name)
	expectDeviceList(t, controller, controllerDevice)
	registerPeer(t, host, typeRegisterHost, hostDevice.InstallationID, hostDevice.Name)
	expectDeviceList(t, controller, controllerDevice, hostDevice)
	sessionID := startSession(t, host, controller)

	// Obstruct the atomic rename after the snapshot has been written.
	path := filepath.Join(dir, "devices.json")
	backup := filepath.Join(dir, "backup.json")
	if err := os.Rename(path, backup); err != nil {
		t.Fatal(err)
	}
	if err := os.Mkdir(path, 0700); err != nil {
		t.Fatal(err)
	}
	replacement := dialPeer(t, server)
	registerPeer(t, replacement, typeRegisterHost, hostDevice.InstallationID, "Failed replacement")
	ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
	defer cancel()
	if _, _, err := replacement.Read(ctx); websocket.CloseStatus(err) != websocket.StatusInternalError {
		t.Fatalf("replacement registration error = %v; want WebSocket internal error", err)
	}
	expectAdminRow(t, readAdminPage(t, server), hostDevice.Name, "主机", "在线")
	offer := sessionDescription{envelope: envelope{Type: typeOffer}, SessionID: sessionID, SDP: "host offer"}
	send(t, host, offer)
	expect(t, controller, offer)

	if err := os.Remove(path); err != nil {
		t.Fatal(err)
	}
	if err := os.Rename(backup, path); err != nil {
		t.Fatal(err)
	}
	replacement = dialPeer(t, server)
	hostDevice.Name = "Successful replacement"
	registerPeer(t, replacement, typeRegisterHost, hostDevice.InstallationID, hostDevice.Name)
	expect(t, controller, sessionEnded{envelope: envelope{Type: typeSessionEnded}, SessionID: sessionID, Reason: reasonNetworkInterrupted})
	expectDeviceList(t, controller, controllerDevice, hostDevice)
}
