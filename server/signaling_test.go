package main

import (
	"bytes"
	"context"
	"crypto/hmac"
	"crypto/sha1"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"reflect"
	"regexp"
	"runtime"
	"slices"
	"strconv"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/coder/websocket"
	"github.com/coder/websocket/wsjson"
)

// testAccountID is the account testDeviceAccounts signs every test device in to.
const testAccountID = "test-account"

// testCredential is the device credential of a test device in the test account.
func testCredential(role deviceRole, installationID string) string {
	return "test-credential/" + string(role) + "/" + installationID
}

// testDeviceAccounts signs test devices in to the test account, so signaling tests register with
// a device credential as Apps do since D-10. Other credentials go to next, the account store of a
// test that signs devices in to accounts of its own.
type testDeviceAccounts struct{ next deviceAccounts }

func (a testDeviceAccounts) authenticate(credential string) (authenticatedDevice, bool) {
	if rest, ok := strings.CutPrefix(credential, "test-credential/"); ok {
		role, installationID, ok := strings.Cut(rest, "/")
		return authenticatedDevice{
			Account: accountView{ID: testAccountID, Email: "test@example.com"},
			Device:  deviceInfo{Role: deviceRole(role), InstallationID: installationID},
		}, ok
	}
	if a.next == nil {
		return authenticatedDevice{}, false
	}
	return a.next.authenticate(credential)
}

func newTestSignaling(turn turnConfig) *signaling {
	s := newSignaling(turn)
	s.accounts = testDeviceAccounts{}
	return s
}

func newSignalingHandler() http.Handler {
	return newTestSignaling(turnConfig{}).handler()
}

func newSignalingHandlerWithHeartbeat(interval, timeout time.Duration) http.Handler {
	s := newTestSignaling(turnConfig{})
	s.heartbeatInterval = interval
	s.pongTimeout = timeout
	return s.handler()
}

func newSignalingHandlerWithTURN(turn turnConfig) http.Handler {
	return newTestSignaling(turn).handler()
}

func dialPeer(t *testing.T, server *httptest.Server) *websocket.Conn {
	t.Helper()
	return dialWebSocketPeer(t, server.URL, nil)
}

func dialWebSocketPeer(t *testing.T, serverURL string, client *http.Client) *websocket.Conn {
	t.Helper()
	ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
	defer cancel()
	address := "ws" + strings.TrimPrefix(serverURL, "http") + "/ws"
	connection, _, err := websocket.Dial(ctx, address, &websocket.DialOptions{HTTPClient: client})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { connection.CloseNow() })
	return connection
}

func send(t *testing.T, connection *websocket.Conn, message any) {
	t.Helper()
	ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
	defer cancel()
	if err := wsjson.Write(ctx, connection, message); err != nil {
		t.Fatal(err)
	}
}

func receive[T any](t *testing.T, connection *websocket.Conn) T {
	t.Helper()
	ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
	defer cancel()
	var message T
	if err := wsjson.Read(ctx, connection, &message); err != nil {
		t.Fatal(err)
	}
	return message
}

func expect[T any](t *testing.T, connection *websocket.Conn, want T) {
	t.Helper()
	if got := receive[T](t, connection); !reflect.DeepEqual(got, want) {
		t.Fatalf("received %#v; want %#v", got, want)
	}
}

// registerPeer registers a test device signed in to the test account.
func registerPeer(t *testing.T, connection *websocket.Conn, kind messageType, id, name string) {
	t.Helper()
	registerSignedIn(t, connection, kind, id, name, testCredential(registrationRole(kind), id))
}

func registerSignedIn(t *testing.T, connection *websocket.Conn, kind messageType, id, name, credential string) {
	t.Helper()
	send(t, connection, registration{envelope: envelope{Type: kind}, Name: name, InstallationID: id, DeviceCredential: credential})
}

func expectDeviceList(t *testing.T, connection *websocket.Conn, devices ...device) {
	t.Helper()
	expect(t, connection, deviceList{envelope: envelope{Type: typeDeviceList}, Devices: devices})
}

func connectTestDevices(t *testing.T, baseURL string) (*websocket.Conn, *websocket.Conn) {
	t.Helper()
	return connectSignedInDevices(t, baseURL, testCredential(roleHost, "host-1"), testCredential(roleController, "controller-1"))
}

// connectSignedInDevices registers the host host-1 and the controller controller-1 with the given credentials.
func connectSignedInDevices(t *testing.T, baseURL, hostCredential, controllerCredential string) (*websocket.Conn, *websocket.Conn) {
	t.Helper()
	host := dialWebSocketPeer(t, baseURL, nil)
	controller := dialWebSocketPeer(t, baseURL, nil)
	controllerDevice := device{Role: roleController, InstallationID: "controller-1", Name: "MacBook", Online: true}
	hostDevice := device{Role: roleHost, InstallationID: "host-1", Name: "Mac mini", Online: true}
	registerSignedIn(t, controller, typeRegisterController, controllerDevice.InstallationID, controllerDevice.Name, controllerCredential)
	expectDeviceList(t, controller, controllerDevice)
	registerSignedIn(t, host, typeRegisterHost, hostDevice.InstallationID, hostDevice.Name, hostCredential)
	expectDeviceList(t, controller, controllerDevice, hostDevice)
	return host, controller
}

// expectShareCodeState takes the shareCodeState a Go service with share codes sends a host right after it
// registers (DKS-593: every host with a credential is told).
func expectShareCodeState(t *testing.T, host *websocket.Conn) {
	t.Helper()
	if state := receive[shareCodeState](t, host); state.Type != typeShareCodeState {
		t.Fatalf("the host first received %q; want %q", state.Type, typeShareCodeState)
	}
}

func requestSession(t *testing.T, controller *websocket.Conn) {
	t.Helper()
	send(t, controller, sessionRequest{envelope: envelope{Type: typeSessionRequest}, HostInstallationID: "host-1"})
}

func startSession(t *testing.T, host, controller *websocket.Conn) string {
	t.Helper()
	requestSession(t, controller)
	started := receive[sessionStarted](t, controller)
	if started.Type != typeSessionStarted || started.SessionID == "" || started.ICEServers == nil || len(started.ICEServers) != 0 {
		t.Fatalf("invalid session start: %#v", started)
	}
	expect(t, host, started)
	return started.SessionID
}

