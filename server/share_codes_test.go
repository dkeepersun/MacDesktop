package main

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/coder/websocket"
	"golang.org/x/crypto/bcrypt"
)

// shareTest is a credentialTest whose signaling offers share codes, with an owner whose host
// host-1 ("Mac mini") is signed in and registered.
type shareTest struct {
	*credentialTest
	ownerID        string
	hostCredential string
	host           *websocket.Conn
}

func newShareTest(t *testing.T) *shareTest {
	t.Helper()
	c := newCredentialTest(t)
	c.signaling.shareCodes = c.accounts
	s := &shareTest{credentialTest: c, ownerID: c.account("owner@example.com")}
	s.hostCredential = c.signIn("owner@example.com", roleHost, "host-1", "Mac mini")
	s.host = s.connectHost(s.hostCredential)
	if state := receiveType[shareCodeState](t, s.host, typeShareCodeState); state.CodeID != "" {
		t.Fatalf("a new host has share code %q", state.CodeID)
	}
	return s
}

// connectHost registers host-1 as a host that offers share codes, so it is told about its code.
func (s *shareTest) connectHost(credential string) *websocket.Conn {
	s.t.Helper()
	connection := dialPeer(s.t, s.server)
	send(s.t, connection, map[string]any{
		"type": typeRegisterHost, "installationId": "host-1", "name": "Mac mini",
		"deviceCredential": credential, "supportsShareCodes": true,
	})
	return connection
}

// createCode asks the host for a new share code and returns it with its ID.
func (s *shareTest) createCode(host *websocket.Conn) shareCode {
	s.t.Helper()
	send(s.t, host, map[string]any{"type": typeCreateShareCode})
	created := receiveType[shareCode](s.t, host, typeShareCode)
	if created.CodeID == "" || len(created.Code) != len("XXXX-XXXX-XXXX") {
		s.t.Fatalf("created share code %#v", created)
	}
	return created
}

// connectGuest registers a controller without an account, with a share code.
func (s *shareTest) connectGuest(installationID, code string) *websocket.Conn {
	s.t.Helper()
	connection := dialPeer(s.t, s.server)
	send(s.t, connection, map[string]any{
		"type": typeRegisterController, "installationId": installationID, "name": "Guest MacBook",
		"shareCode": code, "sessionResume": map[string]any{},
	})
	return connection
}

func expectCloseReason(t *testing.T, connection *websocket.Conn, status websocket.StatusCode, reason string) {
	t.Helper()
	ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
	defer cancel()
	for {
		_, _, err := connection.Read(ctx)
		if err == nil {
			continue // device lists and session notices sent before the close
		}
		var closed websocket.CloseError
		if !errors.As(err, &closed) || closed.Code != status || closed.Reason != reason {
			t.Fatalf("closed with %v; want %d %q", err, status, reason)
		}
		return
	}
}

var guestSeesHost = device{Role: roleHost, InstallationID: "host-1", Name: "Mac mini", Online: true}

func TestShareCodesAreRandomAndTypedForgivingly(t *testing.T) {
	seen := make(map[string]bool)
	for range 64 {
		code := newShareCode()
		if len(code) != shareCodeLength || strings.Trim(code, shareCodeAlphabet) != "" || seen[code] {
			t.Fatalf("share code %q", code)
		}
		seen[code] = true
	}
	for input, want := range map[string]string{
		"ABCD-EFGH-JKMN":   "ABCDEFGHJKMN",
		"abcd efgh jkmn":   "ABCDEFGHJKMN",
		"o1il-2345-6789":   "011123456789",
		" 0000-0000-0000 ": "000000000000",
	} {
		if got, ok := normalizeShareCode(input); !ok || got != want {
			t.Errorf("normalizeShareCode(%q) = %q, %t; want %q", input, got, ok, want)
		}
	}
	for _, input := range []string{"", "ABCD-EFGH-JKM", "ABCD-EFGH-JKMNP", "ABCD-EFGH-JKMU", "ABCD_EFGH_JKMN"} {
		if got, ok := normalizeShareCode(input); ok {
			t.Errorf("normalizeShareCode(%q) = %q; want it refused", input, got)
		}
	}
}

