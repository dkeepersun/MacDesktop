package main

import (
	"bytes"
	"context"
	"errors"
	"log"
	"net/http/httptest"
	"net/url"
	"os"
	"reflect"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/coder/websocket"
	"golang.org/x/crypto/bcrypt"
)

const credentialTestAccessKey = "credential-test-access-key"

// credentialTest is a signaling service that accepts both device credentials and the access key.
type credentialTest struct {
	t         *testing.T
	accounts  *accountStore
	signaling *signaling
	server    *httptest.Server
}

func newCredentialTest(t *testing.T) *credentialTest {
	t.Helper()
	accounts := newMemoryAccountStore()
	accounts.passwordCost = bcrypt.MinCost
	accounts.setupCode = "owner-setup-code"
	signaling := newSignaling(turnConfig{}, credentialTestAccessKey)
	signaling.accounts = accounts
	server := httptest.NewServer(signaling.handler())
	t.Cleanup(server.Close)
	return &credentialTest{t: t, accounts: accounts, signaling: signaling, server: server}
}

// account registers an account (the first becomes the owner) and returns its ID.
func (c *credentialTest) account(email string) string {
	c.t.Helper()
	code := "owner-setup-code"
	if c.accounts.hasAccounts() {
		invite, _, err := c.accounts.createInvite(0)
		if err != nil {
			c.t.Fatal(err)
		}
		code = invite
	}
	account, err := c.accounts.register(email, "correct horse battery", code)
	if err != nil {
		c.t.Fatal(err)
	}
	return account.ID
}

func (c *credentialTest) signIn(email string, role deviceRole, installationID, name string) string {
	c.t.Helper()
	credential, _, err := c.accounts.login(email, "correct horse battery",
		deviceInfo{Role: role, InstallationID: installationID, Name: name})
	if err != nil {
		c.t.Fatal(err)
	}
	return credential
}

func registrationType(role deviceRole) messageType {
	if role == roleHost {
		return typeRegisterHost
	}
	return typeRegisterController
}

// connect registers a device with a credential, or with the access key when credential is empty.
func (c *credentialTest) connect(role deviceRole, installationID, name, credential string) *websocket.Conn {
	c.t.Helper()
	connection := dialPeer(c.t, c.server)
	message := map[string]any{"type": registrationType(role), "installationId": installationID, "name": name}
	if credential != "" {
		message["deviceCredential"] = credential
	} else {
		message["accessKey"] = credentialTestAccessKey
	}
	send(c.t, connection, message)
	return connection
}

// expectDevicesEventually skips device lists sent for other changes until the expected one arrives.
func expectDevicesEventually(t *testing.T, connection *websocket.Conn, devices ...device) {
	t.Helper()
	if devices == nil {
		devices = []device{}
	}
	var last []device
	for range 8 {
		list := receive[deviceList](t, connection)
		if list.Type != typeDeviceList {
			t.Fatalf("received %#v; want a device list", list)
		}
		if reflect.DeepEqual(list.Devices, devices) {
			return
		}
		last = list.Devices
	}
	t.Fatalf("device list = %#v; want %#v", last, devices)
}

func expectClose(t *testing.T, connection *websocket.Conn, want websocket.StatusCode, within time.Duration) {
	t.Helper()
	ctx, cancel := context.WithTimeout(t.Context(), within)
	defer cancel()
	for {
		_, _, err := connection.Read(ctx)
		if err == nil {
			continue // device lists and session notices sent before the close
		}
		if got := websocket.CloseStatus(err); got != want {
			t.Fatalf("close status = %d; want %d (%v)", got, want, err)
		}
		return
	}
}

func TestDeviceCredentialRegistersWithoutTheAccessKey(t *testing.T) {
	c := newCredentialTest(t)
	c.account("owner@example.com")
	host := c.connect(roleHost, "host-1", "Mac mini", c.signIn("owner@example.com", roleHost, "host-1", "Mac mini"))
	controller := c.connect(roleController, "controller-1", "MacBook",
		c.signIn("owner@example.com", roleController, "controller-1", "MacBook"))
	expectDevicesEventually(t, controller,
		device{Role: roleController, InstallationID: "controller-1", Name: "MacBook", Online: true},
		device{Role: roleHost, InstallationID: "host-1", Name: "Mac mini", Online: true})
	startSession(t, host, controller)

	tester := dialPeer(t, c.server)
	send(t, tester, map[string]any{
		"type": typeRegisterControllerTest, "installationId": "controller-1", "name": "MacBook",
		"deviceCredential": c.signIn("owner@example.com", roleController, "controller-1", "MacBook"),
	})
	expectDevicesEventually(t, tester)
}