// A rejected registration is logged with the reason, never with the credential or the address it came
// from: the journal keeps no visitor's address (DKS-647). This checks the log call
// itself, without the redaction main puts in front of the standard logger.
func TestRejectedRegistrationsAreLoggedWithoutTheCredentialOrTheAddress(t *testing.T) {
	const key = "NOT-A-CREDENTIAL-SECRET"
	logs := captureLog(t)

	server := httptest.NewServer(newSignalingHandler())
	t.Cleanup(server.Close)
	for _, kind := range []messageType{typeRegisterController, typeRegisterHost} {
		rejected := dialPeer(t, server)
		send(t, rejected, map[string]any{"type": kind, "installationId": "unknown", "name": "Unknown", "deviceCredential": key})
		expectClose(t, rejected, invalidDeviceCredential, 5*time.Second)
	}

	pattern := regexp.MustCompile(`(?m)^\d{4}/\d{2}/\d{2} \d{2}:\d{2}:\d{2} signaling registration rejected: device credential rejected$`)
	// Each rejection is logged before the connection is closed.
	if entries := pattern.FindAllString(logs(), -1); len(entries) != 2 || strings.Contains(logs(), key) {
		t.Fatalf("expected two timestamped rejection logs and no keys; found %d in:\n%s", len(entries), logs())
	}
	assertNoLoopbackAddress(t, logs())
}

// assertNoLoopbackAddress fails if the log names the loopback address the tests connect from.
func assertNoLoopbackAddress(t *testing.T, logs string) {
	t.Helper()
	if visitorAddressPattern.MatchString(logs) || strings.Contains(logs, "127.0.0.1") {
		t.Errorf("the log names a visitor's address:\n%s", logs)
	}
}

func TestConnectionTestChecksTheCredentialWithoutRegisteringADevice(t *testing.T) {
	server := httptest.NewServer(newSignalingHandler())
	t.Cleanup(server.Close)
	controller := dialPeer(t, server)
	controllerDevice := device{Role: roleController, InstallationID: "controller-1", Name: "MacBook", Online: true}
	registerPeer(t, controller, typeRegisterController, controllerDevice.InstallationID, controllerDevice.Name)
	expectDeviceList(t, controller, controllerDevice)

	probe := func(credential string) *websocket.Conn {
		connection := dialPeer(t, server)
		send(t, connection, map[string]any{
			"type": "registerControllerTest", "installationId": controllerDevice.InstallationID,
			"name": "Connection test", "deviceCredential": credential,
		})
		return connection
	}
	rejected := probe(testCredential(roleController, "controller-2"))
	ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
	defer cancel()
	if _, _, err := rejected.Read(ctx); websocket.CloseStatus(err) != invalidDeviceCredential {
		t.Fatalf("connection test with another installation's credential returned %v; want 4007", err)
	}
	accepted := probe(testCredential(roleController, controllerDevice.InstallationID))
	expect(t, accepted, deviceList{envelope: envelope{Type: typeDeviceList}, Devices: []device{}})
	if err := accepted.Close(websocket.StatusGoingAway, ""); err != nil {
		t.Fatal(err)
	}

	host := dialPeer(t, server)
	hostDevice := device{Role: roleHost, InstallationID: "host-1", Name: "Mac mini", Online: true}
	registerPeer(t, host, typeRegisterHost, hostDevice.InstallationID, hostDevice.Name)
	expectDeviceList(t, controller, controllerDevice, hostDevice)
}

func TestConnectionTestReportsRegistryWriteFailure(t *testing.T) {
	service := newTestSignaling(turnConfig{})
	service.registryPath = filepath.Join(t.TempDir(), deviceRegistryFilename)
	if err := os.Mkdir(service.registryPath, 0700); err != nil {
		t.Fatal(err)
	}
	server := httptest.NewServer(service.handler())
	t.Cleanup(server.Close)
	for _, kind := range []messageType{typeRegisterController, typeRegisterControllerTest} {
		connection := dialPeer(t, server)
		registerPeer(t, connection, kind, "controller-1", "MacBook")
		ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
		_, _, err := connection.Read(ctx)
		cancel()
		if got := websocket.CloseStatus(err); got != websocket.StatusInternalError {
			t.Errorf("%s close status = %d; want an internal error (%v)", kind, got, err)
		}
	}
}

func TestConnectionTestDoesNotPublishADeviceRegistry(t *testing.T) {
	service := newTestSignaling(turnConfig{})
	dir := t.TempDir()
	service.registryPath = filepath.Join(dir, deviceRegistryFilename)
	server := httptest.NewServer(service.handler())
	t.Cleanup(server.Close)

	probe := dialPeer(t, server)
	registerPeer(t, probe, typeRegisterControllerTest, "controller-1", "MacBook")
	expect(t, probe, deviceList{envelope: envelope{Type: typeDeviceList}, Devices: []device{}})

	entries, err := os.ReadDir(dir)
	if err != nil {
		t.Fatal(err)
	}
	if len(entries) != 0 {
		t.Errorf("connection test left files in the device registry directory: %v", entries)
	}
}

func TestSignalingRegistrationDeadline(t *testing.T) {
	t.Parallel()
	service := newTestSignaling(turnConfig{})
	service.heartbeatInterval = 100 * time.Millisecond
	server := httptest.NewServer(service.handler())
	t.Cleanup(server.Close)

	controller := dialPeer(t, server)
	controllerDevice := device{Role: roleController, InstallationID: "controller-1", Name: "MacBook", Online: true}
	registerPeer(t, controller, typeRegisterController, controllerDevice.InstallationID, controllerDevice.Name)
	expectDeviceList(t, controller, controllerDevice)
	controller.CloseRead(t.Context())

	probe := dialPeer(t, server)
	registerPeer(t, probe, typeRegisterControllerTest, controllerDevice.InstallationID, controllerDevice.Name)
	expect(t, probe, deviceList{envelope: envelope{Type: typeDeviceList}, Devices: []device{}})

	unregistered := dialPeer(t, server)
	started := time.Now()
	unregisteredClosed := unregistered.CloseRead(t.Context())
	probeClosed := probe.CloseRead(t.Context())
	pingCtx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
	defer cancel()
	if err := unregistered.Ping(pingCtx); err != nil {
		t.Fatalf("ping before the registration deadline: %v", err)
	}

	deadline := time.After(time.Until(started.Add(17 * time.Second)))
	select {
	case <-unregisteredClosed.Done():
		if elapsed := time.Since(started); elapsed < 14*time.Second {
			t.Fatalf("unregistered connection closed early after %s", elapsed)
		}
	case <-deadline:
		t.Fatal("unregistered connection stayed open past the registration deadline")
	}
	select {
	case <-probeClosed.Done():
	case <-deadline:
		t.Fatal("connection test stayed open past the registration deadline")
	}

	registeredPingCtx, stop := context.WithTimeout(t.Context(), 5*time.Second)
	defer stop()
	if err := controller.Ping(registeredPingCtx); err != nil {
		t.Fatalf("registered connection lost after the registration deadline: %v", err)
	}
}

type delayedRegistrationAccounts struct {
	started chan struct{}
	release chan struct{}
}

func (a delayedRegistrationAccounts) authenticate(credential string) (authenticatedDevice, bool) {
	if credential == "delayed" {
		close(a.started)
		<-a.release
		credential = testCredential(roleController, "controller-1")
	}
	return (testDeviceAccounts{}).authenticate(credential)
}