func TestAShareCodeLetsAControllerWithoutAnAccountSeeAndControlOnlyItsHost(t *testing.T) {
	s := newShareTest(t)
	s.connect(roleHost, "host-2", "Office iMac", s.signIn("owner@example.com", roleHost, "host-2", "Office iMac"))
	owner := s.connect(roleController, "controller-owner", "Owner MacBook",
		s.signIn("owner@example.com", roleController, "controller-owner", "Owner MacBook"))
	ownerDevices := []device{
		{Role: roleController, InstallationID: "controller-owner", Name: "Owner MacBook", Online: true},
		guestSeesHost,
		{Role: roleHost, InstallationID: "host-2", Name: "Office iMac", Online: true},
	}
	expectDevicesEventually(t, owner, ownerDevices...)
	code := s.createCode(s.host)

	guest := s.connectGuest("guest-1", strings.ToLower(code.Code))
	expectDevicesEventually(t, guest, guestSeesHost)
	// The owner's list does not show the guest.
	expectDevicesEventually(t, owner, ownerDevices...)

	send(t, guest, sessionRequest{envelope: envelope{Type: typeSessionRequest}, HostInstallationID: "host-2"})
	if rejected := receiveType[sessionRejected](t, guest, typeSessionRejected); rejected.Reason != reasonHostDisconnected {
		t.Fatalf("a request for another host of the account got %#v", rejected)
	}
	requestSession(t, guest)
	started := receiveType[sessionStarted](t, guest, typeSessionStarted)
	atHost := receiveType[sessionStarted](t, s.host, typeSessionStarted)
	if atHost.SessionID != started.SessionID || atHost.ControllerName != "Guest MacBook（通过分享码）" {
		t.Fatalf("the host got %#v", atHost)
	}
	if sessions := s.signaling.adminSnapshot().Sessions; len(sessions) != 1 ||
		sessions[0].ControllerName != "Guest MacBook（通过分享码）" {
		t.Fatalf("the admin console shows %#v", sessions)
	}
	if devices := s.accounts.credentialedDevices(); len(devices) != 3 {
		t.Fatalf("the guest got a device credential: %#v", devices)
	}
}

func TestReplacingTheShareCodeDisconnectsItsControllersAndRetiresTheOldCode(t *testing.T) {
	s := newShareTest(t)
	old := s.createCode(s.host)
	guest := s.connectGuest("guest-1", old.Code)
	expectDevicesEventually(t, guest, guestSeesHost)
	requestSession(t, guest)
	started := receiveType[sessionStarted](t, guest, typeSessionStarted)
	receiveType[sessionStarted](t, s.host, typeSessionStarted)

	replaced := s.createCode(s.host)
	if replaced.Code == old.Code || replaced.CodeID == old.CodeID {
		t.Fatalf("the replacement %#v repeats %#v", replaced, old)
	}
	expectCloseReason(t, guest, shareCodeEnded, shareCodeReplacedReason)
	ended := receiveType[sessionEnded](t, s.host, typeSessionEnded)
	if ended.SessionID != started.SessionID || ended.Reason != reasonControllerDisconnected {
		t.Fatalf("the host got %#v", ended)
	}

	expectCloseReason(t, s.connectGuest("guest-1", old.Code), shareCodeEnded, shareCodeRejectedReason)
	again := s.connectGuest("guest-1", replaced.Code)
	expectDevicesEventually(t, again, guestSeesHost)
}