func TestRejectedDeviceCredentialsCloseWithTheirOwnStatus(t *testing.T) {
	c := newCredentialTest(t)
	c.account("owner@example.com")
	hostCredential := c.signIn("owner@example.com", roleHost, "host-1", "Mac mini")
	removed := c.signIn("owner@example.com", roleController, "controller-gone", "Old MacBook")
	if revoked, err := c.accounts.removeDevice(roleController, "controller-gone"); err != nil || !revoked {
		t.Fatalf("remove device = %t, %v", revoked, err)
	}
	cases := []struct {
		name, installationID, credential string
		role                             deviceRole
	}{
		{"unknown", "host-1", "NOT-A-CREDENTIAL", roleHost},
		{"removed device", "controller-gone", removed, roleController},
		{"other installation", "host-2", hostCredential, roleHost},
		{"other role", "host-1", hostCredential, roleController},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			// The access key does not rescue a rejected credential: the app must sign in again.
			connection := dialPeer(t, c.server)
			send(t, connection, map[string]any{
				"type": registrationType(tc.role), "installationId": tc.installationID, "name": "Device",
				"deviceCredential": tc.credential, "accessKey": credentialTestAccessKey,
			})
			expectClose(t, connection, invalidDeviceCredential, 5*time.Second)
		})
	}

	t.Run("version check first", func(t *testing.T) {
		c.signaling.minimumVersion = versionRequirement{protocol: 2, app: "0.3"}
		t.Cleanup(func() { c.signaling.minimumVersion = versionRequirement{} })
		connection := dialPeer(t, c.server)
		send(t, connection, map[string]any{
			"type": typeRegisterHost, "installationId": "host-1", "name": "Mac mini",
			"deviceCredential": "NOT-A-CREDENTIAL", "protocolVersion": 1,
		})
		expectClose(t, connection, upgradeRequired, 5*time.Second)
	})

	t.Run("no account store", func(t *testing.T) {
		server := httptest.NewServer(newSignalingHandler(""))
		t.Cleanup(server.Close)
		connection := dialPeer(t, server)
		send(t, connection, map[string]any{
			"type": typeRegisterHost, "installationId": "host-1", "name": "Mac mini", "deviceCredential": hostCredential,
		})
		expectClose(t, connection, invalidDeviceCredential, 5*time.Second)
	})
}