func TestExpiredRegistrationDoesNotReplaceAnOnlineDevice(t *testing.T) {
	t.Parallel()
	accounts := delayedRegistrationAccounts{started: make(chan struct{}), release: make(chan struct{})}
	release := sync.OnceFunc(func() { close(accounts.release) })
	defer release()
	service := newTestSignaling(turnConfig{})
	service.accounts = accounts
	service.registryPath = filepath.Join(t.TempDir(), deviceRegistryFilename)
	service.heartbeatInterval = time.Minute
	handler := service.handler()
	var requests sync.WaitGroup
	disconnected := make(chan struct{}, 3)
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		requests.Add(1)
		defer requests.Done()
		handler.ServeHTTP(w, r)
		disconnected <- struct{}{}
	}))
	t.Cleanup(func() {
		server.Close()
		requests.Wait()
	})

	current := dialPeer(t, server)
	registerPeer(t, current, typeRegisterController, "controller-1", "MacBook")
	currentDevice := device{Role: roleController, InstallationID: "controller-1", Name: "MacBook", Online: true}
	expectDeviceList(t, current, currentDevice)

	late := dialPeer(t, server)
	registerSignedIn(t, late, typeRegisterController, "controller-1", "Late registration", "delayed")
	select {
	case <-accounts.started:
	case <-time.After(5 * time.Second):
		t.Fatal("registration never reached account authorization")
	}
	select {
	case <-late.CloseRead(t.Context()).Done():
	case <-time.After(17 * time.Second):
		t.Fatal("pending registration kept its connection past the registration deadline")
	}
	release()
	select {
	case <-disconnected:
	case <-time.After(5 * time.Second):
		t.Fatal("expired registration handler did not finish")
	}

	observer := dialPeer(t, server)
	observerDevice := device{Role: roleController, InstallationID: "controller-2", Name: "Observer", Online: true}
	registerPeer(t, observer, typeRegisterController, observerDevice.InstallationID, observerDevice.Name)
	expectDeviceList(t, observer, currentDevice, observerDevice)
}

func TestRegistrationDeadlineBoundsTheRejectionHandshake(t *testing.T) {
	t.Parallel()
	for _, name := range []string{"missing credential", "failed registry publish over TLS"} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			service := newTestSignaling(turnConfig{})
			service.heartbeatInterval = time.Minute
			server := httptest.NewUnstartedServer(service.handler())
			credential := ""
			if name == "failed registry publish over TLS" {
				service.registryPath = filepath.Join(t.TempDir(), deviceRegistryFilename)
				if err := os.Mkdir(service.registryPath, 0700); err != nil {
					t.Fatal(err)
				}
				credential = testCredential(roleController, "controller-1")
				server.StartTLS()
			} else {
				server.Start()
			}
			t.Cleanup(server.Close)
			raw, err := net.Dial("tcp", server.Listener.Addr().String())
			if err != nil {
				t.Fatal(err)
			}
			t.Cleanup(func() { raw.Close() })
			client := server.Client()
			client.Transport.(*http.Transport).DialContext = func(context.Context, string, string) (net.Conn, error) {
				return raw, nil
			}
			connection := dialWebSocketPeer(t, server.URL, client)
			if err := raw.SetReadDeadline(time.Now().Add(17 * time.Second)); err != nil {
				t.Fatal(err)
			}

			// Submit a registration shortly before the deadline and leave the rejection unanswered.
			time.Sleep(13 * time.Second)
			registerSignedIn(t, connection, typeRegisterController, "controller-1", "MacBook", credential)
			if count, err := io.Copy(io.Discard, raw); err != nil || count == 0 {
				t.Fatalf("want a rejection frame followed by TCP EOF before the client deadline, got %d bytes (%v)", count, err)
			}
		})
	}
}

func TestSignalingSession(t *testing.T) {
	server := httptest.NewServer(newSignalingHandler())
	t.Cleanup(server.Close)
	host := dialPeer(t, server)
	controller := dialPeer(t, server)

	controllerDevice := device{Role: roleController, InstallationID: "controller-1", Name: "MacBook", Online: true}
	hostDevice := device{Role: roleHost, InstallationID: "host-1", Name: "Mac mini", Online: true}
	registerPeer(t, controller, typeRegisterController, controllerDevice.InstallationID, controllerDevice.Name)
	expectDeviceList(t, controller, controllerDevice)
	registerPeer(t, host, typeRegisterHost, hostDevice.InstallationID, hostDevice.Name)
	expectDeviceList(t, controller, controllerDevice, hostDevice)

	id := startSession(t, host, controller)
	hostAuthorization := "host authorization"
	controllerAuthorization := "controller authorization"
	offer := sessionDescription{
		envelope: envelope{Type: typeOffer, Authorization: &hostAuthorization}, SessionID: id, SDP: "host offer\r\n",
	}
	send(t, host, offer)
	offer.Authorization = nil
	expect(t, controller, offer)

	send(t, host, map[string]any{"type": typeOffer, "sessionId": id, "sdp": "", "SDP": "other casing"})
	expect(t, controller, map[string]any{"type": string(typeOffer), "sessionId": id, "sdp": ""})

	answer := sessionDescription{
		envelope: envelope{Type: typeAnswer, Authorization: &controllerAuthorization}, SessionID: id, SDP: "controller answer\r\n",
	}
	send(t, controller, answer)
	answer.Authorization = nil
	expect(t, host, answer)

	extendedAnswer, err := os.ReadFile("../protocol/signaling/with-extensions/answer.json")
	if err != nil {
		t.Fatal(err)
	}
	send(t, controller, json.RawMessage(withSessionID(t, extendedAnswer, id)))
	expect(t, host, map[string]any{
		"type":      string(typeAnswer),
		"sessionId": id,
		"sdp":       "v=0\r\na=x-extension:{\"candidate\":\"ice\"}\\path\r\n",
	})

	index := 0
	mid := "video"
	fromHost := iceCandidate{
		envelope:  envelope{Type: typeICECandidate, Authorization: &hostAuthorization},
		SessionID: id,
		Candidate: candidate{Candidate: "host candidate", SDPMid: &mid, SDPMLineIndex: &index},
	}
	send(t, host, fromHost)
	fromHost.Authorization = nil
	expect(t, controller, fromHost)

	fromController := iceCandidate{
		envelope:  envelope{Type: typeICECandidate, Authorization: &controllerAuthorization},
		SessionID: id,
		Candidate: candidate{Candidate: "controller candidate"},
	}
	send(t, controller, fromController)
	fromController.Authorization = nil
	expect(t, host, fromController)

	send(t, controller, map[string]any{
		"type":      typeICECandidate,
		"sessionId": id,
		"candidate": map[string]any{"candidate": "", "sdpMid": nil, "sdpMLineIndex": nil},
	})
	expect(t, host, map[string]any{
		"type":      string(typeICECandidate),
		"sessionId": id,
		"candidate": map[string]any{"candidate": ""},
	})

	ended := sessionEnded{
		envelope: envelope{Type: typeSessionEnded, Authorization: &hostAuthorization}, SessionID: id, Reason: reasonSharedDisplayChanged,
	}
	send(t, host, ended)
	ended.Authorization = nil
	expect(t, controller, ended)

	newID := startSession(t, host, controller)
	if newID == id {
		t.Fatal("a new session reused an ended session's ID")
	}
	ended.SessionID = newID
	ended.Reason = reasonPeerEnded
	send(t, host, ended)
	expect(t, controller, ended)

	newID = startSession(t, host, controller)
	send(t, host, offer) // A stale offer must not reach the new session.
	offer.SessionID = newID
	send(t, host, offer)
	expect(t, controller, offer)

	if err := controller.CloseNow(); err != nil {
		t.Fatal(err)
	}
	expect(t, host, sessionEnded{
		envelope: envelope{Type: typeSessionEnded}, SessionID: newID, Reason: reasonNetworkInterrupted,
	})
}

