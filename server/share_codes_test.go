package main

import (
	"context"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"testing"
	"time"

	"github.com/coder/websocket"
	"golang.org/x/crypto/bcrypt"
)

// shareTest is a credentialTest whose signaling offers share codes. The owner's host host-1 ("Mac
// mini") is signed in and registered; guest@example.com is another account, whose controllers borrow
// it with its share code.
type shareTest struct {
	*credentialTest
	ownerID        string
	guestID        string
	hostCredential string
	host           *websocket.Conn
}

func newShareTest(t *testing.T) *shareTest {
	t.Helper()
	return newConfiguredShareTest(t, nil)
}

// newConfiguredShareTest runs configure on the signaling and the account store before the server starts.
func newConfiguredShareTest(t *testing.T, configure func(*signaling, *accountStore)) *shareTest {
	t.Helper()
	c := newConfiguredCredentialTest(t, func(signaling *signaling, accounts *accountStore) {
		signaling.shareCodes = accounts
		if configure != nil {
			configure(signaling, accounts)
		}
	})
	s := &shareTest{credentialTest: c, ownerID: c.account("owner@example.com"), guestID: c.account("guest@example.com")}
	s.hostCredential = c.signIn("owner@example.com", roleHost, "host-1", "Mac mini")
	s.host = s.connectHost(s.hostCredential)
	if state := receiveType[shareCodeState](t, s.host, typeShareCodeState); state.CodeID != "" {
		t.Fatalf("a new host has share code %q", state.CodeID)
	}
	return s
}