func TestAccountsSeeOnlyTheirOwnDevicesAndCannotStartSessionsAcross(t *testing.T) {
	c := newCredentialTest(t)
	c.account("owner@example.com")
	c.account("friend@example.com")
	ownerHost := c.connect(roleHost, "host-owner", "Owner Mac mini",
		c.signIn("owner@example.com", roleHost, "host-owner", "Owner Mac mini"))
	ownerController := c.connect(roleController, "controller-owner", "Owner MacBook",
		c.signIn("owner@example.com", roleController, "controller-owner", "Owner MacBook"))
	friendController := c.connect(roleController, "controller-friend", "Friend MacBook",
		c.signIn("friend@example.com", roleController, "controller-friend", "Friend MacBook"))
	c.connect(roleHost, "host-friend", "Friend Mac mini",
		c.signIn("friend@example.com", roleHost, "host-friend", "Friend Mac mini"))
	legacyController := c.connect(roleController, "controller-legacy", "Legacy MacBook", "")
	c.connect(roleHost, "host-legacy", "Legacy Mac mini", "")

	expectDevicesEventually(t, ownerController,
		device{Role: roleController, InstallationID: "controller-owner", Name: "Owner MacBook", Online: true},
		device{Role: roleHost, InstallationID: "host-owner", Name: "Owner Mac mini", Online: true})
	expectDevicesEventually(t, friendController,
		device{Role: roleController, InstallationID: "controller-friend", Name: "Friend MacBook", Online: true},
		device{Role: roleHost, InstallationID: "host-friend", Name: "Friend Mac mini", Online: true})
	// Devices that registered with the access key only see each other until they sign in (D-10).
	expectDevicesEventually(t, legacyController,
		device{Role: roleController, InstallationID: "controller-legacy", Name: "Legacy MacBook", Online: true},
		device{Role: roleHost, InstallationID: "host-legacy", Name: "Legacy Mac mini", Online: true})

	for _, controller := range []*websocket.Conn{friendController, legacyController} {
		send(t, controller, sessionRequest{envelope: envelope{Type: typeSessionRequest}, HostInstallationID: "host-owner"})
		for {
			rejected := receive[sessionRejected](t, controller)
			if rejected.Type == typeDeviceList {
				continue
			}
			// Reported like an unknown host, so another account cannot tell the host exists.
			if rejected.Type != typeSessionRejected || rejected.Reason != reasonHostDisconnected {
				t.Fatalf("cross-account request got %#v; want a hostDisconnected rejection", rejected)
			}
			break
		}
	}

	send(t, ownerController, sessionRequest{envelope: envelope{Type: typeSessionRequest}, HostInstallationID: "host-owner"})
	var started sessionStarted
	for started.Type != typeSessionStarted {
		started = receive[sessionStarted](t, ownerController)
	}
	for {
		if got := receive[sessionStarted](t, ownerHost); got.Type == typeSessionStarted {
			if got.SessionID != started.SessionID {
				t.Fatalf("host started %q; controller started %q", got.SessionID, started.SessionID)
			}
			break
		}
	}
}

func TestRemovingACredentialedDeviceClosesItAndItsSessionWithinASecond(t *testing.T) {
	c := newCredentialTest(t)
	c.account("owner@example.com")
	host := c.connect(roleHost, "host-1", "Mac mini", c.signIn("owner@example.com", roleHost, "host-1", "Mac mini"))
	credential := c.signIn("owner@example.com", roleController, "controller-1", "MacBook")
	controller := c.connect(roleController, "controller-1", "MacBook", credential)
	expectDevicesEventually(t, controller,
		device{Role: roleController, InstallationID: "controller-1", Name: "MacBook", Online: true},
		device{Role: roleHost, InstallationID: "host-1", Name: "Mac mini", Online: true})
	id := startSession(t, host, controller)

	removedAt := time.Now()
	id1 := deviceID{role: roleController, installationID: "controller-1"}
	if dropped, err := c.signaling.dropDevice(id1); err != nil || !dropped {
		t.Fatalf("drop device = %t, %v", dropped, err)
	}
	if revoked, err := c.accounts.removeDevice(roleController, "controller-1"); err != nil || !revoked {
		t.Fatalf("remove device = %t, %v", revoked, err)
	}
	expectClose(t, controller, deviceRemoved, time.Second)
	expect(t, host, sessionEnded{envelope: envelope{Type: typeSessionEnded}, SessionID: id, Reason: reasonControllerDisconnected})
	if elapsed := time.Since(removedAt); elapsed > time.Second {
		t.Fatalf("removal took %v", elapsed)
	}

	again := c.connect(roleController, "controller-1", "MacBook", credential)
	expectClose(t, again, invalidDeviceCredential, 5*time.Second)
}