func TestSignalingSessionIssuesTURNCredentials(t *testing.T) {
	urls := []string{
		"turn:relay.example.test:3478?transport=udp",
		"turn:relay.example.test:3478?transport=tcp",
		"turns:relay.example.test:5349?transport=tcp",
	}
	const sharedSecret = "test TURN shared secret"
	t.Setenv("TURN_URLS", strings.Join(urls, ", "))
	t.Setenv("TURN_SHARED_SECRET", sharedSecret)

	turn, err := loadTURNConfig()
	if err != nil {
		t.Fatal(err)
	}
	server := httptest.NewServer(newSignalingHandlerWithTURN(turn))
	t.Cleanup(server.Close)
	host := dialPeer(t, server)
	controller := dialPeer(t, server)
	controllerDevice := device{Role: roleController, InstallationID: "controller-1", Name: "MacBook", Online: true}
	hostDevice := device{Role: roleHost, InstallationID: "host-1", Name: "Mac mini", Online: true}
	registerPeer(t, controller, typeRegisterController, controllerDevice.InstallationID, controllerDevice.Name)
	expectDeviceList(t, controller, controllerDevice)
	registerPeer(t, host, typeRegisterHost, hostDevice.InstallationID, hostDevice.Name)
	expectDeviceList(t, controller, controllerDevice, hostDevice)

	const lifetime = 12 * time.Hour
	earliestExpiry := time.Now().Add(lifetime).Unix()
	requestSession(t, controller)
	hostStart := receive[sessionStarted](t, host)
	controllerStart := receive[sessionStarted](t, controller)
	latestExpiry := time.Now().Add(lifetime).Unix()
	if hostStart.SessionID == "" || hostStart.SessionID != controllerStart.SessionID {
		t.Fatal("host and controller did not receive the same session ID")
	}

	for _, recipient := range []struct {
		device  device
		started sessionStarted
	}{{hostDevice, hostStart}, {controllerDevice, controllerStart}} {
		started := recipient.started
		if started.Type != typeSessionStarted || started.ControllerName != controllerDevice.Name || len(started.ICEServers) != 1 {
			t.Fatalf("invalid %s session start: %#v", recipient.device.Role, started)
		}
		turn := started.ICEServers[0]
		if !slices.Equal(turn.URLs, urls) || turn.Username == nil || turn.Credential == nil {
			t.Fatalf("incomplete %s TURN configuration: %#v", recipient.device.Role, turn)
		}
		timestamp, installationID, _ := strings.Cut(*turn.Username, ":")
		expires, err := strconv.ParseInt(timestamp, 10, 64)
		if err != nil || expires < earliestExpiry || expires > latestExpiry || installationID != recipient.device.InstallationID {
			t.Fatalf("invalid %s TURN username: %q, expected expiry between %d and %d followed by %q", recipient.device.Role, *turn.Username, earliestExpiry, latestExpiry, recipient.device.InstallationID)
		}
		password, err := base64.StdEncoding.DecodeString(*turn.Credential)
		mac := hmac.New(sha1.New, []byte(sharedSecret))
		mac.Write([]byte(*turn.Username))
		if err != nil || !hmac.Equal(password, mac.Sum(nil)) {
			t.Fatalf("%s TURN credential does not match coturn REST authentication", recipient.device.Role)
		}
	}
}

func TestSignedInDevicesGetTURNCredentialsForTheirSession(t *testing.T) {
	const relayURL = "turn:relay.example.test:3478"
	turn := turnConfig{urls: []string{relayURL}, sharedSecret: "test TURN shared secret"}
	server := httptest.NewServer(newSignalingHandlerWithTURN(turn))
	t.Cleanup(server.Close)

	host, controller := dialPeer(t, server), dialPeer(t, server)
	registerPeer(t, controller, typeRegisterController, "controller-1", "MacBook")
	expectDeviceList(t, controller, device{Role: roleController, InstallationID: "controller-1", Name: "MacBook", Online: true})
	registerPeer(t, host, typeRegisterHost, "host-1", "Mac mini")
	expectDeviceList(t, controller,
		device{Role: roleController, InstallationID: "controller-1", Name: "MacBook", Online: true},
		device{Role: roleHost, InstallationID: "host-1", Name: "Mac mini", Online: true},
	)

	requestSession(t, controller)
	hostStart := receive[sessionStarted](t, host)
	controllerStart := receive[sessionStarted](t, controller)
	if hostStart.SessionID == "" || hostStart.SessionID != controllerStart.SessionID {
		t.Fatal("host and controller did not receive the same session ID")
	}
	for _, started := range []sessionStarted{hostStart, controllerStart} {
		if started.Type != typeSessionStarted || len(started.ICEServers) != 1 {
			t.Fatal("registered peer did not receive a session with a TURN server")
		}
		relay := started.ICEServers[0]
		if !slices.Equal(relay.URLs, []string{relayURL}) || relay.Credential == nil || *relay.Credential == "" {
			t.Fatal("registered peer did not receive credentials for the configured relay")
		}
	}
}

func TestHostReportsMissingPermissionsAndRemainsAvailable(t *testing.T) {
	server := httptest.NewServer(newSignalingHandler())
	t.Cleanup(server.Close)
	host, controller := dialPeer(t, server), dialPeer(t, server)
	registerPeer(t, controller, typeRegisterController, "controller-1", "MacBook")
	receive[deviceList](t, controller)
	registerPeer(t, host, typeRegisterHost, "host-1", "Mac mini")
	receive[deviceList](t, controller)
	for _, reason := range []disconnectReason{"hostScreenRecordingMissing", "hostAccessibilityMissing", "hostPermissionsMissing"} {
		id := startSession(t, host, controller)
		ended := sessionEnded{envelope: envelope{Type: typeSessionEnded}, SessionID: id, Reason: reason}
		send(t, host, ended)
		expect(t, controller, ended)
	}

	id := startSession(t, host, controller)
	offer := sessionDescription{envelope: envelope{Type: typeOffer}, SessionID: id, SDP: "host offer\r\n"}
	send(t, host, offer)
	expect(t, controller, offer)
}

