package main

import (
	"bytes"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"golang.org/x/crypto/bcrypt"
)

type testClock struct {
	mu  sync.Mutex
	now time.Time
}

func (c *testClock) Now() time.Time {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.now
}

func (c *testClock) advance(d time.Duration) {
	c.mu.Lock()
	defer c.mu.Unlock()
	c.now = c.now.Add(d)
}

type accountsTest struct {
	t      *testing.T
	store  *accountStore
	clock  *testClock
	server *httptest.Server
}

func newAccountsTest(t *testing.T) *accountsTest {
	t.Helper()
	clock := &testClock{now: time.Date(2026, 11, 29, 0, 0, 0, 0, time.UTC)}
	store := newMemoryAccountStore()
	store.now = clock.Now
	store.passwordCost = bcrypt.MinCost
	server := httptest.NewServer(newAccountsHandler(store))
	t.Cleanup(server.Close)
	return &accountsTest{t: t, store: store, clock: clock, server: server}
}

func (a *accountsTest) post(path string, body string) (int, http.Header, map[string]any) {
	a.t.Helper()
	response, err := http.Post(a.server.URL+path, "application/json", strings.NewReader(body))
	if err != nil {
		a.t.Fatal(err)
	}
	defer response.Body.Close()
	raw, err := io.ReadAll(response.Body)
	if err != nil {
		a.t.Fatal(err)
	}
	var decoded map[string]any
	if err := json.Unmarshal(raw, &decoded); err != nil {
		a.t.Fatalf("%s returned %d with non-JSON body %q", path, response.StatusCode, raw)
	}
	return response.StatusCode, response.Header, decoded
}

func (a *accountsTest) register(email, password, invite string) (int, map[string]any) {
	a.t.Helper()
	body, _ := json.Marshal(registerRequest{Email: email, Password: password, InviteCode: invite})
	status, _, decoded := a.post("/api/accounts/register", string(body))
	return status, decoded
}

func (a *accountsTest) login(email, password string, device deviceInfo) (int, http.Header, map[string]any) {
	a.t.Helper()
	body, _ := json.Marshal(loginRequest{Email: email, Password: password, Device: device})
	return a.post("/api/accounts/login", string(body))
}

func (a *accountsTest) invite() string {
	a.t.Helper()
	code, _, err := a.store.createInvite(0)
	if err != nil {
		a.t.Fatal(err)
	}
	return code
}

var (
	testController = deviceInfo{Role: roleController, InstallationID: "controller-1", Name: "MacBook Air"}
	testHost       = deviceInfo{Role: roleHost, InstallationID: "host-1", Name: "Mac mini"}
)

func expectError(t *testing.T, status int, body map[string]any, wantStatus int, wantCode accountErrorCode) {
	t.Helper()
	if status != wantStatus || body["error"] != string(wantCode) {
		t.Fatalf("got %d %v, want %d with error %q", status, body, wantStatus, wantCode)
	}
}

func TestFirstAccountIsOwnerAndLaterAccountsNeedAOneTimeInvite(t *testing.T) {
	a := newAccountsTest(t)

	status, body := a.register("Owner@Example.com", "owner password", "")
	if status != http.StatusCreated {
		t.Fatalf("owner registration: %d %v", status, body)
	}
	owner := body["account"].(map[string]any)
	if owner["email"] != "owner@example.com" || owner["owner"] != true {
		t.Fatalf("owner account = %v", owner)
	}

	status, body = a.register("friend@example.com", "friend password", "")
	expectError(t, status, body, http.StatusForbidden, codeInviteRequired)
	status, body = a.register("friend@example.com", "friend password", "made-up-code")
	expectError(t, status, body, http.StatusForbidden, codeInviteInvalid)

	invite := a.invite()
	status, body = a.register("friend@example.com", "friend password", invite)
	if status != http.StatusCreated || body["account"].(map[string]any)["owner"] != false {
		t.Fatalf("invited registration: %d %v", status, body)
	}
	status, body = a.register("second@example.com", "second password", invite)
	expectError(t, status, body, http.StatusForbidden, codeInviteInvalid)
}