func TestPasswordResetSignsOutControllersButKeepsHosts(t *testing.T) {
	c := newCredentialTest(t)
	accountID := c.account("owner@example.com")
	host := c.connect(roleHost, "host-1", "Mac mini", c.signIn("owner@example.com", roleHost, "host-1", "Mac mini"))
	credential := c.signIn("owner@example.com", roleController, "controller-1", "MacBook")
	controller := c.connect(roleController, "controller-1", "MacBook", credential)
	legacy := c.connect(roleController, "controller-legacy", "Legacy MacBook", "")
	expectDevicesEventually(t, controller,
		device{Role: roleController, InstallationID: "controller-1", Name: "MacBook", Online: true},
		device{Role: roleHost, InstallationID: "host-1", Name: "Mac mini", Online: true})
	id := startSession(t, host, controller)

	if _, err := c.accounts.resetToTemporaryPassword(accountID); err != nil {
		t.Fatal(err)
	}
	resetAt := time.Now()
	c.signaling.signOutControllers(accountID)
	expectClose(t, controller, invalidDeviceCredential, time.Second)
	expect(t, host, sessionEnded{envelope: envelope{Type: typeSessionEnded}, SessionID: id, Reason: reasonControllerDisconnected})
	if elapsed := time.Since(resetAt); elapsed > time.Second {
		t.Fatalf("sign-out took %v", elapsed)
	}
	again := c.connect(roleController, "controller-1", "MacBook", credential)
	expectClose(t, again, invalidDeviceCredential, 5*time.Second)

	// The host and the access-key controller stay connected.
	for _, connection := range []*websocket.Conn{host, legacy} {
		ctx, cancel := context.WithTimeout(t.Context(), 200*time.Millisecond)
		for {
			if _, _, err := connection.Read(ctx); err != nil {
				if !errors.Is(err, context.DeadlineExceeded) {
					t.Fatalf("connection closed after the reset: %v", err)
				}
				break
			}
		}
		cancel()
	}
	// signOutControllers for an empty account must not touch access-key controllers.
	c.signaling.signOutControllers("")
}

func TestRestartKeepsOfflineDevicesWithTheirAccount(t *testing.T) {
	dir := t.TempDir()
	c := newCredentialTest(t)
	c.account("owner@example.com")
	if err := c.signaling.loadDeviceRegistry(dir); err != nil {
		t.Fatal(err)
	}
	host := c.connect(roleHost, "host-1", "Mac mini", c.signIn("owner@example.com", roleHost, "host-1", "Mac mini"))
	controllerCredential := c.signIn("owner@example.com", roleController, "controller-1", "MacBook")
	controller := c.connect(roleController, "controller-1", "MacBook", controllerCredential)
	expectDevicesEventually(t, controller,
		device{Role: roleController, InstallationID: "controller-1", Name: "MacBook", Online: true},
		device{Role: roleHost, InstallationID: "host-1", Name: "Mac mini", Online: true})
	host.Close(websocket.StatusGoingAway, "")
	controller.Close(websocket.StatusGoingAway, "")
	waitForDevices(t, c.signaling, func(devices []registeredDeviceSnapshot) bool {
		return len(devices) == 2 && !devices[0].Online && !devices[1].Online
	})

	// A reset revokes the controller's credential; the registry still files it under the account.
	temporary, err := c.accounts.resetToTemporaryPassword(c.accounts.accounts()[0].ID)
	if err != nil {
		t.Fatal(err)
	}

	restarted := newSignaling(turnConfig{}, credentialTestAccessKey)
	restarted.accounts = c.accounts
	if err := restarted.loadDeviceRegistry(dir); err != nil {
		t.Fatal(err)
	}
	server := httptest.NewServer(restarted.handler())
	t.Cleanup(server.Close)
	c.server = server

	legacy := c.connect(roleController, "controller-legacy", "Legacy MacBook", "")
	expectDevicesEventually(t, legacy,
		device{Role: roleController, InstallationID: "controller-legacy", Name: "Legacy MacBook", Online: true})
	stale := c.connect(roleController, "controller-1", "MacBook", controllerCredential)
	expectClose(t, stale, invalidDeviceCredential, 5*time.Second)
	renewed, _, err := c.accounts.login("owner@example.com", temporary,
		deviceInfo{Role: roleController, InstallationID: "controller-1", Name: "MacBook"})
	if err != nil {
		t.Fatal(err)
	}
	owner := c.connect(roleController, "controller-1", "MacBook", renewed)
	expectDevicesEventually(t, owner,
		device{Role: roleController, InstallationID: "controller-1", Name: "MacBook", Online: true},
		device{Role: roleHost, InstallationID: "host-1", Name: "Mac mini"})

	// Disconnects save the registry; let them finish before the temporary directory is removed.
	legacy.Close(websocket.StatusGoingAway, "")
	owner.Close(websocket.StatusGoingAway, "")
	waitForDevices(t, restarted, func(devices []registeredDeviceSnapshot) bool {
		return !slices.ContainsFunc(devices, func(d registeredDeviceSnapshot) bool { return d.Online })
	})
}