func TestHostCanRefuseARequestFromARecentlyDisconnectedController(t *testing.T) {
	server := httptest.NewServer(newSignalingHandler())
	t.Cleanup(server.Close)
	host, controller := connectTestDevices(t, server.URL)
	original := startSession(t, host, controller)
	interruption := sessionEnded{
		envelope: envelope{Type: typeSessionEnded}, SessionID: original, Reason: reasonNetworkInterrupted,
	}
	send(t, controller, interruption)
	expect(t, host, interruption)
	send(t, host, sessionEnded{
		envelope: envelope{Type: typeSessionEnded}, SessionID: original, Reason: reasonPeerEnded,
	})

	requestSession(t, controller)
	started := receive[sessionStarted](t, controller)
	if started.Type != typeSessionStarted || started.SessionID == "" || started.SessionID == original {
		t.Fatalf("expected a replacement session: %#v", started)
	}
	hostStart := receive[map[string]any](t, host)
	if hostStart["controllerInstallationId"] != "controller-1" {
		t.Errorf("host needs the controller installation ID: %#v", hostStart)
	}
	ended := map[string]string{
		"type": "sessionEnded", "sessionId": started.SessionID, "reason": "hostEndedSession",
	}
	send(t, host, ended)
	expect(t, controller, ended)
	startSession(t, host, controller)
}

func TestReconnectRequestMarksOnlyTheReplacementSession(t *testing.T) {
	server := httptest.NewServer(newSignalingHandler())
	t.Cleanup(server.Close)
	host, controller := connectTestDevices(t, server.URL)
	original := startSession(t, host, controller)
	ended := sessionEnded{
		envelope: envelope{Type: typeSessionEnded}, SessionID: original, Reason: reasonNetworkInterrupted,
	}
	send(t, controller, ended)
	expect(t, host, ended)

	send(t, controller, map[string]any{
		"type": typeSessionRequest, "hostInstallationId": "host-1", "reconnecting": true,
	})
	hostStart := receive[map[string]any](t, host)
	controllerStart := receive[sessionStarted](t, controller)
	if hostStart["reconnecting"] != true {
		t.Fatalf("expected an automatic replacement to be marked: %#v", hostStart)
	}
	if !controllerStart.Reconnecting || controllerStart.SessionID != hostStart["sessionId"] {
		t.Fatalf("expected both peers to receive the marked session: %#v", controllerStart)
	}

	ended.SessionID = controllerStart.SessionID
	send(t, controller, ended)
	expect(t, host, ended)
	requestSession(t, controller)
	if fresh := receive[map[string]any](t, host); fresh["reconnecting"] != nil {
		t.Fatalf("expected a fresh request from the same installation to be unmarked: %#v", fresh)
	}
}

func TestSignalingRejectsMissingOrNullNegotiationFields(t *testing.T) {
	cases := []struct {
		name   string
		kind   messageType
		fields string
	}{
		{name: "offer/missing SDP", kind: typeOffer},
		{name: "offer/null SDP", kind: typeOffer, fields: `,"sdp":null`},
		{name: "answer/missing SDP", kind: typeAnswer},
		{name: "answer/null SDP", kind: typeAnswer, fields: `,"sdp":null`},
		{name: "offer/miscased SDP", kind: typeOffer, fields: `,"SDP":"offer"`},
		{name: "answer/miscased SDP after null", kind: typeAnswer, fields: `,"sdp":null,"SDP":"answer"`},
		{name: "offer/wrong SDP type", kind: typeOffer, fields: `,"sdp":42`},
		{name: "ICE/missing candidate object", kind: typeICECandidate},
		{name: "ICE/null candidate object", kind: typeICECandidate, fields: `,"candidate":null`},
		{name: "ICE/missing candidate string", kind: typeICECandidate, fields: `,"candidate":{}`},
		{name: "ICE/null candidate string", kind: typeICECandidate, fields: `,"candidate":{"candidate":null}`},
		{name: "ICE/miscased candidate object", kind: typeICECandidate, fields: `,"Candidate":{"candidate":"ice"}`},
		{name: "ICE/miscased candidate string after null", kind: typeICECandidate, fields: `,"candidate":{"candidate":null,"Candidate":"ice"}`},
		{name: "ICE/wrong candidate type", kind: typeICECandidate, fields: `,"candidate":{"candidate":true}`},
		{name: "ICE/duplicate candidate object ending incomplete", kind: typeICECandidate, fields: `,"candidate":{"candidate":"ice"},"candidate":{}`},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			message := fmt.Appendf(nil, `{"type":%q,"sessionId":"session-1"%s}`, tc.kind, tc.fields)
			assertInvalidNegotiationMessage(t, tc.kind, message)
		})
	}
}

func TestSignalingRejectsDuplicateKeys(t *testing.T) {
	assertInvalidSignalingFixtures(t, "../protocol/signaling/duplicate-keys/*.json", "")
}

func TestSignalingRejectsInvalidJSON(t *testing.T) {
	assertInvalidSignalingFixtures(t, "../protocol/signaling/invalid-json/answer-*.json", typeAnswer)
}

func TestSignalingRejectsInvalidUTF8(t *testing.T) {
	for _, kind := range []messageType{typeOffer, typeAnswer} {
		pattern := fmt.Sprintf("../protocol/signaling/invalid-utf8/%s.json", kind)
		assertInvalidSignalingFixtures(t, pattern, kind)
	}
}

func TestSignalingRelaysUTF8Negotiation(t *testing.T) {
	host, controller, id := startSignalingTestSession(t)
	ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
	defer cancel()

	sendFixture := func(sender *websocket.Conn, name string) {
		t.Helper()
		data, err := os.ReadFile(filepath.Join("../protocol/signaling", name))
		if err != nil {
			t.Fatal(err)
		}
		if err := sender.Write(ctx, websocket.MessageText, withSessionID(t, data, id)); err != nil {
			t.Fatal(err)
		}
	}
	sendFixture(host, "offer-utf8.json")
	expect(t, controller, sessionDescription{
		envelope: envelope{Type: typeOffer}, SessionID: id, SDP: "v=0\r\ns=共享显示器🖥�\r\n",
	})
	sendFixture(controller, "answer-utf8.json")
	expect(t, host, sessionDescription{
		envelope: envelope{Type: typeAnswer}, SessionID: id, SDP: "v=0\r\ns=会话\r\n",
	})

	mid, index := "画面", 0
	sendFixture(host, "ice-candidate-utf8.json")
	expect(t, controller, iceCandidate{
		envelope: envelope{Type: typeICECandidate}, SessionID: id,
		Candidate: candidate{
			Candidate: "candidate:1 1 UDP 2122260223 192.0.2.1 55000 typ host",
			SDPMid:    &mid, SDPMLineIndex: &index,
		},
	})
}