func TestInviteExpiresAfterSevenDays(t *testing.T) {
	a := newAccountsTest(t)
	a.register("owner@example.com", "owner password", "")
	stale, fresh := a.invite(), ""
	a.clock.advance(defaultInviteLifetime - time.Second)
	fresh = a.invite()
	a.clock.advance(time.Second)

	status, body := a.register("late@example.com", "late password", stale)
	expectError(t, status, body, http.StatusForbidden, codeInviteInvalid)
	if status, body := a.register("ontime@example.com", "ontime password", fresh); status != http.StatusCreated {
		t.Fatalf("fresh invite: %d %v", status, body)
	}
}

func TestEmailIsCaseInsensitiveAndUnique(t *testing.T) {
	a := newAccountsTest(t)
	a.register("owner@example.com", "owner password", "")
	status, body := a.register(" OWNER@example.COM ", "another password", a.invite())
	expectError(t, status, body, http.StatusConflict, codeEmailTaken)

	// The invite was not consumed by the rejected registration.
	if status, _, body := a.login("Owner@Example.com", "owner password", testController); status != http.StatusOK {
		t.Fatalf("login with different case: %d %v", status, body)
	}
}

func TestRegistrationValidatesEmailAndPassword(t *testing.T) {
	a := newAccountsTest(t)
	for _, email := range []string{"", "no-at-sign", "@example.com", "a@b@example.com", "user@localhost", "us er@example.com"} {
		status, body := a.register(email, "long enough", "")
		expectError(t, status, body, http.StatusBadRequest, codeInvalidEmail)
	}
	for _, password := range []string{"short", strings.Repeat("x", maxPasswordBytes+1)} {
		status, body := a.register("owner@example.com", password, "")
		expectError(t, status, body, http.StatusBadRequest, codeWeakPassword)
	}
	if len(a.store.accounts()) != 0 {
		t.Fatal("a rejected registration created an account")
	}
}

func TestLoginIssuesADeviceCredentialThatReplacesTheInstallationsOldOne(t *testing.T) {
	a := newAccountsTest(t)
	a.register("owner@example.com", "owner password", "")

	status, _, body := a.login("owner@example.com", "owner password", testController)
	if status != http.StatusOK {
		t.Fatalf("login: %d %v", status, body)
	}
	first := body["deviceCredential"].(string)
	if len(first) < 40 {
		t.Fatalf("credential %q is too short", first)
	}
	device, ok := a.store.authenticate(first)
	if !ok || device.Device != testController || device.Account.Email != "owner@example.com" || !device.Account.Owner {
		t.Fatalf("authenticate(first) = %+v, %v", device, ok)
	}

	_, _, hostBody := a.login("owner@example.com", "owner password", testHost)
	host := hostBody["deviceCredential"].(string)
	renamed := testController
	renamed.Name = "MacBook Pro"
	_, _, body = a.login("owner@example.com", "owner password", renamed)
	second := body["deviceCredential"].(string)

	if _, ok := a.store.authenticate(first); ok {
		t.Fatal("the replaced credential still authenticates")
	}
	if device, ok := a.store.authenticate(second); !ok || device.Device.Name != "MacBook Pro" {
		t.Fatalf("authenticate(second) = %+v, %v", device, ok)
	}
	if _, ok := a.store.authenticate(host); !ok {
		t.Fatal("another installation's credential was revoked")
	}
	if _, ok := a.store.authenticate("not-a-credential"); ok {
		t.Fatal("an unknown credential authenticated")
	}
}

func TestLoginRejectsWrongPasswordUnknownEmailAndBadDevice(t *testing.T) {
	a := newAccountsTest(t)
	a.register("owner@example.com", "owner password", "")

	status, _, body := a.login("owner@example.com", "wrong password", testController)
	expectError(t, status, body, http.StatusUnauthorized, codeInvalidCredentials)
	status, _, body = a.login("nobody@example.com", "owner password", testController)
	expectError(t, status, body, http.StatusUnauthorized, codeInvalidCredentials)
	status, _, body = a.login("owner@example.com", "owner password", deviceInfo{Role: "phone", InstallationID: "x", Name: "x"})
	expectError(t, status, body, http.StatusBadRequest, codeInvalidDevice)
	status, _, body = a.login("owner@example.com", "owner password", deviceInfo{Role: roleHost, Name: "Mac mini"})
	expectError(t, status, body, http.StatusBadRequest, codeInvalidDevice)
	if devices := a.store.accountDevices(a.store.accounts()[0].ID); len(devices) != 0 {
		t.Fatalf("failed logins issued credentials: %v", devices)
	}
}