func TestShareCodesSurviveARestartAndAreStoredOnlyAsDigests(t *testing.T) {
	dir := t.TempDir()
	accounts, err := openAccountStore(dir)
	if err != nil {
		t.Fatal(err)
	}
	accounts.passwordCost = bcrypt.MinCost
	if _, err := accounts.createAccount("owner@example.com", "correct horse battery"); err != nil {
		t.Fatal(err)
	}
	credential, _, err := accounts.login("owner@example.com", "correct horse battery",
		deviceInfo{Role: roleHost, InstallationID: "host-1", Name: "Mac mini"})
	if err != nil {
		t.Fatal(err)
	}
	code, codeID, err := accounts.createShareCode("host-1", digest(credential))
	if err != nil {
		t.Fatal(err)
	}
	saved, err := os.ReadFile(filepath.Join(dir, shareCodeFilename))
	if err != nil {
		t.Fatal(err)
	}
	normalized, _ := normalizeShareCode(code)
	if strings.Contains(string(saved), normalized) || strings.Contains(string(saved), code) {
		t.Fatalf("share-codes.json holds the code: %s", saved)
	}
	if info, err := os.Stat(filepath.Join(dir, shareCodeFilename)); err != nil || info.Mode().Perm() != 0o600 {
		t.Fatalf("share-codes.json: %v, %v", info, err)
	}

	restarted, err := openAccountStore(dir)
	if err != nil {
		t.Fatal(err)
	}
	if got := restarted.shareCodeID("host-1", digest(credential)); got != codeID {
		t.Fatalf("after a restart the code ID is %q; want %q", got, codeID)
	}
	admitted, err := restarted.admitShareCode(code, "address:192.0.2.1")
	if err != nil || admitted.HostInstallationID != "host-1" || admitted.CodeID != codeID {
		t.Fatalf("after a restart the code admits %#v, %v", admitted, err)
	}
}

func TestAHostLearnsItsCurrentShareCodeWhenItRegisters(t *testing.T) {
	s := newShareTest(t)
	created := s.createCode(s.host)
	s.host.Close(websocket.StatusNormalClosure, "")
	if state := receiveType[shareCodeState](t, s.connectHost(s.hostCredential), typeShareCodeState); state.CodeID != created.CodeID {
		t.Fatalf("the host was told %#v; want code %q", state, created.CodeID)
	}
	// Hosts that do not offer share codes are not told: their next message is the session start.
	older := s.connect(roleHost, "host-2", "Office iMac", s.signIn("owner@example.com", roleHost, "host-2", "Office iMac"))
	owner := s.connect(roleController, "controller-owner", "Owner MacBook",
		s.signIn("owner@example.com", roleController, "controller-owner", "Owner MacBook"))
	expectDevicesEventually(t, owner,
		device{Role: roleController, InstallationID: "controller-owner", Name: "Owner MacBook", Online: true},
		guestSeesHost,
		device{Role: roleHost, InstallationID: "host-2", Name: "Office iMac", Online: true})
	send(t, owner, sessionRequest{envelope: envelope{Type: typeSessionRequest}, HostInstallationID: "host-2"})
	if first := receive[envelope](t, older); first.Type != typeSessionStarted {
		t.Fatalf("a host that does not offer share codes first received %q", first.Type)
	}
}

func TestWrongShareCodesCountAgainstTheAddressLikeFailedSignIns(t *testing.T) {
	s := newShareTest(t)
	code := s.createCode(s.host)
	for range maxFailuresPerAddress {
		if _, err := s.accounts.admitShareCode("ABCD-EFGH-JKMN", "address:192.0.2.1"); err != errShareCodeRejected {
			t.Fatalf("a wrong code: %v", err)
		}
	}
	if _, err := s.accounts.admitShareCode(code.Code, "address:192.0.2.1"); err != errTooManyShareCodeAttempts {
		t.Fatalf("the right code after %d wrong ones: %v", maxFailuresPerAddress, err)
	}
	if _, err := s.accounts.admitShareCode(code.Code, "address:192.0.2.2"); err != nil {
		t.Fatalf("another address: %v", err)
	}
	// Over signaling, the test server's 127.0.0.1 locks out the same way.
	for range maxFailuresPerAddress {
		s.accounts.admitShareCode("ABCD-EFGH-JKMN", "address:127.0.0.1")
	}
	expectCloseReason(t, s.connectGuest("guest-1", code.Code), shareCodeEnded, shareCodeAttemptsReason)
}