func waitForDevices(t *testing.T, s *signaling, done func([]registeredDeviceSnapshot) bool) {
	t.Helper()
	deadline := time.Now().Add(5 * time.Second)
	for !done(s.registeredDevices()) {
		if time.Now().After(deadline) {
			t.Fatalf("devices = %#v", s.registeredDevices())
		}
		time.Sleep(10 * time.Millisecond)
	}
}

func TestDeviceCredentialFixtureDecodes(t *testing.T) {
	for _, fixture := range []struct {
		file           string
		kind           messageType
		installationID string
	}{
		{"register-host-credential.json", typeRegisterHost, "host-1"},
		{"register-controller-credential.json", typeRegisterController, "controller-1"},
	} {
		data, err := os.ReadFile("../protocol/signaling/" + fixture.file)
		if err != nil {
			t.Fatal(err)
		}
		message, err := decodeMessage(data)
		if err != nil {
			t.Fatal(err)
		}
		registration, ok := message.(*registration)
		if !ok || registration.Type != fixture.kind || registration.InstallationID != fixture.installationID ||
			registration.DeviceCredential != "DEVICECREDENTIALISSUEDBYTHEGOSERVICE" || registration.AccessKey != "" {
			t.Fatalf("%s decoded %#v", fixture.file, message)
		}
	}
}

func TestDeviceCredentialIsNotLogged(t *testing.T) {
	c := newCredentialTest(t)
	c.account("owner@example.com")
	credential := c.signIn("owner@example.com", roleHost, "host-1", "Mac mini")
	var logs bytes.Buffer
	previous := log.Writer()
	log.SetOutput(&logs)
	t.Cleanup(func() { log.SetOutput(previous) })
	connection := dialPeer(t, c.server)
	send(t, connection, map[string]any{
		"type": typeRegisterController, "installationId": "host-1", "name": "Mac mini", "deviceCredential": credential,
	})
	expectClose(t, connection, invalidDeviceCredential, 5*time.Second)
	if strings.Contains(logs.String(), credential) {
		t.Fatal("a rejected device credential was logged")
	}
}

// connectDevice registers a device on any test server, optionally asking to resume sessions.
func connectDevice(t *testing.T, serverURL string, role deviceRole, installationID, name, credential string, resumable bool) *websocket.Conn {
	t.Helper()
	connection := dialWebSocketPeer(t, serverURL, nil)
	message := map[string]any{"type": registrationType(role), "installationId": installationID, "name": name}
	if credential != "" {
		message["deviceCredential"] = credential
	}
	if resumable {
		message["sessionResume"] = map[string]any{}
	}
	send(t, connection, message)
	return connection
}

// receiveType skips other messages until one of the given type arrives.
func receiveType[T any](t *testing.T, connection *websocket.Conn, kind messageType) T {
	t.Helper()
	for range 16 {
		ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
		_, data, err := connection.Read(ctx)
		cancel()
		if err != nil {
			t.Fatalf("waiting for %s: %v", kind, err)
		}
		message, err := decodeMessage(data)
		if err != nil {
			t.Fatalf("decode %s: %v", data, err)
		}
		if typed, ok := message.(*T); ok && reflect.ValueOf(typed).Elem().FieldByName("Type").String() == string(kind) {
			return *typed
		}
	}
	t.Fatalf("no %s arrived", kind)
	panic("unreachable")
}