func TestRepeatedLoginFailuresAreLimitedPerAccountAndPerAddress(t *testing.T) {
	a := newAccountsTest(t)
	a.register("owner@example.com", "owner password", "")

	for range maxFailuresPerAccount {
		a.login("owner@example.com", "wrong password", testController)
	}
	status, header, body := a.login("owner@example.com", "owner password", testController)
	expectError(t, status, body, http.StatusTooManyRequests, codeTooManyAttempts)
	if header.Get("Retry-After") == "" {
		t.Fatal("429 without Retry-After")
	}

	a.clock.advance(failureWindow)
	if status, _, body := a.login("owner@example.com", "owner password", testController); status != http.StatusOK {
		t.Fatalf("login after the window: %d %v", status, body)
	}

	// Made-up emails count against the address, not against any account.
	for i := range maxFailuresPerAddress - 1 {
		a.login("nobody"+string(rune('a'+i))+"@example.com", "guess password", testController)
	}
	if status, _, body := a.login("owner@example.com", "owner password", testController); status != http.StatusOK {
		t.Fatalf("login before the address limit: %d %v", status, body)
	}
	a.login("another@example.com", "guess password", testController)
	status, _, body = a.login("owner@example.com", "owner password", testController)
	expectError(t, status, body, http.StatusTooManyRequests, codeTooManyAttempts)
	status, body = a.register("x@example.com", "long enough", "guess")
	expectError(t, status, body, http.StatusTooManyRequests, codeTooManyAttempts)
}

func TestGuessingInviteCodesIsLimitedPerAddress(t *testing.T) {
	a := newAccountsTest(t)
	a.register("owner@example.com", "owner password", "")
	invite := a.invite()
	for range maxFailuresPerAddress {
		a.register("guess@example.com", "guess password", "wrong")
	}
	status, body := a.register("friend@example.com", "friend password", invite)
	expectError(t, status, body, http.StatusTooManyRequests, codeTooManyAttempts)
}

func TestRemovingADeviceRevokesItsCredential(t *testing.T) {
	a := newAccountsTest(t)
	a.register("owner@example.com", "owner password", "")
	_, _, body := a.login("owner@example.com", "owner password", testController)
	credential := body["deviceCredential"].(string)

	removed, err := a.store.removeDevice(roleController, "controller-1")
	if err != nil || !removed {
		t.Fatalf("removeDevice = %v, %v", removed, err)
	}
	if _, ok := a.store.authenticate(credential); ok {
		t.Fatal("removed device still authenticates")
	}
	if removed, _ := a.store.removeDevice(roleController, "controller-1"); removed {
		t.Fatal("removing twice reported a device")
	}
}

func TestResettingAPasswordRevokesControllersButKeepsHosts(t *testing.T) {
	a := newAccountsTest(t)
	a.register("owner@example.com", "owner password", "")
	_, _, body := a.login("owner@example.com", "owner password", testController)
	controller := body["deviceCredential"].(string)
	_, _, body = a.login("owner@example.com", "owner password", testHost)
	host := body["deviceCredential"].(string)

	if err := a.store.resetPassword(a.store.accounts()[0].ID, "new password"); err != nil {
		t.Fatal(err)
	}
	if _, ok := a.store.authenticate(controller); ok {
		t.Fatal("controller credential survived the reset")
	}
	if _, ok := a.store.authenticate(host); !ok {
		t.Fatal("host credential was revoked by the reset")
	}
	status, _, body := a.login("owner@example.com", "owner password", testController)
	expectError(t, status, body, http.StatusUnauthorized, codeInvalidCredentials)
	if status, _, body := a.login("owner@example.com", "new password", testController); status != http.StatusOK {
		t.Fatalf("login with the new password: %d %v", status, body)
	}
	if err := a.store.resetPassword("unknown", "new password"); err == nil {
		t.Fatal("reset for an unknown account succeeded")
	}
}

