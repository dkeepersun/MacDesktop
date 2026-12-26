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
	"golang.org/x/crypto/bcrypt"
)

func configureTestRegistry(t *testing.T) string {
	t.Helper()
	dir := t.TempDir()
	t.Setenv("MAC_DESKTOP_DATA_DIR", dir)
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
	// The first admin sign-in hashes the password and, on a restarted service, also creates the
	// dummy hash before comparing. At the default cost each one takes seconds under -race on a
	// loaded machine, longer than the admin client's timeout.
	server.accounts.passwordCost = bcrypt.MinCost
	server.signaling.accounts = testDeviceAccounts{next: server.accounts}
	t.Cleanup(server.signaling.events.close) // after the server below, before the data directory goes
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

// signInInDataDir creates a user in the accounts of the data directory and signs the devices in,
// for a Go service process that the test cannot give test credentials. It returns their credentials.
func signInInDataDir(t *testing.T, dir string, devices ...deviceInfo) []string {
	t.Helper()
	store, err := openAccountStore(dir)
	if err != nil {
		t.Fatal(err)
	}
	store.passwordCost = bcrypt.MinCost
	if _, err := store.createAccount("test@example.com", "test password"); err != nil {
		t.Fatal(err)
	}
	var credentials []string
	for _, device := range devices {
		credential, _, err := store.login("test@example.com", "test password", device)
		if err != nil {
			t.Fatal(err)
		}
		credentials = append(credentials, credential)
	}
	return credentials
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

// A directory at the snapshot path blocks the atomic replacement.
func blockRegistryReplacement(t *testing.T, path string) func() {
	t.Helper()
	backup := path + ".bak"
	if err := os.Rename(path, backup); err != nil {
		t.Fatal(err)
	}
	if err := os.Mkdir(path, 0700); err != nil {
		t.Fatal(err)
	}
	return func() {
		t.Helper()
		if err := os.Remove(path); err != nil {
			t.Fatal(err)
		}
		if err := os.Rename(backup, path); err != nil {
			t.Fatal(err)
		}
	}
}

func TestSignalingPreservesLastSeenOnNormalRestart(t *testing.T) {
	dir := configureTestRegistry(t)
	credentials := signInInDataDir(t, dir, deviceInfo{Role: roleHost, InstallationID: "host-1", Name: "Mac mini"},
		deviceInfo{Role: roleController, InstallationID: "controller-1", Name: "MacBook"})
	baseURL, _, stop := startRegistryProcess(t)
	host, controller := connectSignedInDevices(t, baseURL, credentials[0], credentials[1])
	expectShareCodeState(t, host)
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
	registerSignedIn(t, controller, typeRegisterController, controllerDevice.InstallationID, controllerDevice.Name, credentials[1])
	expectDeviceList(t, controller, controllerDevice, hostDevice)
	hostDevice.Online = true
	registerSignedIn(t, host, typeRegisterHost, hostDevice.InstallationID, hostDevice.Name, credentials[0])
	expectDeviceList(t, controller, controllerDevice, hostDevice)
	expectShareCodeState(t, host)
	if newSession := startSession(t, host, controller); newSession == oldSession {
		t.Fatal("a session from before restart was reused")
	}
}

func TestSignalingRetriesFailedDisconnectSaveOnShutdown(t *testing.T) {
	dir := configureTestRegistry(t)
	credentials := signInInDataDir(t, dir, deviceInfo{Role: roleController, InstallationID: "controller-1", Name: "MacBook"})
	baseURL, logs, stop := startRegistryProcess(t)
	controller := dialWebSocketPeer(t, baseURL, nil)
	registerSignedIn(t, controller, typeRegisterController, "controller-1", "MacBook", credentials[0])
	expectDeviceList(t, controller, device{Role: roleController, InstallationID: "controller-1", Name: "MacBook", Online: true})

	path := filepath.Join(dir, "devices.json")
	restore := blockRegistryReplacement(t, path)
	beforeDisconnect := time.Now()
	if err := controller.Close(websocket.StatusNormalClosure, ""); err != nil {
		t.Fatal(err)
	}
	line, err := logs.ReadString('\n')
	if err != nil || !strings.Contains(line, "save last seen time on disconnect") {
		t.Fatalf("expected a disconnect save failure in the logs, got %q (%v)", line, err)
	}
	restore()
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
	expectShareCodeState(t, host)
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
	expectShareCodeState(t, host)
	if newSession := startSession(t, host, observer); newSession == oldSession {
		t.Fatal("a session from before restart was reused")
	}
}

func TestTruncatingAHostNameKeepsItsRegistrationReadableAfterRestart(t *testing.T) {
	configureTestRegistry(t)
	initial := startRegistryTestServer(t)
	host := dialPeer(t, initial)
	registerPeer(t, host, typeRegisterHost, "host-1", strings.Repeat(" ", 256)+"Mac mini")
	expectShareCodeState(t, host)

	restarted := startRegistryTestServer(t)
	observer := dialPeer(t, restarted)
	const scotlandFlag = "🏴\U000e0067\U000e0062\U000e0073\U000e0063\U000e0074\U000e007f"
	// Exactly 256 bytes, including the joiners and the flag sequence.
	observerName := strings.Repeat("界", 67) + "👩‍💻 مک‌بوک " + scotlandFlag + "!"
	registerPeer(t, observer, typeRegisterController, "observer", observerName)
	expectDeviceList(t, observer,
		device{Role: roleController, InstallationID: "observer", Name: observerName, Online: true},
		device{Role: roleHost, InstallationID: "host-1", Name: "?"},
	)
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
	const valid = `{"role":"host","installationId":"host-1","name":"Mac mini","lastSeen":"2026-01-01T00:00:00Z","accountId":"A"}`
	const invalidTime = `{"role":"host","installationId":"host-2","name":"Another Mac","lastSeen":"2026-01-01T00:00:00+24:00","accountId":"A"}`
	binary := buildGoService(t)
	for _, test := range []struct {
		name string
		data string
		want string
	}{
		{name: "truncated JSON", data: "[" + valid, want: "decode device registry"},
		{name: "null file", data: "null", want: "expected a device array"},
		{
			name: "missing lastSeen",
			data: `[{"role":"host","installationId":"host-1","name":"Mac mini","accountId":"A"}]`,
			want: `invalid device at entry 1: field "lastSeen": timestamp is required`,
		},
		{
			// A registry from before D-10 no longer loads (DKS-593).
			name: "missing accountId",
			data: `[{"role":"host","installationId":"host-1","name":"Mac mini","lastSeen":"2026-01-01T00:00:00Z"}]`,
			want: `invalid device at entry 1: field "accountId": required`,
		},
		{
			name: "invalid role",
			data: "[" + strings.Replace(valid, `"host"`, `"guest"`, 1) + "]",
			want: `invalid device at entry 1: field "role": expected "host" or "controller"`,
		},
		{
			name: "blank name",
			data: "[" + strings.Replace(valid, "Mac mini", " ", 1) + "]",
			want: `invalid device at entry 1: field "name": must not be blank`,
		},
		{
			name: "blank installation ID",
			data: "[" + strings.Replace(valid, "host-1", " ", 1) + "]",
			want: `invalid device at entry 1: field "installationId": must not be blank`,
		},
		{
			name: "out-of-range offset hour",
			data: "[" + valid + "," + invalidTime + "]",
			want: `invalid device at entry 2: field "lastSeen": expected an RFC 3339 timestamp`,
		},
		{
			name: "out-of-range offset minute",
			data: "[" + strings.Replace(valid, "00:00:00Z", "00:00:00+00:60", 1) + "]",
			want: `invalid device at entry 1: field "lastSeen": expected an RFC 3339 timestamp`,
		},
		{
			name: "invalid date",
			data: "[" + strings.Replace(valid, "2026-01-01", "2026-02-30", 1) + "]",
			want: `invalid device at entry 1: field "lastSeen": invalid RFC 3339 timestamp`,
		},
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

func TestSignalingRestoresAndResavesDeviceWithUnicodeNameAndOffsetTimestamp(t *testing.T) {
	path := filepath.Join(configureTestRegistry(t), "devices.json")
	const data = `[{"role":"host","installationId":"host-1","accountId":"` + testAccountID + `","name":"主机 \uD83D\uDE80 \uFFFD \\uD800","lastSeen":"2026-01-01T00:00:00.123456789+05:30"}]`
	if err := os.WriteFile(path, []byte(data), 0600); err != nil {
		t.Fatal(err)
	}
	server := startRegistryTestServer(t)
	restoredHost := device{Role: roleHost, InstallationID: "host-1", Name: "主机 🚀 � \\uD800", Online: false}
	expectAdminRow(t, readAdminPage(t, server), restoredHost.Name, "主机", "离线")
	controller := dialPeer(t, server)
	registerPeer(t, controller, typeRegisterController, "controller-1", "MacBook")
	expectDeviceList(t, controller, device{Role: roleController, InstallationID: "controller-1", Name: "MacBook", Online: true}, restoredHost)

	resaved, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	var records []struct {
		InstallationID string    `json:"installationId"`
		Name           string    `json:"name"`
		LastSeen       time.Time `json:"lastSeen"`
	}
	if err := json.Unmarshal(resaved, &records); err != nil {
		t.Fatal(err)
	}
	wantLastSeen := time.Date(2025, time.December, 31, 18, 30, 0, 123456789, time.UTC)
	for _, record := range records {
		if record.InstallationID == restoredHost.InstallationID {
			if record.Name != restoredHost.Name || !record.LastSeen.Equal(wantLastSeen) {
				t.Fatalf("resaved host name = %q, last seen = %s; want %q at %s", record.Name, record.LastSeen, restoredHost.Name, wantLastSeen)
			}
			return
		}
	}
	t.Fatalf("resaved registry is missing host %q", restoredHost.InstallationID)
}

func TestSignalingSaveFailureKeepsExistingRegistrationAndSession(t *testing.T) {
	dir := configureTestRegistry(t)
	server := startRegistryTestServer(t)
	host, controller := connectTestDevices(t, server.URL)
	expectShareCodeState(t, host)
	hostDevice := device{Role: roleHost, InstallationID: "host-1", Name: "Mac mini", Online: true}
	controllerDevice := device{Role: roleController, InstallationID: "controller-1", Name: "MacBook", Online: true}
	sessionID := startSession(t, host, controller)

	restore := blockRegistryReplacement(t, filepath.Join(dir, "devices.json"))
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

	restore()
	replacement = dialPeer(t, server)
	hostDevice.Name = "Successful replacement"
	registerPeer(t, replacement, typeRegisterHost, hostDevice.InstallationID, hostDevice.Name)
	expect(t, controller, sessionEnded{envelope: envelope{Type: typeSessionEnded}, SessionID: sessionID, Reason: reasonNetworkInterrupted})
	expectDeviceList(t, controller, controllerDevice, hostDevice)
}