func TestAShareCodeStopsWorkingWhenItsHostIsRemoved(t *testing.T) {
	s := newShareTest(t)
	code := s.createCode(s.host)
	guest := s.connectGuest("guest-1", code.Code)
	expectDevicesEventually(t, guest, guestSeesHost)
	dropped, revoked, err := s.signaling.dropDevice(deviceID{role: roleHost, installationID: "host-1"},
		func() (bool, error) { return s.accounts.removeDevice(roleHost, "host-1") })
	if err != nil || !dropped || !revoked {
		t.Fatalf("drop host = %t, %t, %v", dropped, revoked, err)
	}
	expectCloseReason(t, guest, shareCodeEnded, shareHostRemovedReason)
	expectCloseReason(t, s.connectGuest("guest-1", code.Code), shareCodeEnded, shareCodeRejectedReason)
}

func TestTheAdminDisconnectsAShareCodeControllerSoItForgetsTheCode(t *testing.T) {
	s := newShareTest(t)
	code := s.createCode(s.host)
	guest := s.connectGuest("guest-1", code.Code)
	expectDevicesEventually(t, guest, guestSeesHost)
	dropped, revoked, err := s.signaling.dropDevice(deviceID{role: roleController, installationID: "guest-1"},
		func() (bool, error) { return s.accounts.removeDevice(roleController, "guest-1") })
	if err != nil || !dropped || revoked {
		t.Fatalf("drop the guest = %t, %t, %v", dropped, revoked, err)
	}
	expectCloseReason(t, guest, shareCodeEnded, shareRemovedByAdminReason)
}

func TestAShareCodeStopsWorkingWhenItsUserIsDeleted(t *testing.T) {
	s := newShareTest(t)
	code := s.createCode(s.host)
	guest := s.connectGuest("guest-1", code.Code)
	expectDevicesEventually(t, guest, guestSeesHost)
	if err := s.signaling.dropAccount(s.ownerID, func() error { return s.accounts.deleteAccount(s.ownerID) }); err != nil {
		t.Fatal(err)
	}
	expectCloseReason(t, guest, shareCodeEnded, shareUserDeletedReason)
	expectCloseReason(t, s.connectGuest("guest-1", code.Code), shareCodeEnded, shareCodeRejectedReason)
}

func TestAShareCodeStopsWorkingWhenItsHostSignsInAgain(t *testing.T) {
	s := newShareTest(t)
	code := s.createCode(s.host)
	guest := s.connectGuest("guest-1", code.Code)
	expectDevicesEventually(t, guest, guestSeesHost)
	credential := s.signIn("owner@example.com", roleHost, "host-1", "Mac mini")
	if state := receiveType[shareCodeState](t, s.connectHost(credential), typeShareCodeState); state.CodeID != "" {
		t.Fatalf("after signing in again the host still has %q", state.CodeID)
	}
	expectCloseReason(t, guest, shareCodeEnded, shareHostSignedInReason)
	expectCloseReason(t, s.connectGuest("guest-1", code.Code), shareCodeEnded, shareCodeRejectedReason)
}

func TestAPasswordResetKeepsTheShareCodeControllers(t *testing.T) {
	s := newShareTest(t)
	code := s.createCode(s.host)
	guest := s.connectGuest("guest-1", code.Code)
	expectDevicesEventually(t, guest, guestSeesHost)
	owner := s.connect(roleController, "controller-owner", "Owner MacBook",
		s.signIn("owner@example.com", roleController, "controller-owner", "Owner MacBook"))
	if err := s.accounts.resetPassword(s.ownerID, "another password"); err != nil {
		t.Fatal(err)
	}
	s.signaling.signOutControllers(s.ownerID)
	expectClose(t, owner, invalidDeviceCredential, 5*time.Second)
	requestSession(t, guest)
	receiveType[sessionStarted](t, guest, typeSessionStarted)
}