func TestAccountRequestsMustBeOneStrictJSONObject(t *testing.T) {
	a := newAccountsTest(t)
	for name, body := range map[string]string{
		"unknown field":  `{"email":"owner@example.com","password":"long enough","admin":true}`,
		"duplicate key":  `{"email":"owner@example.com","email":"other@example.com","password":"long enough"}`,
		"trailing data":  `{"email":"owner@example.com","password":"long enough"} {}`,
		"not an object":  `["owner@example.com"]`,
		"too large":      `{"email":"owner@example.com","password":"` + strings.Repeat("x", maxAccountRequestBytes) + `"}`,
		"invalid syntax": `{"email":`,
	} {
		t.Run(name, func(t *testing.T) {
			status, _, decoded := a.post("/api/accounts/register", body)
			expectError(t, status, decoded, http.StatusBadRequest, codeInvalidRequest)
		})
	}
	if len(a.store.accounts()) != 0 {
		t.Fatal("a malformed request created an account")
	}
	response, err := http.Get(a.server.URL + "/api/accounts/login")
	if err != nil {
		t.Fatal(err)
	}
	response.Body.Close()
	if response.StatusCode != http.StatusMethodNotAllowed {
		t.Fatalf("GET login = %d", response.StatusCode)
	}
}

func TestAccountProtocolFixtures(t *testing.T) {
	read := func(name string, destination any) {
		t.Helper()
		raw, err := os.ReadFile(filepath.Join("..", "protocol", "accounts", name))
		if err != nil {
			t.Fatal(err)
		}
		decoder := json.NewDecoder(bytes.NewReader(raw))
		decoder.DisallowUnknownFields()
		if err := decoder.Decode(destination); err != nil {
			t.Fatalf("%s: %v", name, err)
		}
	}
	var register registerRequest
	read("register-request.json", &register)
	var login loginRequest
	read("login-request.json", &login)
	if err := login.Device.validate(); err != nil {
		t.Fatalf("login-request.json device: %v", err)
	}
	var registered registerResponse
	read("register-response.json", &registered)
	var loggedIn loginResponse
	read("login-response.json", &loggedIn)
	var failure accountErrorBody
	read("error-invalid-credentials.json", &failure)
	if failure.Error != codeInvalidCredentials || loggedIn.DeviceCredential == "" || registered.Account.Email == "" {
		t.Fatalf("fixtures decoded to %+v %+v %+v", failure, loggedIn, registered)
	}

	// The service's own responses use the same shape as the fixtures.
	a := newAccountsTest(t)
	a.register("owner@example.com", "owner password", "")
	body, _ := json.Marshal(loginRequest{Email: "owner@example.com", Password: "owner password", Device: login.Device})
	response, err := http.Post(a.server.URL+"/api/accounts/login", "application/json", bytes.NewReader(body))
	if err != nil {
		t.Fatal(err)
	}
	defer response.Body.Close()
	decoder := json.NewDecoder(response.Body)
	decoder.DisallowUnknownFields()
	var actual loginResponse
	if err := decoder.Decode(&actual); err != nil || actual.DeviceCredential == "" {
		t.Fatalf("login response %+v: %v", actual, err)
	}
}