func TestAccessKeyCannotTakeOverASignedInInstallation(t *testing.T) {
	c := newCredentialTest(t)
	accountID := c.account("owner@example.com")
	host := c.connect(roleHost, "host-1", "Mac mini", c.signIn("owner@example.com", roleHost, "host-1", "Mac mini"))
	controller := c.connect(roleController, "controller-1", "MacBook",
		c.signIn("owner@example.com", roleController, "controller-1", "MacBook"))
	expectDevicesEventually(t, controller,
		device{Role: roleController, InstallationID: "controller-1", Name: "MacBook", Online: true},
		device{Role: roleHost, InstallationID: "host-1", Name: "Mac mini", Online: true})

	intruder := c.connect(roleHost, "host-1", "Mac mini", "")
	expectClose(t, intruder, invalidDeviceCredential, 5*time.Second)
	// The signed-in host was not replaced and still takes sessions.
	startSession(t, host, controller)

	// After a password reset the controller holds no credential, but its installation still
	// belongs to the account until the owner removes it.
	if _, err := c.accounts.resetToTemporaryPassword(accountID); err != nil {
		t.Fatal(err)
	}
	c.signaling.signOutControllers(accountID)
	expectClose(t, controller, invalidDeviceCredential, time.Second)
	waitForDevices(t, c.signaling, func(devices []registeredDeviceSnapshot) bool {
		return len(devices) == 2 && !devices[0].Online
	})
	again := c.connect(roleController, "controller-1", "MacBook", "")
	expectClose(t, again, invalidDeviceCredential, 5*time.Second)
}

func TestSigningOutEndsASessionKeptForSignalingRecovery(t *testing.T) {
	c := newCredentialTest(t)
	accountID := c.account("owner@example.com")
	host := connectDevice(t, c.server.URL, roleHost, "host-1", "Mac mini",
		c.signIn("owner@example.com", roleHost, "host-1", "Mac mini"), true)
	controller := connectDevice(t, c.server.URL, roleController, "controller-1", "MacBook",
		c.signIn("owner@example.com", roleController, "controller-1", "MacBook"), true)
	expectDevicesEventually(t, controller,
		device{Role: roleController, InstallationID: "controller-1", Name: "MacBook", Online: true},
		device{Role: roleHost, InstallationID: "host-1", Name: "Mac mini", Online: true})
	id := startSession(t, host, controller)
	answer := sessionDescription{envelope: envelope{Type: typeAnswer}, SessionID: id, SDP: "answer"}
	send(t, controller, answer)
	expect(t, host, answer)
	send(t, controller, inputChannelReady{envelope: envelope{Type: typeInputChannelReady}, SessionID: id})
	requestSession(t, controller)
	expect(t, controller, sessionRejected{envelope: envelope{Type: typeSessionRejected}, Reason: reasonHostBusy})

	// The controller's signaling drops while its P2P session carries on.
	controller.CloseNow()
	waitForDevices(t, c.signaling, func(devices []registeredDeviceSnapshot) bool {
		return len(devices) == 2 && !devices[0].Online
	})
	c.signaling.mu.Lock()
	kept := len(c.signaling.devices[deviceID{role: roleHost, installationID: "host-1"}].sessions)
	c.signaling.mu.Unlock()
	if kept != 1 {
		t.Fatalf("host has %d sessions after the controller's signaling dropped; want the kept one", kept)
	}

	if _, err := c.accounts.resetToTemporaryPassword(accountID); err != nil {
		t.Fatal(err)
	}
	c.signaling.signOutControllers(accountID)
	ended := receiveType[sessionEnded](t, host, typeSessionEnded)
	if ended.SessionID != id || ended.Reason != reasonControllerDisconnected {
		t.Fatalf("host got %#v; want the kept session ended", ended)
	}
}

func TestConsolePasswordChangesSignOutTheAccountsControllers(t *testing.T) {
	c := newConsoleTest(t)
	c.signaling.accounts = c.store
	owner := c.signInOwner()
	code, _, _ := c.store.createInvite(0)
	friend, err := c.store.register("friend@example.com", "friend password", code)
	if err != nil {
		t.Fatal(err)
	}
	login := func(email, password string, role deviceRole, id, name string) *websocket.Conn {
		credential, _, err := c.store.login(email, password, deviceInfo{Role: role, InstallationID: id, Name: name})
		if err != nil {
			t.Fatal(err)
		}
		return connectDevice(t, c.server.URL, role, id, name, credential, false)
	}
	friendHost := login("friend@example.com", "friend password", roleHost, "host-friend", "Friend Mac mini")
	friendController := login("friend@example.com", "friend password", roleController, "controller-friend", "Friend MacBook")
	ownerController := login("owner@example.com", "owner password", roleController, "controller-owner", "Owner MacBook")
	expectDevicesEventually(t, friendController,
		device{Role: roleController, InstallationID: "controller-friend", Name: "Friend MacBook", Online: true},
		device{Role: roleHost, InstallationID: "host-friend", Name: "Friend Mac mini", Online: true})
	expectDevicesEventually(t, ownerController,
		device{Role: roleController, InstallationID: "controller-owner", Name: "Owner MacBook", Online: true})

	c.post(owner, "/admin/accounts/reset-password", url.Values{"accountId": {friend.ID}})
	expectClose(t, friendController, invalidDeviceCredential, time.Second)
	ctx, cancel := context.WithTimeout(t.Context(), 200*time.Millisecond)
	defer cancel()
	if _, _, err := friendHost.Read(ctx); !errors.Is(err, context.DeadlineExceeded) {
		t.Fatalf("the friend's host was disconnected by the reset: %v", err)
	}

	c.post(owner, "/admin/password", url.Values{"current": {"owner password"}, "password": {"new owner password"}})
	expectClose(t, ownerController, invalidDeviceCredential, time.Second)
}