func TestSignalingIgnoresUnknownMessageTypesFromRegisteredDevices(t *testing.T) {
	var logs bytes.Buffer
	previousOutput := log.Writer()
	log.SetOutput(&logs)
	t.Cleanup(func() { log.SetOutput(previousOutput) })

	host, controller, id := startSignalingTestSession(t)
	data, err := os.ReadFile("../protocol/signaling/unknown-type/host-status.json")
	if err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
	defer cancel()
	for _, sender := range []*websocket.Conn{host, controller} {
		if err := sender.Write(ctx, websocket.MessageText, withSessionID(t, data, id)); err != nil {
			t.Fatal(err)
		}
	}
	// The session survives, and the unknown message is not relayed ahead of the offer.
	offer := sessionDescription{envelope: envelope{Type: typeOffer}, SessionID: id, SDP: "v=0\r\n"}
	send(t, host, offer)
	expect(t, controller, offer)
	answer := sessionDescription{envelope: envelope{Type: typeAnswer}, SessionID: id, SDP: "v=0\r\n"}
	send(t, controller, answer)
	expect(t, host, answer)

	log.SetOutput(previousOutput)
	if got := strings.Count(logs.String(), `ignored unknown signaling message type "hostStatus"`); got != 2 {
		t.Fatalf("logged %d notices for the unknown message type; want 2:\n%s", got, logs.String())
	}
}

func TestSignalingRequiresRegistrationBeforeUnknownMessageTypes(t *testing.T) {
	server := httptest.NewServer(newSignalingHandler())
	t.Cleanup(server.Close)
	connection := dialPeer(t, server)
	ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
	defer cancel()
	if err := connection.Write(ctx, websocket.MessageText, []byte(`{"type":"hostStatus"}`)); err != nil {
		t.Fatal(err)
	}
	if _, _, err := connection.Read(ctx); websocket.CloseStatus(err) != websocket.StatusPolicyViolation {
		t.Fatalf("close = %v; want policy violation", err)
	}
}

const maxJSONDepth = 10_000

func startSignalingTestSession(t *testing.T) (*websocket.Conn, *websocket.Conn, string) {
	t.Helper()
	server := httptest.NewServer(newSignalingHandler())
	t.Cleanup(server.Close)
	host, controller := dialPeer(t, server), dialPeer(t, server)
	registerPeer(t, controller, typeRegisterController, "controller-1", "MacBook")
	receive[deviceList](t, controller)
	registerPeer(t, host, typeRegisterHost, "host-1", "Mac mini")
	receive[deviceList](t, controller)
	return host, controller, startSession(t, host, controller)
}

func TestSignalingEnforcesJSONNestingLimit(t *testing.T) {
	host, controller, id := startSignalingTestSession(t)

	answer := func(depth int) []byte {
		// The envelope and the innermost object each count toward JSON depth.
		arrays := depth - 2
		return fmt.Appendf(nil, `{"type":"answer","sessionId":%q,"sdp":"v=0","extension":%s{"nested":true}%s}`,
			id, strings.Repeat("[", arrays), strings.Repeat("]", arrays))
	}

	ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
	defer cancel()
	if err := controller.Write(ctx, websocket.MessageText, answer(maxJSONDepth)); err != nil {
		t.Fatal(err)
	}
	expect(t, host, sessionDescription{envelope: envelope{Type: typeAnswer}, SessionID: id, SDP: "v=0"})

	expectInvalidSignalingClose(t, controller, host, id, reasonControllerDisconnected, answer(maxJSONDepth+1))
}

func TestSignalingBoundsExtraAllocationsForOverDepthObjects(t *testing.T) {
	// The arrays and objects cross the depth limit at the same byte offset.
	// Padding keeps transport costs comparable while only objects have keys.
	const objectOpen = `{"next":`
	arrayOpen := "[" + strings.Repeat(" ", len(objectOpen)-1)

	allocatedOnRejection := func(open, close string) uint64 {
		host, controller, id := startSignalingTestSession(t)
		answer := fmt.Appendf(nil, `{"type":"answer","sessionId":%q,"sdp":"v=0","extension":%snull%s}`,
			id, strings.Repeat(open, maxJSONDepth), strings.Repeat(close, maxJSONDepth))
		var before, after runtime.MemStats
		runtime.ReadMemStats(&before)
		expectInvalidSignalingClose(t, controller, host, id, reasonControllerDisconnected, answer)
		runtime.ReadMemStats(&after)
		return after.TotalAlloc - before.TotalAlloc
	}
	withArrays := allocatedOnRejection(arrayOpen, "]")
	withObjects := allocatedOnRejection(objectOpen, "}")
	// Allow for standard-library scanner overhead and process-wide allocation noise.
	const allocationSlack = 1 << 20
	if withObjects > withArrays+allocationSlack {
		t.Fatalf("nested objects allocated %d extra bytes before rejection, want at most %d", withObjects-withArrays, allocationSlack)
	}
}

func assertInvalidSignalingFixtures(t *testing.T, pattern string, defaultKind messageType) {
	t.Helper()
	fixtures, err := filepath.Glob(pattern)
	if err != nil || len(fixtures) == 0 {
		t.Fatalf("signaling fixtures matching %q: %v (%d files)", pattern, err, len(fixtures))
	}
	for _, fixture := range fixtures {
		t.Run(filepath.Base(fixture), func(t *testing.T) {
			message, err := os.ReadFile(fixture)
			if err != nil {
				t.Fatal(err)
			}
			fixtureKind := defaultKind
			// Duplicate-key fixtures still have a decodable message type.
			if fixtureKind == "" {
				var header envelope
				if err := json.Unmarshal(message, &header); err != nil {
					t.Fatal(err)
				}
				fixtureKind = header.Type
			}
			assertInvalidNegotiationMessage(t, fixtureKind, message)
		})
	}
}

func assertInvalidNegotiationMessage(t *testing.T, kind messageType, message []byte) {
	t.Helper()
	host, controller, id := startSignalingTestSession(t)

	offer := sessionDescription{envelope: envelope{Type: typeOffer}, SessionID: id, SDP: "v=0\r\n"}
	send(t, host, offer)
	expect(t, controller, offer)

	sender, other := host, controller
	disconnected := reasonHostDisconnected
	if kind == typeAnswer {
		sender, other = controller, host
		disconnected = reasonControllerDisconnected
	}
	expectInvalidSignalingClose(t, sender, other, id, disconnected, withSessionID(t, message, id))
}

func expectInvalidSignalingClose(t *testing.T, sender, other *websocket.Conn, id string, disconnected disconnectReason, message []byte) {
	t.Helper()
	ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
	defer cancel()
	if err := sender.Write(ctx, websocket.MessageText, message); err != nil {
		t.Fatal(err)
	}
	closeResult := make(chan error, 1)
	go func() {
		_, _, err := sender.Read(ctx)
		closeResult <- err
	}()
	// Complete the close handshake while checking the next message for an unexpected relay.
	expect(t, other, sessionEnded{
		envelope: envelope{Type: typeSessionEnded}, SessionID: id, Reason: disconnected,
	})
	if err := <-closeResult; websocket.CloseStatus(err) != websocket.StatusPolicyViolation {
		t.Fatalf("sender close status = %v with error %v, want policy violation", websocket.CloseStatus(err), err)
	}
}