func TestAccountsDevicesAndInvitesSurviveARestartWithoutPlaintextSecrets(t *testing.T) {
	dir := configureTestRegistry(t)
	first, err := newSignalingServer(turnConfig{})
	if err != nil {
		t.Fatal(err)
	}
	first.accounts.passwordCost = bcrypt.MinCost
	server := httptest.NewServer(first.Handler)
	a := &accountsTest{t: t, store: first.accounts, server: server}
	if status, body := a.register("owner@example.com", "owner password", ""); status != http.StatusCreated {
		t.Fatalf("register through the signaling server: %d %v", status, body)
	}
	_, _, body := a.login("owner@example.com", "owner password", testHost)
	credential := body["deviceCredential"].(string)
	invite := a.invite()
	server.Close()

	path := filepath.Join(dir, accountStoreFilename)
	info, err := os.Stat(path)
	if err != nil {
		t.Fatal(err)
	}
	if info.Mode().Perm() != 0o600 {
		t.Fatalf("%s has mode %v", path, info.Mode().Perm())
	}
	saved, _ := os.ReadFile(path)
	for _, secret := range []string{"owner password", credential, invite} {
		if bytes.Contains(saved, []byte(secret)) {
			t.Fatalf("%s contains a plaintext secret", path)
		}
	}

	second, err := newSignalingServer(turnConfig{})
	if err != nil {
		t.Fatal(err)
	}
	second.accounts.passwordCost = bcrypt.MinCost
	server = httptest.NewServer(second.Handler)
	t.Cleanup(server.Close)
	a = &accountsTest{t: t, store: second.accounts, server: server}
	if device, ok := second.accounts.authenticate(credential); !ok || device.Device != testHost {
		t.Fatalf("credential after restart: %+v, %v", device, ok)
	}
	if status, _, body := a.login("owner@example.com", "owner password", testController); status != http.StatusOK {
		t.Fatalf("login after restart: %d %v", status, body)
	}
	if status, body := a.register("friend@example.com", "friend password", invite); status != http.StatusCreated {
		t.Fatalf("invite after restart: %d %v", status, body)
	}
}

func TestSignalingServerRejectsACorruptAccountStore(t *testing.T) {
	const hash = "$2a$04$abcdefghijklmnopqrstuuMRxnMDGzFLX0N1ECCYm6Ty4eUj2aUYG"
	account := func(id string, owner bool) string {
		return `{"id":"` + id + `","email":"` + strings.ToLower(id) + `@example.com","passwordHash":"` + hash +
			`","owner":` + map[bool]string{true: "true", false: "false"}[owner] + `,"createdAt":"2026-11-29T00:00:00Z"}`
	}
	for name, test := range map[string]struct{ contents, reason string }{
		"syntax":        {`{"accounts":`, "EOF"},
		"unknown field": {`{"accounts":[],"invites":[],"devices":[],"extra":1}`, "unknown field"},
		"two owners":    {`{"accounts":[` + account("A", true) + `,` + account("B", true) + `],"invites":[],"devices":[]}`, "exactly one owner"},
		"no owner":      {`{"accounts":[` + account("A", false) + `],"invites":[],"devices":[]}`, "exactly one owner"},
		"device of unknown account": {`{"accounts":[` + account("A", true) + `],"invites":[],"devices":[` +
			`{"credentialDigest":"` + strings.Repeat("a", 64) + `","accountId":"missing","role":"host","installationId":"h","name":"n","issuedAt":"2026-11-29T00:00:00Z"}]}`,
			"unknown account"},
	} {
		t.Run(name, func(t *testing.T) {
			dir := configureTestRegistry(t)
			if err := os.WriteFile(filepath.Join(dir, accountStoreFilename), []byte(test.contents), 0o600); err != nil {
				t.Fatal(err)
			}
			_, err := newSignalingServer(turnConfig{})
			if err == nil || !strings.Contains(err.Error(), accountStoreFilename) || !strings.Contains(err.Error(), test.reason) {
				t.Fatalf("newSignalingServer error = %v, want %q", err, test.reason)
			}
		})
	}
}

func TestFailedSaveLeavesTheStoreUnchanged(t *testing.T) {
	dir := t.TempDir()
	store, err := openAccountStore(dir)
	if err != nil {
		t.Fatal(err)
	}
	store.passwordCost = bcrypt.MinCost
	if err := os.Chmod(dir, 0o500); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { os.Chmod(dir, 0o700) })
	if _, err := store.register("owner@example.com", "owner password", ""); err == nil {
		t.Fatal("register succeeded although the store could not be saved")
	}
	if len(store.accounts()) != 0 {
		t.Fatal("the failed registration is visible in memory")
	}
}
