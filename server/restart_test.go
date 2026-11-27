package main

import (
	"bufio"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"syscall"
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
	t.Setenv("TURN_URLS", "")
	t.Setenv("TURN_SHARED_SECRET", "")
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

func startRegistryProcess(t *testing.T) (string, *bufio.Reader, func()) {
	t.Helper()
	binary := buildGoService(t)
	ctx, cancel := context.WithTimeout(t.Context(), 15*time.Second)
	t.Cleanup(cancel)
	service := exec.CommandContext(ctx, binary, "-listen", "127.0.0.1:0")
	stderr, err := service.StderrPipe()
	if err != nil {
		t.Fatal(err)
	}
	if err := service.Start(); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() {
		if service.ProcessState == nil {
			service.Process.Kill()
			service.Wait()
		}
	})
	logs := bufio.NewReader(stderr)
	line, err := logs.ReadString('\n')
	_, address, listening := strings.Cut(line, "signaling listening on ")
	if err != nil || !listening {
		t.Fatalf("Go service did not start: %q (%v)", line, err)
	}
	stop := func() {
		t.Helper()
		if err := service.Process.Signal(syscall.SIGTERM); err != nil {
			t.Fatal(err)
		}
		output, readErr := io.ReadAll(logs)
		if err := service.Wait(); err != nil || readErr != nil {
			t.Fatalf("normal stop failed: wait=%v, read=%v\n%s", err, readErr, output)
		}
	}
	return strings.TrimSpace(address), logs, stop
}

func TestSignalingPreservesLastSeenOnNormalRestart(t *testing.T) {
	dir := configureTestRegistry(t)
	baseURL, _, stop := startRegistryProcess(t)
	host, controller := connectTestDevices(t, baseURL)
	controllerDevice := device{Role: roleController, InstallationID: "controller-1", Name: "MacBook", Online: true}
	hostDevice := device{Role: roleHost, InstallationID: "host-1", Name: "Mac mini", Online: true}
	oldSession := startSession(t, host, controller)

	beforeStop := time.Now()
	stop()

	data, err := os.ReadFile(filepath.Join(dir, "devices.json"))
	if err != nil {
		t.Fatal(err)
	}
	var records []struct {
		InstallationID string    `json:"installationId"`
		LastSeen       time.Time `json:"lastSeen"`
	}
	if err := json.Unmarshal(data, &records); err != nil {
		t.Fatal(err)
	}
	if len(records) != 2 {
		t.Fatalf("snapshot contains %d devices; want 2", len(records))
	}
	for _, record := range records {
		if record.LastSeen.Before(beforeStop) || record.LastSeen.After(time.Now()) {
			t.Errorf("%s last seen = %s; want the time of shutdown after %s", record.InstallationID, record.LastSeen, beforeStop)
		}
	}

	restarted := startRegistryTestServer(t)
	page := readAdminPage(t, restarted)
	expectAdminRow(t, page, hostDevice.Name, "主机", "离线")
	expectAdminRow(t, page, controllerDevice.Name, "控制端", "离线")
	if !strings.Contains(page, "当前没有会话。") {
		t.Fatal("the admin console still displays an active session after restart")
	}
	host, controller = dialPeer(t, restarted), dialPeer(t, restarted)
	hostDevice.Online = false
	registerPeer(t, controller, typeRegisterController, controllerDevice.InstallationID, controllerDevice.Name)
	expectDeviceList(t, controller, controllerDevice, hostDevice)
	hostDevice.Online = true
	registerPeer(t, host, typeRegisterHost, hostDevice.InstallationID, hostDevice.Name)
	expectDeviceList(t, controller, controllerDevice, hostDevice)
	if newSession := startSession(t, host, controller); newSession == oldSession {
		t.Fatal("a session from before restart was reused")
	}
}