func withSessionID(t *testing.T, message []byte, id string) []byte {
	t.Helper()
	placeholder := []byte(`"session-1"`)
	if bytes.Count(message, placeholder) != 1 {
		t.Fatal("expected exactly one session ID placeholder")
	}
	// Preserve the rest of the raw JSON, including duplicate keys.
	return bytes.Replace(message, placeholder, []byte(strconv.Quote(id)), 1)
}

func TestSignalingRejectsDisallowedSessionEndReasons(t *testing.T) {
	cases := []struct {
		role   deviceRole
		reason disconnectReason
	}{
		{roleController, reasonSharedDisplayChanged},
		{roleController, reasonHostBusy},
		{roleController, "hostScreenRecordingMissing"},
		{roleController, "hostAccessibilityMissing"},
		{roleController, "hostPermissionsMissing"},
		{roleController, reasonHostDisconnected},
		{roleController, reasonHostEndedSession},
		{roleController, reasonHostUpdating},
		{roleController, reasonControllerDisconnected},
		{roleController, "unknownReason"},
		{roleController, ""},
		{roleHost, reasonHostBusy},
		{roleHost, reasonControllerDisconnected},
		// The App derives these itself and never sends them (DKS-273).
		{roleHost, "hostOffline"},
		{roleController, "serverUnreachable"},
		{roleController, "reconnectTimedOut"},
	}
	for _, tc := range cases {
		t.Run(string(tc.role)+"/"+string(tc.reason), func(t *testing.T) {
			server := httptest.NewServer(newSignalingHandler())
			t.Cleanup(server.Close)
			host := dialPeer(t, server)
			controller := dialPeer(t, server)
			registerPeer(t, controller, typeRegisterController, "controller-1", "MacBook")
			receive[deviceList](t, controller)
			registerPeer(t, host, typeRegisterHost, "host-1", "Mac mini")
			receive[deviceList](t, controller)
			id := startSession(t, host, controller)

			sender, other := controller, host
			disconnected := reasonControllerDisconnected
			if tc.role == roleHost {
				sender, other = host, controller
				disconnected = reasonHostDisconnected
			}
			send(t, sender, sessionEnded{
				envelope: envelope{Type: typeSessionEnded}, SessionID: id, Reason: tc.reason,
			})
			ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
			defer cancel()
			_, _, err := sender.Read(ctx)
			if status := websocket.CloseStatus(err); status != websocket.StatusPolicyViolation {
				t.Fatalf("sender close status = %v with error %v, want policy violation", status, err)
			}
			expect(t, other, sessionEnded{
				envelope: envelope{Type: typeSessionEnded}, SessionID: id, Reason: disconnected,
			})
		})
	}
}

func TestBusyHostAndDeviceUpdates(t *testing.T) {
	server := httptest.NewServer(newSignalingHandler())
	t.Cleanup(server.Close)
	host := dialPeer(t, server)
	first := dialPeer(t, server)
	second := dialPeer(t, server)

	firstDevice := device{Role: roleController, InstallationID: "controller-1", Name: "MacBook", Online: true}
	secondDevice := device{Role: roleController, InstallationID: "controller-2", Name: "Second MacBook", Online: true}
	hostDevice := device{Role: roleHost, InstallationID: "host-1", Name: "Mac mini", Online: true}
	registerPeer(t, first, typeRegisterController, firstDevice.InstallationID, firstDevice.Name)
	expectDeviceList(t, first, firstDevice)
	registerPeer(t, second, typeRegisterController, secondDevice.InstallationID, secondDevice.Name)
	expectDeviceList(t, first, firstDevice, secondDevice)
	expectDeviceList(t, second, firstDevice, secondDevice)

	registerPeer(t, host, typeRegisterHost, hostDevice.InstallationID, hostDevice.Name)
	expectDeviceList(t, first, firstDevice, secondDevice, hostDevice)
	expectDeviceList(t, second, firstDevice, secondDevice, hostDevice)

	requestSession(t, first)
	started := receive[sessionStarted](t, host)
	if started.ControllerName != firstDevice.Name {
		t.Fatalf("host received controller name %q, want %q", started.ControllerName, firstDevice.Name)
	}
	expect(t, first, started)
	id := started.SessionID
	requestSession(t, second)
	expect(t, second, sessionRejected{envelope: envelope{Type: typeSessionRejected}, Reason: reasonHostBusy})

	// The second controller cannot end a session by guessing its ID.
	ended := sessionEnded{envelope: envelope{Type: typeSessionEnded}, SessionID: id, Reason: reasonPeerEnded}
	send(t, second, ended)
	requestSession(t, second)
	expect(t, second, sessionRejected{envelope: envelope{Type: typeSessionRejected}, Reason: reasonHostBusy})

	send(t, first, ended)
	expect(t, host, ended)
	id = startSession(t, host, first)

	if err := host.Close(websocket.StatusNormalClosure, ""); err != nil {
		t.Fatal(err)
	}
	expect(t, first, sessionEnded{
		envelope: envelope{Type: typeSessionEnded}, SessionID: id, Reason: reasonHostDisconnected,
	})
	hostDevice.Online = false
	expectDeviceList(t, first, firstDevice, secondDevice, hostDevice)
	expectDeviceList(t, second, firstDevice, secondDevice, hostDevice)
	requestSession(t, second)
	expect(t, second, sessionRejected{envelope: envelope{Type: typeSessionRejected}, Reason: reasonHostDisconnected})

	if err := second.Close(websocket.StatusNormalClosure, ""); err != nil {
		t.Fatal(err)
	}
	secondDevice.Online = false
	expectDeviceList(t, first, firstDevice, secondDevice, hostDevice)

	// Re-registering the same installation restores its online entry.
	host = dialPeer(t, server)
	registerPeer(t, host, typeRegisterHost, hostDevice.InstallationID, hostDevice.Name)
	hostDevice.Online = true
	expectDeviceList(t, first, firstDevice, secondDevice, hostDevice)
	startSession(t, host, first)
}