func TestShareCodeRegistrationsAreOnlyForControllersAndAreNotSaved(t *testing.T) {
	s := newShareTest(t)
	code := s.createCode(s.host)
	for name, message := range map[string]map[string]any{
		"a host with a share code": {"type": typeRegisterHost, "installationId": "host-2", "name": "iMac", "shareCode": code.Code},
		"a share code and a credential": {"type": typeRegisterController, "installationId": "guest-1", "name": "MacBook",
			"shareCode": code.Code, "deviceCredential": s.hostCredential},
	} {
		connection := dialPeer(t, s.server)
		send(t, connection, message)
		t.Run(name, func(t *testing.T) { expectClose(t, connection, websocket.StatusPolicyViolation, 5*time.Second) })
	}
	// A controller asking for a share code is refused too: only hosts create them.
	owner := s.connect(roleController, "controller-owner", "Owner MacBook",
		s.signIn("owner@example.com", roleController, "controller-owner", "Owner MacBook"))
	send(t, owner, map[string]any{"type": typeCreateShareCode})
	expectClose(t, owner, websocket.StatusPolicyViolation, 5*time.Second)

	// Save the registry from now on; the server is already running, so load it under the lock.
	dir := t.TempDir()
	s.signaling.mu.Lock()
	err := s.signaling.loadDeviceRegistry(dir)
	s.signaling.mu.Unlock()
	if err != nil {
		t.Fatal(err)
	}
	guest := s.connectGuest("guest-1", code.Code)
	expectDevicesEventually(t, guest, guestSeesHost)
	saved, err := os.ReadFile(filepath.Join(dir, deviceRegistryFilename))
	if err != nil || !strings.Contains(string(saved), "controller-owner") {
		t.Fatalf("devices.json: %s, %v", saved, err)
	}
	if strings.Contains(string(saved), "guest-1") {
		t.Fatalf("devices.json holds the share-code controller: %s", saved)
	}
}

func TestAGoServiceWithoutShareCodesRefusesThem(t *testing.T) {
	c := newCredentialTest(t)
	connection := dialPeer(t, c.server)
	send(t, connection, map[string]any{
		"type": typeRegisterController, "installationId": "guest-1", "name": "MacBook", "shareCode": "ABCD-EFGH-JKMN",
	})
	expectCloseReason(t, connection, shareCodeEnded, shareCodeRejectedReason)
}

func TestAShareCodeFileThatDoesNotDecodeStopsTheStart(t *testing.T) {
	for name, contents := range map[string]string{
		"an unknown field": `[{"hostInstallationId":"host-1","hostCredentialDigest":"` + digest("a") +
			`","codeDigest":"` + digest("b") + `","codeId":"x","createdAt":"2026-11-29T00:00:00Z","code":"ABC"}]`,
		"two codes for one host": `[{"hostInstallationId":"host-1","hostCredentialDigest":"` + digest("a") +
			`","codeDigest":"` + digest("b") + `","codeId":"x","createdAt":"2026-11-29T00:00:00Z"},` +
			`{"hostInstallationId":"host-1","hostCredentialDigest":"` + digest("a") +
			`","codeDigest":"` + digest("c") + `","codeId":"y","createdAt":"2026-11-29T00:00:00Z"}]`,
		"not a digest": `[{"hostInstallationId":"host-1","hostCredentialDigest":"ABC","codeDigest":"` + digest("b") +
			`","codeId":"x","createdAt":"2026-11-29T00:00:00Z"}]`,
	} {
		t.Run(name, func(t *testing.T) {
			dir := t.TempDir()
			if err := os.WriteFile(filepath.Join(dir, shareCodeFilename), []byte(contents), 0o600); err != nil {
				t.Fatal(err)
			}
			if _, err := openAccountStore(dir); err == nil {
				t.Fatal("opened")
			}
		})
	}
}