func TestSignalingRetriesFailedDisconnectSaveOnShutdown(t *testing.T) {
	dir := configureTestRegistry(t)
	baseURL, logs, stop := startRegistryProcess(t)
	controller := dialWebSocketPeer(t, baseURL, nil)
	registerPeer(t, controller, typeRegisterController, "controller-1", "MacBook")
	expectDeviceList(t, controller, device{Role: roleController, InstallationID: "controller-1", Name: "MacBook", Online: true})

	path, backup := filepath.Join(dir, "devices.json"), filepath.Join(dir, "backup.json")
	if err := os.Rename(path, backup); err != nil {
		t.Fatal(err)
	}
	if err := os.Mkdir(path, 0700); err != nil {
		t.Fatal(err)
	}
	beforeDisconnect := time.Now()
	if err := controller.Close(websocket.StatusNormalClosure, ""); err != nil {
		t.Fatal(err)
	}
	line, err := logs.ReadString('\n')
	if err != nil || !strings.Contains(line, "save last seen time on disconnect") {
		t.Fatalf("expected a disconnect save failure in the logs, got %q (%v)", line, err)
	}
	if err := os.Remove(path); err != nil {
		t.Fatal(err)
	}
	if err := os.Rename(backup, path); err != nil {
		t.Fatal(err)
	}
	beforeStop := time.Now()
	stop()

	data, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	var records []struct {
		LastSeen time.Time `json:"lastSeen"`
	}
	if err := json.Unmarshal(data, &records); err != nil {
		t.Fatal(err)
	}
	if len(records) != 1 || records[0].LastSeen.Before(beforeDisconnect) || records[0].LastSeen.After(beforeStop) {
		t.Fatalf("snapshot = %s; want last seen between %s and %s", data, beforeDisconnect, beforeStop)
	}
	expectAdminRow(t, readAdminPage(t, startRegistryTestServer(t)), "MacBook", "控制端", "离线")
}

func TestSignalingRestoresRegistrationsButNotSessions(t *testing.T) {
	configureTestRegistry(t)
	initial := startRegistryTestServer(t)
	host, controller := connectTestDevices(t, initial.URL)
	hostDevice := device{Role: roleHost, InstallationID: "host-1", Name: "Mac mini", Online: true}
	controllerDevice := device{Role: roleController, InstallationID: "controller-1", Name: "MacBook", Online: true}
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
	binary := buildGoService(t)
	for _, test := range []struct {
		name string
		data string
		want string
	}{
		{name: "truncated JSON", data: "[" + valid, want: "decode device registry"},
		{name: "null file", data: "null", want: "expected a device array"},
		{name: "incomplete device", data: `[{"role":"host","installationId":"host-1"}]`, want: "invalid device at entry 1"},
		{name: "duplicate device", data: "[" + valid + "," + valid + "]", want: "duplicate device at entry 2"},
		{name: "invalid UTF-8", data: "[" + strings.Replace(valid, "Mac mini", "Mac \xff", 1) + "]", want: "invalid UTF-8"},
		{name: "unpaired surrogate", data: "[" + strings.Replace(valid, "host-1", "host-\\uD800", 1) + "]", want: "unpaired UTF-16 surrogate"},
		{name: "duplicate field", data: "[" + strings.TrimSuffix(valid, "}") + `,"installationId":"other-host"}]`, want: `duplicate JSON object key "installationId"`},
		{name: "case-folded field", data: "[" + strings.TrimSuffix(valid, "}") + `,"INSTALLATIONID":"other-host"}]`, want: "invalid device at entry 1"},
	} {
		t.Run(test.name, func(t *testing.T) {
			path := filepath.Join(configureTestRegistry(t), "devices.json")
			if err := os.WriteFile(path, []byte(test.data), 0600); err != nil {
				t.Fatal(err)
			}
			assertStartupFailure(t, binary, path, test.want)
			data, err := os.ReadFile(path)
			if err != nil || string(data) != test.data {
				t.Fatalf("registry changed after startup failed: %q, %v", data, err)
			}
		})
	}

	t.Run("dangling registry symlink", func(t *testing.T) {
		dir := configureTestRegistry(t)
		path := filepath.Join(dir, "devices.json")
		if err := os.Symlink(filepath.Join(dir, "missing-backup.json"), path); err != nil {
			t.Fatal(err)
		}
		assertStartupFailure(t, binary, path, "must be a regular file")
	})
}

func TestSignalingRestoresDeviceNameWithUnicodeEscapes(t *testing.T) {
	path := filepath.Join(configureTestRegistry(t), "devices.json")
	const data = `[{"role":"host","installationId":"host-1","name":"主机 \uD83D\uDE80 \uFFFD \\uD800","lastSeen":"2026-01-01T00:00:00Z"}]`
	if err := os.WriteFile(path, []byte(data), 0600); err != nil {
		t.Fatal(err)
	}
	expectAdminRow(t, readAdminPage(t, startRegistryTestServer(t)), "主机 🚀 � \\uD800", "主机", "离线")
}

func TestSignalingSaveFailureKeepsExistingRegistrationAndSession(t *testing.T) {
	dir := configureTestRegistry(t)
	server := startRegistryTestServer(t)
	host, controller := connectTestDevices(t, server.URL)
	hostDevice := device{Role: roleHost, InstallationID: "host-1", Name: "Mac mini", Online: true}
	controllerDevice := device{Role: roleController, InstallationID: "controller-1", Name: "MacBook", Online: true}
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