// connectHost registers host-1, which is then told about its code.
func (s *shareTest) connectHost(credential string) *websocket.Conn {
	s.t.Helper()
	connection := dialPeer(s.t, s.server)
	send(s.t, connection, map[string]any{
		"type": typeRegisterHost, "installationId": "host-1", "name": "Mac mini",
		"deviceCredential": credential,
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

// connectGuest signs a controller in to guest@example.com and registers it, and waits for its first
// device list: only itself.
func (s *shareTest) connectGuest(installationID string) *websocket.Conn {
	s.t.Helper()
	credential := s.signIn("guest@example.com", roleController, installationID, "Guest MacBook")
	connection := dialPeer(s.t, s.server)
	send(s.t, connection, map[string]any{
		"type": typeRegisterController, "installationId": installationID, "name": "Guest MacBook",
		"deviceCredential": credential, "sessionResume": map[string]any{},
	})
	expectDevicesContaining(s.t, connection, guestSelf(installationID))
	return connection
}

// expectDevicesContaining skips device lists until one holds want, and returns it.
func expectDevicesContaining(t *testing.T, connection *websocket.Conn, want device) []device {
	t.Helper()
	for range 8 {
		list := receiveType[deviceList](t, connection, typeDeviceList)
		for _, d := range list.Devices {
			if reflect.DeepEqual(d, want) {
				return list.Devices
			}
		}
	}
	t.Fatalf("no device list held %#v", want)
	panic("unreachable")
}

// useCode sends a share code on a signed-in controller's connection and returns the answer's type.
func (s *shareTest) useCode(controller *websocket.Conn, code string) envelope {
	s.t.Helper()
	send(s.t, controller, map[string]any{"type": typeUseShareCode, "code": code})
	for range 8 {
		answer := receive[envelope](s.t, controller)
		if answer.Type == typeShareCodeAccepted || answer.Type == typeShareCodeRejected {
			return answer
		}
	}
	s.t.Fatal("no answer to useShareCode")
	panic("unreachable")
}

// expectRejected sends a share code and expects shareCodeRejected with reason; the connection stays.
func (s *shareTest) expectRejected(controller *websocket.Conn, code, reason string) {
	s.t.Helper()
	send(s.t, controller, map[string]any{"type": typeUseShareCode, "code": code})
	if rejected := receiveType[shareCodeRejected](s.t, controller, typeShareCodeRejected); rejected.Reason != reason || rejected.Code != code {
		s.t.Fatalf("rejected %#v; want reason %q", rejected, reason)
	}
}

// borrow signs a guest controller in and adds host-1 with code; its list then holds host-1, shared.
func (s *shareTest) borrow(installationID, code string) *websocket.Conn {
	s.t.Helper()
	guest := s.connectGuest(installationID)
	send(s.t, guest, map[string]any{"type": typeUseShareCode, "code": code})
	if accepted := receiveType[shareCodeAccepted](s.t, guest, typeShareCodeAccepted); accepted.HostInstallationID != "host-1" || accepted.Code != code {
		s.t.Fatalf("accepted %#v", accepted)
	}
	expectDevicesContaining(s.t, guest, sharedHostOne)
	return guest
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

// expectRevoked waits for the controller to lose host-1 with reason, and its list to drop it.
func expectRevoked(t *testing.T, guest *websocket.Conn, installationID, reason string) {
	t.Helper()
	revoked := receiveType[shareCodeRevoked](t, guest, typeShareCodeRevoked)
	if revoked.HostInstallationID != "host-1" || revoked.Reason != reason {
		t.Fatalf("revoked %#v; want host-1 and %q", revoked, reason)
	}
	expectDevicesEventually(t, guest, guestSelf(installationID))
}

func guestSelf(installationID string) device {
	return device{Role: roleController, InstallationID: installationID, Name: "Guest MacBook", Online: true}
}

var (
	hostOne       = device{Role: roleHost, InstallationID: "host-1", Name: "Mac mini", Online: true}
	sharedHostOne = device{Role: roleHost, InstallationID: "host-1", Name: "Mac mini", Online: true, Shared: true}
)

const guestLabel = "Guest MacBook（guest@example.com，通过分享码）"

// startGuestSession starts a session between a borrowing controller and host-1.
func (s *shareTest) startGuestSession(guest *websocket.Conn, host *websocket.Conn) string {
	s.t.Helper()
	requestSession(s.t, guest)
	started := receiveType[sessionStarted](s.t, guest, typeSessionStarted)
	atHost := receiveType[sessionStarted](s.t, host, typeSessionStarted)
	if atHost.SessionID != started.SessionID {
		s.t.Fatalf("host started %q; controller started %q", atHost.SessionID, started.SessionID)
	}
	return started.SessionID
}

// expectSharedSessionEnded checks that both ends were told the session ended.
func expectSharedSessionEnded(t *testing.T, guest, host *websocket.Conn, sessionID string) {
	t.Helper()
	if ended := receiveType[sessionEnded](t, host, typeSessionEnded); ended.SessionID != sessionID || ended.Reason != reasonControllerDisconnected {
		t.Fatalf("the host got %#v", ended)
	}
	if guest != nil {
		if ended := receiveType[sessionEnded](t, guest, typeSessionEnded); ended.SessionID != sessionID || ended.Reason != reasonHostDisconnected {
			t.Fatalf("the guest got %#v", ended)
		}
	}
}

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
	// Every host is told, also one without a code yet (DKS-593: hosts no longer say they offer share codes).
	other := s.connect(roleHost, "host-2", "Office iMac", s.signIn("owner@example.com", roleHost, "host-2", "Office iMac"))
	if state := receive[shareCodeState](t, other); state.Type != typeShareCodeState || state.CodeID != "" {
		t.Fatalf("a host without a code was first told %#v; want a shareCodeState without a code", state)
	}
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

func TestARegistrationWithOnlyAShareCodeIsToldToSignIn(t *testing.T) {
	s := newShareTest(t)
	code := s.createCode(s.host)
	connection := dialPeer(t, s.server)
	send(t, connection, map[string]any{
		"type": typeRegisterController, "installationId": "guest-1", "name": "Guest MacBook", "shareCode": code.Code,
	})
	expectCloseReason(t, connection, upgradeRequired, signInRequiredReason)
}

func TestASignedInControllerAddsOnlyTheHostOfItsShareCode(t *testing.T) {
	s := newShareTest(t)
	s.connect(roleHost, "host-2", "Office iMac", s.signIn("owner@example.com", roleHost, "host-2", "Office iMac"))
	owner := s.connect(roleController, "controller-owner", "Owner MacBook",
		s.signIn("owner@example.com", roleController, "controller-owner", "Owner MacBook"))
	ownerDevices := []device{
		{Role: roleController, InstallationID: "controller-owner", Name: "Owner MacBook", Online: true},
		hostOne,
		{Role: roleHost, InstallationID: "host-2", Name: "Office iMac", Online: true},
	}
	expectDevicesEventually(t, owner, ownerDevices...)
	code := s.createCode(s.host)

	// Before the code, the guest sees only its own account; it cannot reach the owner's host.
	guest := s.connectGuest("guest-1")
	requestSession(t, guest)
	if rejected := receiveType[sessionRejected](t, guest, typeSessionRejected); rejected.Reason != reasonHostDisconnected {
		t.Fatalf("a request before the code got %#v", rejected)
	}
	send(t, guest, map[string]any{"type": typeUseShareCode, "code": strings.ToLower(code.Code)})
	if accepted := receiveType[shareCodeAccepted](t, guest, typeShareCodeAccepted); accepted.HostInstallationID != "host-1" {
		t.Fatalf("accepted %#v", accepted)
	}
	expectDevicesEventually(t, guest, guestSelf("guest-1"), sharedHostOne)
	// The owner's account does not see the guest.
	s.signaling.mu.Lock()
	ownerSees := s.signaling.accountDeviceList(s.ownerID)
	s.signaling.mu.Unlock()
	if !reflect.DeepEqual(ownerSees, ownerDevices) {
		t.Fatalf("the owner's account sees %#v", ownerSees)
	}

	send(t, guest, sessionRequest{envelope: envelope{Type: typeSessionRequest}, HostInstallationID: "host-2"})
	if rejected := receiveType[sessionRejected](t, guest, typeSessionRejected); rejected.Reason != reasonHostDisconnected {
		t.Fatalf("a request for another host of the account got %#v", rejected)
	}
	requestSession(t, guest)
	started := receiveType[sessionStarted](t, guest, typeSessionStarted)
	atHost := receiveType[sessionStarted](t, s.host, typeSessionStarted)
	if atHost.SessionID != started.SessionID || atHost.ControllerName != guestLabel {
		t.Fatalf("the host got %#v", atHost)
	}
	if sessions := s.signaling.adminSnapshot().Sessions; len(sessions) != 1 || sessions[0].ControllerName != guestLabel {
		t.Fatalf("the admin console shows %#v", sessions)
	}
}

func TestShareCodeSessionShowsACleanBoundedControllerNameWithItsAccount(t *testing.T) {
	s := newShareTest(t)
	code := s.createCode(s.host)
	credential := s.signIn("guest@example.com", roleController, "guest-1", "Guest MacBook")
	name := "控制端\n\u202e\u2067\u200d\u200c\U000e0073" + strings.Repeat("界", 1024)
	guest := s.connect(roleController, "guest-1", name, credential)
	registered := receiveType[deviceList](t, guest, typeDeviceList)

	if answer := s.useCode(guest, code.Code); answer.Type != typeShareCodeAccepted {
		t.Fatalf("useShareCode returned %s", answer.Type)
	}
	requestSession(t, guest)
	atHost := receiveType[sessionStarted](t, s.host, typeSessionStarted)
	// After replacement, 80 copies of 界 fit, leaving one byte before the 256-byte limit.
	wantName := "控制端??????" + strings.Repeat("界", 80)
	wantLabel := wantName + "（guest@example.com，通过分享码）"
	if got := atHost.ControllerName; got != wantLabel {
		t.Fatalf("host received controllerName starting with %.24q (%d bytes); want %q", got, len(got), wantLabel)
	}
	if len(registered.Devices) != 1 || registered.Devices[0].Name != wantName {
		t.Fatal("controller's device list did not show the cleaned and truncated name")
	}
}

func TestAWrongShareCodeIsRejectedWithoutDisconnecting(t *testing.T) {
	s := newShareTest(t)
	code := s.createCode(s.host)
	guest := s.connectGuest("guest-1")
	s.expectRejected(guest, "ABCD-EFGH-JKMN", shareCodeRejectedReason)
	s.expectRejected(guest, "not a code", shareCodeRejectedReason)
	if answer := s.useCode(guest, code.Code); answer.Type != typeShareCodeAccepted {
		t.Fatalf("the right code after wrong ones: %q", answer.Type)
	}
}

func TestWrongShareCodesCountAgainstTheAccountAndTheAddress(t *testing.T) {
	s := newShareTest(t)
	code := s.createCode(s.host)
	guest := s.connectGuest("guest-1")
	for range maxFailuresPerAccount {
		s.expectRejected(guest, "ABCD-EFGH-JKMN", shareCodeRejectedReason)
	}
	s.expectRejected(guest, code.Code, shareCodeAttemptsReason)
	if _, err := s.accounts.admitShareCode(code.Code, "address:192.0.2.9", "account:other|address:192.0.2.9"); err != nil {
		t.Fatalf("another account elsewhere: %v", err)
	}
}

func TestReplacingTheShareCodeTakesTheHostAwayAndEndsTheSession(t *testing.T) {
	s := newShareTest(t)
	old := s.createCode(s.host)
	guest := s.borrow("guest-1", old.Code)
	id := s.startGuestSession(guest, s.host)

	replaced := s.createCode(s.host)
	expectSharedSessionEnded(t, guest, s.host, id)
	expectRevoked(t, guest, "guest-1", shareCodeReplacedReason)
	// The guest stays connected: the old code is refused, the new one works.
	s.expectRejected(guest, old.Code, shareCodeRejectedReason)
	if answer := s.useCode(guest, replaced.Code); answer.Type != typeShareCodeAccepted {
		t.Fatalf("the new code: %q", answer.Type)
	}
}

func TestTheHostSigningOutTakesItAwayFromItsGuests(t *testing.T) {
	s := newShareTest(t)
	code := s.createCode(s.host)
	guest := s.borrow("guest-1", code.Code)
	// The host sends it as the final message before it closes signaling.
	send(t, s.host, map[string]any{"type": typeDeleteShareCode})
	expectRevoked(t, guest, "guest-1", shareHostSignedOutReason)
	s.expectRejected(guest, code.Code, shareCodeRejectedReason)
	if id := s.accounts.shareCodeID("host-1", digest(s.hostCredential)); id != "" {
		t.Fatalf("the code %q is still stored", id)
	}
}

func TestTheHostSigningInAgainTakesItAwayFromItsGuests(t *testing.T) {
	s := newShareTest(t)
	code := s.createCode(s.host)
	guest := s.borrow("guest-1", code.Code)
	credential := s.signIn("owner@example.com", roleHost, "host-1", "Mac mini")
	if state := receiveType[shareCodeState](t, s.connectHost(credential), typeShareCodeState); state.CodeID != "" {
		t.Fatalf("after signing in again the host still has %q", state.CodeID)
	}
	expectRevoked(t, guest, "guest-1", shareHostSignedInReason)
	s.expectRejected(guest, code.Code, shareCodeRejectedReason)
}

func TestRemovingTheHostTakesItAwayFromItsGuests(t *testing.T) {
	s := newShareTest(t)
	code := s.createCode(s.host)
	guest := s.borrow("guest-1", code.Code)
	id := s.startGuestSession(guest, s.host)
	dropped, revoked, err := s.signaling.dropDevice(deviceID{role: roleHost, installationID: "host-1"},
		func() (bool, error) { return s.accounts.removeDevice(roleHost, "host-1") })
	if err != nil || !dropped || !revoked {
		t.Fatalf("drop host = %t, %t, %v", dropped, revoked, err)
	}
	if ended := receiveType[sessionEnded](t, guest, typeSessionEnded); ended.SessionID != id {
		t.Fatalf("the guest got %#v", ended)
	}
	if revoked := receiveType[shareCodeRevoked](t, guest, typeShareCodeRevoked); revoked.Reason != shareHostRemovedReason {
		t.Fatalf("revoked %#v", revoked)
	}
	s.expectRejected(guest, code.Code, shareCodeRejectedReason)
}

func TestDeletingTheHostsUserTakesItAwayFromItsGuests(t *testing.T) {
	s := newShareTest(t)
	code := s.createCode(s.host)
	guest := s.borrow("guest-1", code.Code)
	if err := s.signaling.dropAccount(s.ownerID, func() error { return s.accounts.deleteAccount(s.ownerID) }); err != nil {
		t.Fatal(err)
	}
	expectRevoked(t, guest, "guest-1", shareUserDeletedReason)
	s.expectRejected(guest, code.Code, shareCodeRejectedReason)
}

func TestDeletingTheGuestsUserDropsItsControllerButNotTheHost(t *testing.T) {
	s := newShareTest(t)
	code := s.createCode(s.host)
	guest := s.borrow("guest-1", code.Code)
	id := s.startGuestSession(guest, s.host)
	if err := s.signaling.dropAccount(s.guestID, func() error { return s.accounts.deleteAccount(s.guestID) }); err != nil {
		t.Fatal(err)
	}
	expectClose(t, guest, deviceRemoved, 5*time.Second)
	if ended := receiveType[sessionEnded](t, s.host, typeSessionEnded); ended.SessionID != id {
		t.Fatalf("the host got %#v", ended)
	}
	if s.accounts.shareCodeID("host-1", digest(s.hostCredential)) != code.CodeID {
		t.Fatal("deleting the guest's user changed the host's share code")
	}
}

func TestAGuestThatLeavesSignalingEndsItsSharedSessionAndSendsItsCodeAgain(t *testing.T) {
	s := newShareTest(t)
	// A host that resumes sessions: an account controller's interrupted session would wait for it.
	s.host.Close(websocket.StatusNormalClosure, "")
	host := dialPeer(t, s.server)
	send(t, host, map[string]any{
		"type": typeRegisterHost, "installationId": "host-1", "name": "Mac mini",
		"deviceCredential": s.hostCredential, "sessionResume": map[string]any{},
	})
	receiveType[shareCodeState](t, host, typeShareCodeState)
	code := s.createCode(host)
	guest := s.borrow("guest-1", code.Code)
	id := s.startGuestSession(guest, host)
	open := true
	send(t, guest, inputChannelReady{envelope: envelope{Type: typeInputChannelReady}, SessionID: id, Open: &open})
	send(t, host, inputChannelReady{envelope: envelope{Type: typeInputChannelReady}, SessionID: id, Open: &open})
	// The signaling drops while P2P would carry on: the host is told at once, so no shared session
	// outlives what the Go service can end when the code is replaced.
	guest.CloseNow()
	if ended := receiveType[sessionEnded](t, host, typeSessionEnded); ended.SessionID != id {
		t.Fatalf("the host got %#v", ended)
	}
	// Reconnected, it sees only its own account until it sends the code again.
	again := s.connectGuest("guest-1")
	if answer := s.useCode(again, code.Code); answer.Type != typeShareCodeAccepted {
		t.Fatalf("the code again: %q", answer.Type)
	}
	expectDevicesEventually(t, again, guestSelf("guest-1"), sharedHostOne)
}

func TestAShareCodeAdmitsAtMostFourControllersOfOtherAccounts(t *testing.T) {
	s := newShareTest(t)
	code := s.createCode(s.host)
	var guests []*websocket.Conn
	for i := range maxShareControllersPerHost {
		guests = append(guests, s.borrow(fmt.Sprintf("guest-%d", i), code.Code))
	}
	extra := s.connectGuest("guest-extra")
	s.expectRejected(extra, code.Code, shareHostFullReason)
	// The owner's own controllers do not count, and the same guest asking again is fine.
	if answer := s.useCode(guests[0], code.Code); answer.Type != typeShareCodeAccepted {
		t.Fatalf("the same guest again: %q", answer.Type)
	}
	guests[1].Close(websocket.StatusNormalClosure, "")
	waitForDevices(t, s.signaling, func(devices []registeredDeviceSnapshot) bool {
		for _, d := range devices {
			if d.InstallationID == "guest-1" {
				return !d.Online
			}
		}
		return false
	})
	if answer := s.useCode(extra, code.Code); answer.Type != typeShareCodeAccepted {
		t.Fatalf("after a guest left: %q", answer.Type)
	}
}

func TestAGuestCanGiveUpASharedHost(t *testing.T) {
	s := newShareTest(t)
	code := s.createCode(s.host)
	guest := s.borrow("guest-1", code.Code)
	id := s.startGuestSession(guest, s.host)
	send(t, guest, map[string]any{"type": typeRemoveSharedHost, "hostInstallationId": "host-1"})
	expectSharedSessionEnded(t, guest, s.host, id)
	expectDevicesEventually(t, guest, guestSelf("guest-1"))
}

func TestAGuestSeesNeitherWhoUsesTheSharedHostNorTheirInstallation(t *testing.T) {
	s := newShareTest(t)
	owner := s.connect(roleController, "controller-owner", "Owner MacBook",
		s.signIn("owner@example.com", roleController, "controller-owner", "Owner MacBook"))
	receiveType[deviceList](t, owner, typeDeviceList)
	code := s.createCode(s.host)
	guest := s.borrow("guest-1", code.Code)
	requestSession(t, owner)
	receiveType[sessionStarted](t, owner, typeSessionStarted)
	receiveType[sessionStarted](t, s.host, typeSessionStarted)
	send(t, s.host, map[string]any{"type": typeHostState, "status": []string{hostStatusInSession}})
	inUse := sharedHostOne
	inUse.Status = []string{hostStatusInSession}
	inUse.InUseBy = &deviceRef{Name: otherUserName}
	expectDevicesEventually(t, guest, guestSelf("guest-1"), inUse)
}

func TestTheHostsAccountSeesTheGuestsEmail(t *testing.T) {
	s := newShareTest(t)
	owner := s.connect(roleController, "controller-owner", "Owner MacBook",
		s.signIn("owner@example.com", roleController, "controller-owner", "Owner MacBook"))
	receiveType[deviceList](t, owner, typeDeviceList)
	code := s.createCode(s.host)
	guest := s.borrow("guest-1", code.Code)
	s.startGuestSession(guest, s.host)
	send(t, s.host, map[string]any{"type": typeHostState, "status": []string{hostStatusInSession}})
	inUse := hostOne
	inUse.Status = []string{hostStatusInSession}
	inUse.InUseBy = &deviceRef{Name: guestLabel, InstallationID: "guest-1"}
	expectDevicesEventually(t, owner,
		device{Role: roleController, InstallationID: "controller-owner", Name: "Owner MacBook", Online: true}, inUse)
}

func TestShareCodeMessagesAreForTheirRoleOnly(t *testing.T) {
	s := newShareTest(t)
	code := s.createCode(s.host)
	// Only hosts create or retire codes; only controllers use them.
	for name, message := range map[string]map[string]any{
		"a controller creating a code":   {"type": typeCreateShareCode},
		"a controller retiring a code":   {"type": typeDeleteShareCode},
		"a host using a code":            {"type": typeUseShareCode, "code": code.Code},
		"a host giving up a shared host": {"type": typeRemoveSharedHost, "hostInstallationId": "host-1"},
	} {
		t.Run(name, func(t *testing.T) {
			var connection *websocket.Conn
			if message["type"] == typeUseShareCode || message["type"] == typeRemoveSharedHost {
				credential := s.signIn("guest@example.com", roleHost, "guest-host", "Guest iMac")
				connection = s.connect(roleHost, "guest-host", "Guest iMac", credential)
			} else {
				connection = s.connectGuest("guest-" + strings.ReplaceAll(name, " ", "-"))
			}
			send(t, connection, message)
			expectClose(t, connection, websocket.StatusPolicyViolation, 5*time.Second)
		})
	}
}

func TestAGoServiceWithoutShareCodesRejectsThem(t *testing.T) {
	c := newCredentialTest(t)
	c.account("guest@example.com")
	guest := c.connect(roleController, "guest-1", "Guest MacBook",
		c.signIn("guest@example.com", roleController, "guest-1", "Guest MacBook"))
	receiveType[deviceList](t, guest, typeDeviceList)
	send(t, guest, map[string]any{"type": typeUseShareCode, "code": "ABCD-EFGH-JKMN"})
	if rejected := receiveType[shareCodeRejected](t, guest, typeShareCodeRejected); rejected.Reason != shareCodeRejectedReason {
		t.Fatalf("rejected %#v", rejected)
	}
}

func TestShareCodeReasonsAreShortEnoughToShow(t *testing.T) {
	for _, reason := range []string{
		shareCodeRejectedReason, shareCodeAttemptsReason, shareCodeReplacedReason, shareHostRemovedReason,
		shareUserDeletedReason, shareHostSignedInReason, shareHostSignedOutReason, shareHostFullReason,
	} {
		if len(reason) > 123 {
			t.Errorf("%q is %d bytes", reason, len(reason))
		}
	}
}