func TestAnInstallationSignedInToAnotherAccountSeesOnlyThatAccount(t *testing.T) {
	c := newCredentialTest(t)
	ownerID := c.account("owner@example.com")
	c.account("friend@example.com")
	c.connect(roleHost, "host-owner", "Owner Mac mini", c.signIn("owner@example.com", roleHost, "host-owner", "Owner Mac mini"))
	c.connect(roleHost, "host-friend", "Friend Mac mini",
		c.signIn("friend@example.com", roleHost, "host-friend", "Friend Mac mini"))
	controller := c.connect(roleController, "controller-1", "MacBook",
		c.signIn("owner@example.com", roleController, "controller-1", "MacBook"))
	expectDevicesEventually(t, controller,
		device{Role: roleController, InstallationID: "controller-1", Name: "MacBook", Online: true},
		device{Role: roleHost, InstallationID: "host-owner", Name: "Owner Mac mini", Online: true})

	// A reset frees the controller's credential, so it can sign in to the friend's account.
	if _, err := c.accounts.resetToTemporaryPassword(ownerID); err != nil {
		t.Fatal(err)
	}
	c.signaling.signOutControllers(ownerID)
	expectClose(t, controller, invalidDeviceCredential, time.Second)
	moved := c.connect(roleController, "controller-1", "MacBook",
		c.signIn("friend@example.com", roleController, "controller-1", "MacBook"))
	expectDevicesEventually(t, moved,
		device{Role: roleController, InstallationID: "controller-1", Name: "MacBook", Online: true},
		device{Role: roleHost, InstallationID: "host-friend", Name: "Friend Mac mini", Online: true})
	send(t, moved, sessionRequest{envelope: envelope{Type: typeSessionRequest}, HostInstallationID: "host-owner"})
	if rejected := receiveType[sessionRejected](t, moved, typeSessionRejected); rejected.Reason != reasonHostDisconnected {
		t.Fatalf("request for the old account's host got %#v", rejected)
	}
}

func TestAnEndReportNamingAnotherAccountsDeviceIsIgnored(t *testing.T) {
	c := newCredentialTest(t)
	c.account("owner@example.com")
	c.account("friend@example.com")
	host := connectDevice(t, c.server.URL, roleHost, "host-owner", "Owner Mac mini",
		c.signIn("owner@example.com", roleHost, "host-owner", "Owner Mac mini"), true)
	friend := dialPeer(t, c.server)
	send(t, friend, map[string]any{
		"type": typeRegisterController, "installationId": "controller-friend", "name": "Friend MacBook",
		"deviceCredential": c.signIn("friend@example.com", roleController, "controller-friend", "Friend MacBook"),
		"sessionResume": map[string]any{
			"sessionId": "SESSION", "peerInstallationId": "host-owner", "endReason": reasonPeerEnded,
		},
	})
	expectDevicesEventually(t, friend,
		device{Role: roleController, InstallationID: "controller-friend", Name: "Friend MacBook", Online: true})
	ctx, cancel := context.WithTimeout(t.Context(), 200*time.Millisecond)
	defer cancel()
	if _, data, err := host.Read(ctx); !errors.Is(err, context.DeadlineExceeded) {
		t.Fatalf("the other account's host received %s (%v)", data, err)
	}
}