func TestSignalingKeepsNewestOfflineDevices(t *testing.T) {
	const offlineLimit = 64
	server := httptest.NewServer(newSignalingHandler())
	t.Cleanup(server.Close)
	controller := dialPeer(t, server)
	onlineController := device{Role: roleController, InstallationID: "controller-1", Name: "MacBook", Online: true}
	registerPeer(t, controller, typeRegisterController, onlineController.InstallationID, onlineController.Name)
	expectDeviceList(t, controller, onlineController)

	host := dialPeer(t, server)
	onlineHost := device{Role: roleHost, InstallationID: "online-host", Name: "Online Mac mini", Online: true}
	registerPeer(t, host, typeRegisterHost, onlineHost.InstallationID, onlineHost.Name)
	expectDeviceList(t, controller, onlineController, onlineHost)

	hosts := make([]*websocket.Conn, offlineLimit+2)
	devices := []device{onlineController}
	for i := range hosts {
		hosts[i] = dialPeer(t, server)
		id := fmt.Sprintf("host-%02d", i)
		registerPeer(t, hosts[i], typeRegisterHost, id, id)
		devices = append(devices, device{Role: roleHost, InstallationID: id, Name: id, Online: true})
		expectDeviceList(t, controller, append(devices, onlineHost)...)
	}

	// Disconnect in reverse registration order to distinguish the two orders.
	for i := len(hosts) - 1; i >= 0; i-- {
		if err := hosts[i].Close(websocket.StatusNormalClosure, ""); err != nil {
			t.Fatal(err)
		}
		devices[i+1].Online = false
		if len(hosts)-i > offlineLimit {
			devices = devices[:len(devices)-1]
		}
		expectDeviceList(t, controller, append(devices, onlineHost)...)
	}

	// Reconnect the oldest remaining offline device and fill the freed slot.
	oldestIndex := len(devices) - 1
	reconnected := dialPeer(t, server)
	returning := devices[oldestIndex]
	registerPeer(t, reconnected, typeRegisterHost, returning.InstallationID, returning.Name)
	devices[oldestIndex].Online = true
	expectDeviceList(t, controller, append(devices, onlineHost)...)

	newHost := dialPeer(t, server)
	newDevice := device{Role: roleHost, InstallationID: "new-host", Name: "New Mac mini", Online: true}
	registerPeer(t, newHost, typeRegisterHost, newDevice.InstallationID, newDevice.Name)
	expectDeviceList(t, controller, append(devices, newDevice, onlineHost)...)
	if err := newHost.Close(websocket.StatusNormalClosure, ""); err != nil {
		t.Fatal(err)
	}
	newDevice.Online = false
	expectDeviceList(t, controller, append(devices, newDevice, onlineHost)...)

	// Its next disconnect makes it newest, so evict the next-oldest device.
	if err := reconnected.Close(websocket.StatusNormalClosure, ""); err != nil {
		t.Fatal(err)
	}
	devices[oldestIndex].Online = false
	devices = slices.Delete(devices, oldestIndex-1, oldestIndex)
	expectDeviceList(t, controller, append(devices, newDevice, onlineHost)...)
}

func TestHeartbeatTimeoutEndsSessionAndMarksHostOffline(t *testing.T) {
	server := httptest.NewServer(newSignalingHandlerWithHeartbeat(150*time.Millisecond, 100*time.Millisecond))
	t.Cleanup(server.Close)
	host := dialPeer(t, server)
	controller := dialPeer(t, server)
	registerPeer(t, controller, typeRegisterController, "c", "Controller")
	receive[deviceList](t, controller)
	registerPeer(t, host, typeRegisterHost, "host-1", "Host")
	receive[deviceList](t, controller)
	id := startSession(t, host, controller)
	// Only the controller continues reading and responding to WebSocket pings.
	expect(t, controller, sessionEnded{envelope: envelope{Type: typeSessionEnded}, SessionID: id, Reason: reasonNetworkInterrupted})
	expectDeviceList(t, controller, device{Role: roleController, InstallationID: "c", Name: "Controller", Online: true}, device{Role: roleHost, InstallationID: "host-1", Name: "Host"})
}

func TestReconnectReplacesLiveInstallation(t *testing.T) {
	server := httptest.NewServer(newSignalingHandler())
	t.Cleanup(server.Close)
	host := dialPeer(t, server)
	controller := dialPeer(t, server)
	registerPeer(t, controller, typeRegisterController, "c", "Controller")
	receive[deviceList](t, controller)
	reg := map[string]string{"type": "registerHost", "installationId": "host-1", "name": "Host",
		"deviceCredential": testCredential(roleHost, "host-1")}
	send(t, host, reg)
	receive[deviceList](t, controller)
	id := startSession(t, host, controller)
	replacement := dialPeer(t, server)
	send(t, replacement, reg)
	expect(t, controller, sessionEnded{envelope: envelope{Type: typeSessionEnded}, SessionID: id, Reason: reasonNetworkInterrupted})
	expectDeviceList(t, controller, device{Role: roleController, InstallationID: "c", Name: "Controller", Online: true}, device{Role: roleHost, InstallationID: "host-1", Name: "Host", Online: true})
	ctx, cancel := context.WithTimeout(t.Context(), time.Second)
	defer cancel()
	// An old frame racing with the replacement must not turn its close into a policy violation.
	_ = wsjson.Write(ctx, host, sessionEnded{
		envelope: envelope{Type: typeSessionEnded}, SessionID: id, Reason: reasonPeerEnded,
	})
	if _, _, err := host.Read(ctx); websocket.CloseStatus(err) != 4001 {
		t.Fatalf("superseded socket must close with 4001: %v", err)
	}
	startSession(t, replacement, controller)
}

func TestHostSendsSessionEndBeforeGoingAway(t *testing.T) {
	server := httptest.NewServer(newSignalingHandler())
	t.Cleanup(server.Close)
	host, controller := dialPeer(t, server), dialPeer(t, server)
	registerPeer(t, controller, typeRegisterController, "c", "MacBook")
	receive[deviceList](t, controller)
	registerPeer(t, host, typeRegisterHost, "host-1", "Mini")
	receive[deviceList](t, controller)
	id := startSession(t, host, controller)

	ended := sessionEnded{
		envelope: envelope{Type: typeSessionEnded}, SessionID: id, Reason: reasonHostDisconnected,
	}
	send(t, host, ended)
	expect(t, controller, ended)
	if err := host.Close(websocket.StatusGoingAway, ""); err != nil {
		t.Fatal(err)
	}
	// Closing the socket after sessionEnded must only publish the offline state.
	expectDeviceList(t, controller, device{Role: roleController, InstallationID: "c", Name: "MacBook", Online: true},
		device{Role: roleHost, InstallationID: "host-1", Name: "Mini"})
}

func TestEmptyCloseFramePreservesRoleReason(t *testing.T) {
	for _, role := range []deviceRole{roleHost, roleController} {
		t.Run(string(role), func(t *testing.T) {
			server := httptest.NewServer(newSignalingHandler())
			t.Cleanup(server.Close)
			host, controller := dialPeer(t, server), dialPeer(t, server)
			registerPeer(t, controller, typeRegisterController, "c", "MacBook")
			receive[deviceList](t, controller)
			registerPeer(t, host, typeRegisterHost, "host-1", "Mini")
			receive[deviceList](t, controller)
			id := startSession(t, host, controller)
			closing, other, reason := host, controller, reasonHostDisconnected
			if role == roleController {
				closing, other, reason = controller, host, reasonControllerDisconnected
			}
			if err := closing.Close(websocket.StatusNoStatusRcvd, ""); err != nil {
				t.Fatal(err)
			}
			expect(t, other, sessionEnded{envelope: envelope{Type: typeSessionEnded}, SessionID: id, Reason: reason})
		})
	}
}
