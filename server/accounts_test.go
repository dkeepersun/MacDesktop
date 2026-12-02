package main

import (
	"bytes"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"slices"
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
	server := httptest.NewServer(newAccountsHandler(store, nil))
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

// postFrom calls the handler directly with a chosen client address.
func (a *accountsTest) postFrom(address, path string, body any) (int, map[string]any) {
	a.t.Helper()
	encoded, _ := json.Marshal(body)
	request := httptest.NewRequest(http.MethodPost, path, bytes.NewReader(encoded))
	request.RemoteAddr = address
	recorder := httptest.NewRecorder()
	a.server.Config.Handler.ServeHTTP(recorder, request)
	var decoded map[string]any
	if err := json.Unmarshal(recorder.Body.Bytes(), &decoded); err != nil {
		a.t.Fatalf("%s returned %d with non-JSON body %q", path, recorder.Code, recorder.Body.String())
	}
	return recorder.Code, decoded
}

// createAccount adds a user the way the admin console does.
func (a *accountsTest) createAccount(email, password string) accountView {
	a.t.Helper()
	account, err := a.store.createAccount(email, password)
	if err != nil {
		a.t.Fatalf("create %s: %v", email, err)
	}
	return account
}

func (a *accountsTest) login(email, password string, device deviceInfo) (int, http.Header, map[string]any) {
	a.t.Helper()
	body, _ := json.Marshal(loginRequest{Email: email, Password: password, Device: device})
	return a.post("/api/accounts/login", string(body))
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

// Only the admin creates accounts, in the admin console (ADR 0005). The Go service offers no other way:
// no request outside POST /api/accounts/login reaches the store, whatever path or method it uses.
func TestAppsCannotCreateAccounts(t *testing.T) {
	configureTestRegistry(t)
	service, err := newSignalingServer(turnConfig{})
	if err != nil {
		t.Fatal(err)
	}
	server := httptest.NewServer(service.Handler)
	t.Cleanup(server.Close)
	body := `{"email":"friend@example.com","password":"long enough password",` +
		`"device":{"role":"controller","installationId":"controller-1","name":"MacBook"}}`
	for _, request := range []struct{ method, path string }{
		{http.MethodPost, "/api/accounts/register"},
		{http.MethodPost, "/api/accounts/"},
		{http.MethodPost, "/api/accounts/create"},
		{http.MethodPut, "/api/accounts/login"},
		{http.MethodPut, "/api/accounts/register"},
	} {
		t.Run(request.method+" "+request.path, func(t *testing.T) {
			req, _ := http.NewRequest(request.method, server.URL+request.path, strings.NewReader(body))
			req.Header.Set("Content-Type", "application/json")
			response, err := http.DefaultClient.Do(req)
			if err != nil {
				t.Fatal(err)
			}
			response.Body.Close()
			if response.StatusCode != http.StatusNotFound && response.StatusCode != http.StatusMethodNotAllowed {
				t.Errorf("%s %s = %s, want 404 or 405", request.method, request.path, response.Status)
			}
		})
	}
	if accounts := service.accounts.accounts(); len(accounts) != 0 {
		t.Fatalf("a request outside the admin console created accounts: %+v", accounts)
	}
}

func TestEmailIsCaseInsensitiveAndUnique(t *testing.T) {
	a := newAccountsTest(t)
	created := a.createAccount(" Owner@Example.COM ", "owner password")
	if created.Email != "owner@example.com" {
		t.Fatalf("created account = %+v", created)
	}
	if _, err := a.store.createAccount(" OWNER@example.COM ", "another password"); err != errEmailTaken {
		t.Fatalf("duplicate email: %v", err)
	}
	if status, _, body := a.login("Owner@Example.com", "owner password", testController); status != http.StatusOK {
		t.Fatalf("login with different case: %d %v", status, body)
	}
}

func TestCreatingAnAccountValidatesEmailAndPassword(t *testing.T) {
	a := newAccountsTest(t)
	for _, email := range []string{"", "no-at-sign", "@example.com", "a@b@example.com", "user@localhost", "us er@example.com", adminUsername} {
		if _, err := a.store.createAccount(email, "long enough"); err != errInvalidEmail {
			t.Errorf("email %q: %v", email, err)
		}
	}
	for _, password := range []string{"short", initialAdminPassword, strings.Repeat("x", maxPasswordBytes+1)} {
		if _, err := a.store.createAccount("owner@example.com", password); err != errWeakPassword {
			t.Errorf("password %q: %v", password, err)
		}
	}
	if len(a.store.accounts()) != 0 {
		t.Fatal("a rejected account was created")
	}
}

func TestLoginIssuesADeviceCredentialThatReplacesTheInstallationsOldOne(t *testing.T) {
	a := newAccountsTest(t)
	a.createAccount("owner@example.com", "owner password")

	status, _, body := a.login("owner@example.com", "owner password", testController)
	if status != http.StatusOK {
		t.Fatalf("login: %d %v", status, body)
	}
	first := body["deviceCredential"].(string)
	if len(first) < 40 {
		t.Fatalf("credential %q is too short", first)
	}
	device, ok := a.store.authenticate(first)
	if !ok || device.Device != testController || device.Account.Email != "owner@example.com" {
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
	a.createAccount("owner@example.com", "owner password")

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

func TestRepeatedLoginFailuresAreLimitedPerEmailAndAddress(t *testing.T) {
	a := newAccountsTest(t)
	a.createAccount("owner@example.com", "owner password")
	login := func(address, email, password string) (int, map[string]any) {
		return a.postFrom(address, "/api/accounts/login", loginRequest{Email: email, Password: password, Device: testController})
	}
	const attacker, owner = "198.51.100.7:1000", "203.0.113.9:2000"

	for range maxFailuresPerAccount {
		login(attacker, "owner@example.com", "wrong password")
	}
	status, body := login(attacker, "owner@example.com", "owner password")
	expectError(t, status, body, http.StatusTooManyRequests, codeTooManyAttempts)
	// The owner, elsewhere, is not locked out.
	if status, body := login(owner, "OWNER@example.com", "owner password"); status != http.StatusOK {
		t.Fatalf("owner login from another address: %d %v", status, body)
	}
	// An unknown email is limited the same way, so the limit does not reveal which emails exist.
	for range maxFailuresPerAccount {
		login(attacker, "nobody@example.com", "guess password")
	}
	status, body = login(attacker, "nobody@example.com", "guess password")
	expectError(t, status, body, http.StatusTooManyRequests, codeTooManyAttempts)

	a.clock.advance(failureWindow)
	if status, body := login(attacker, "owner@example.com", "owner password"); status != http.StatusOK {
		t.Fatalf("login after the window: %d %v", status, body)
	}

	// Many emails from one address hit the address limit. IPv6 addresses count per /64.
	for i := range maxFailuresPerAddress {
		login(fmt.Sprintf("[2001:db8::%x]:3000", i+1), fmt.Sprintf("guess%d@example.com", i), "guess password")
	}
	status, body = login("[2001:db8::ffff]:3000", "owner@example.com", "owner password")
	expectError(t, status, body, http.StatusTooManyRequests, codeTooManyAttempts)
	if status, body := login("[2001:db8:0:1::1]:3000", "owner@example.com", "owner password"); status != http.StatusOK {
		t.Fatalf("login from another /64: %d %v", status, body)
	}
}

func TestConcurrentWrongPasswordsDoNotExceedTheLimit(t *testing.T) {
	a := newAccountsTest(t)
	a.createAccount("owner@example.com", "owner password")
	statuses := make(chan int, 40)
	var wg sync.WaitGroup
	for range cap(statuses) {
		wg.Go(func() {
			status, _, _ := a.login("owner@example.com", "wrong password", testController)
			statuses <- status
		})
	}
	wg.Wait()
	close(statuses)
	checked := 0
	for status := range statuses {
		if status == http.StatusUnauthorized {
			checked++
		} else if status != http.StatusTooManyRequests {
			t.Fatalf("unexpected status %d", status)
		}
	}
	if checked != maxFailuresPerAccount {
		t.Fatalf("%d passwords were checked, want exactly %d", checked, maxFailuresPerAccount)
	}
}

func TestAnInstallationCannotMoveToAnotherAccountByLoggingIn(t *testing.T) {
	a := newAccountsTest(t)
	a.createAccount("owner@example.com", "owner password")
	a.createAccount("friend@example.com", "friend password")
	_, _, body := a.login("owner@example.com", "owner password", testHost)
	ownerHost := body["deviceCredential"].(string)

	status, _, body := a.login("friend@example.com", "friend password", testHost)
	expectError(t, status, body, http.StatusConflict, codeDeviceInUse)
	if device, ok := a.store.authenticate(ownerHost); !ok || device.Account.Email != "owner@example.com" {
		t.Fatalf("the owner's host credential = %+v, %v", device, ok)
	}
	// After the owner removes it, the installation can sign in to the other account.
	a.store.removeDevice(roleHost, testHost.InstallationID)
	if status, _, body := a.login("friend@example.com", "friend password", testHost); status != http.StatusOK {
		t.Fatalf("login after removal: %d %v", status, body)
	}
}

func TestPasswordsLongerThanBcryptReadsNeverLogIn(t *testing.T) {
	a := newAccountsTest(t)
	password := strings.Repeat("p", maxPasswordBytes)
	a.createAccount("owner@example.com", password)
	status, _, body := a.login("owner@example.com", password+"anything", testController)
	expectError(t, status, body, http.StatusUnauthorized, codeInvalidCredentials)
	if status, _, body := a.login("owner@example.com", password, testController); status != http.StatusOK {
		t.Fatalf("login with the exact password: %d %v", status, body)
	}
}

func TestRemovingADeviceRevokesItsCredential(t *testing.T) {
	a := newAccountsTest(t)
	a.createAccount("owner@example.com", "owner password")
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
	a.createAccount("owner@example.com", "owner password")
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
			status, _, decoded := a.post("/api/accounts/login", body)
			expectError(t, status, decoded, http.StatusBadRequest, codeInvalidRequest)
		})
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
	var login loginRequest
	read("login-request.json", &login)
	if err := login.Device.validate(); err != nil {
		t.Fatalf("login-request.json device: %v", err)
	}
	var loggedIn loginResponse
	read("login-response.json", &loggedIn)
	var failure accountErrorBody
	read("error-invalid-credentials.json", &failure)
	if failure.Error != codeInvalidCredentials || loggedIn.DeviceCredential == "" {
		t.Fatalf("fixtures decoded to %+v %+v", failure, loggedIn)
	}

	// The service's own responses have exactly the fixtures' keys.
	keys := func(value any) []string {
		var names []string
		var walk func(prefix string, value any)
		walk = func(prefix string, value any) {
			if object, ok := value.(map[string]any); ok {
				for key, child := range object {
					names = append(names, prefix+key)
					walk(prefix+key+".", child)
				}
			}
		}
		walk("", value)
		slices.Sort(names)
		return names
	}
	fixture := func(name string) map[string]any {
		raw, _ := os.ReadFile(filepath.Join("..", "protocol", "accounts", name))
		var decoded map[string]any
		json.Unmarshal(raw, &decoded)
		return decoded
	}
	a := newAccountsTest(t)
	a.createAccount(login.Email, login.Password)
	_, _, loggedInBody := a.login(login.Email, login.Password, login.Device)
	_, _, failed := a.login(login.Email, "wrong password", login.Device)
	for name, actual := range map[string]map[string]any{
		"login-response.json": loggedInBody, "error-invalid-credentials.json": failed,
	} {
		if !slices.Equal(keys(fixture(name)), keys(actual)) {
			t.Errorf("%s keys %v, service returned %v", name, keys(fixture(name)), keys(actual))
		}
	}
}

func TestAccountsDevicesAndTheAdminSurviveARestartWithoutPlaintextSecrets(t *testing.T) {
	dir := configureTestRegistry(t)
	first, err := newSignalingServer(turnConfig{})
	if err != nil {
		t.Fatal(err)
	}
	first.accounts.passwordCost = bcrypt.MinCost
	server := httptest.NewServer(first.Handler)
	a := &accountsTest{t: t, store: first.accounts, server: server}
	a.createAccount("owner@example.com", "owner password")
	_, _, body := a.login("owner@example.com", "owner password", testHost)
	credential := body["deviceCredential"].(string)
	if err := first.accounts.changeAdminPassword(initialAdminPassword, "admin password"); err != nil {
		t.Fatal(err)
	}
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
	for _, secret := range []string{"owner password", credential, "admin password"} {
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
	if must, err := second.accounts.checkAdmin(adminUsername, "admin password"); err != nil || must {
		t.Fatalf("admin after restart: %v, must change %v", err, must)
	}
	if _, err := second.accounts.checkAdmin(adminUsername, initialAdminPassword); err != errInvalidCredentials {
		t.Fatalf("initial admin password after the change and a restart: %v", err)
	}
}

func TestSignalingServerRejectsACorruptAccountStore(t *testing.T) {
	const hash = "$2a$04$abcdefghijklmnopqrstuuMRxnMDGzFLX0N1ECCYm6Ty4eUj2aUYG"
	account := func(id string) string {
		return `{"id":"` + id + `","email":"` + strings.ToLower(id) + `@example.com","passwordHash":"` + hash +
			`","createdAt":"2026-11-29T00:00:00Z"}`
	}
	for name, test := range map[string]struct{ contents, reason string }{
		"syntax":          {`{"accounts":`, "EOF"},
		"unknown field":   {`{"accounts":[],"devices":[],"extra":1}`, "unknown field"},
		"duplicate email": {`{"accounts":[` + account("A") + `,` + strings.Replace(account("A"), `"id":"A"`, `"id":"B"`, 1) + `],"devices":[]}`, "duplicate email"},
		"admin hash":      {`{"admin":{"passwordHash":"x","changedAt":"2026-11-29T00:00:00Z"},"accounts":[],"devices":[]}`, "admin"},
		"device of unknown account": {`{"accounts":[` + account("A") + `],"devices":[` +
			`{"credentialDigest":"` + strings.Repeat("a", 64) + `","accountId":"missing","role":"host","installationId":"h","name":"n","issuedAt":"2026-11-29T00:00:00Z"}]}`,
			"unknown account"},
		// The formats from before DKS-487 no longer load (DKS-593).
		"owner flag": {`{"accounts":[` + strings.Replace(account("A"), `"createdAt"`, `"owner":true,"createdAt"`, 1) +
			`],"devices":[]}`, `unknown field "owner"`},
		"invite codes": {`{"accounts":[],"invites":[{"id":"I","codeDigest":"` + strings.Repeat("b", 64) +
			`"}],"devices":[]}`, `unknown field "invites"`},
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
			// The error names the file and the problem, never a password hash.
			if strings.Contains(err.Error(), hash) {
				t.Fatalf("newSignalingServer error shows the password hash: %v", err)
			}
		})
	}
}

func TestFailedSaveLeavesTheStoreUnchanged(t *testing.T) {
	if os.Geteuid() == 0 {
		t.Skip("root can write to a read-only directory")
	}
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
	if _, err := store.createAccount("owner@example.com", "owner password"); err == nil {
		t.Fatal("createAccount succeeded although the store could not be saved")
	}
	if len(store.accounts()) != 0 {
		t.Fatal("the failed account is visible in memory")
	}
	if err := store.changeAdminPassword(initialAdminPassword, "admin password"); err == nil || !store.adminMustChangePassword() {
		t.Fatalf("changeAdminPassword with a read-only store: %v", err)
	}
}

func TestTheAdminStartsWithTheInitialPasswordAndMustChangeIt(t *testing.T) {
	a := newAccountsTest(t)
	if must, err := a.store.checkAdmin(" Admin ", initialAdminPassword); err != nil || !must {
		t.Fatalf("initial admin sign-in: %v, must change %v", err, must)
	}
	for _, attempt := range []struct{ username, password string }{
		{"admin", "wrong password"}, {"root", initialAdminPassword}, {"", initialAdminPassword},
		{"admin", initialAdminPassword + strings.Repeat("x", maxPasswordBytes)},
	} {
		if _, err := a.store.checkAdmin(attempt.username, attempt.password); err != errInvalidCredentials {
			t.Errorf("checkAdmin(%q, %q) = %v", attempt.username, attempt.password, err)
		}
	}
	for _, replacement := range []string{"short", initialAdminPassword} {
		if err := a.store.changeAdminPassword(initialAdminPassword, replacement); err != errWeakPassword {
			t.Errorf("change to %q: %v, want %v", replacement, err, errWeakPassword)
		}
	}
	if err := a.store.changeAdminPassword("wrong password", "admin password"); err != errInvalidCredentials {
		t.Fatalf("change with a wrong current password: %v", err)
	}
	if !a.store.adminMustChangePassword() {
		t.Fatal("a rejected change cleared the initial password")
	}
	if err := a.store.changeAdminPassword(initialAdminPassword, "admin password"); err != nil {
		t.Fatal(err)
	}
	if a.store.adminMustChangePassword() {
		t.Fatal("still must change the password after changing it")
	}
	if _, err := a.store.checkAdmin(adminUsername, initialAdminPassword); err != errInvalidCredentials {
		t.Fatalf("initial password after the change: %v", err)
	}
	if must, err := a.store.checkAdmin(adminUsername, "admin password"); err != nil || must {
		t.Fatalf("new admin password: %v, must change %v", err, must)
	}
}

func TestTheAdminCannotSignInToTheApps(t *testing.T) {
	a := newAccountsTest(t)
	for _, password := range []string{initialAdminPassword, "admin password"} {
		status, _, body := a.login(adminUsername, password, testHost)
		expectError(t, status, body, http.StatusUnauthorized, codeInvalidCredentials)
		a.store.changeAdminPassword(initialAdminPassword, "admin password")
	}
	if len(a.store.credentialedDevices()) != 0 {
		t.Fatal("the admin got a device credential")
	}
}

func TestDeletingAnAccountRevokesItsDevicesAndFreesItsEmail(t *testing.T) {
	a := newAccountsTest(t)
	owner := a.createAccount("owner@example.com", "owner password")
	a.createAccount("friend@example.com", "friend password")
	_, _, body := a.login("owner@example.com", "owner password", testHost)
	host := body["deviceCredential"].(string)
	_, _, body = a.login("friend@example.com", "friend password", testController)
	friend := body["deviceCredential"].(string)

	if err := a.store.deleteAccount(owner.ID); err != nil {
		t.Fatal(err)
	}
	if _, ok := a.store.authenticate(host); ok {
		t.Fatal("the deleted account's host still authenticates")
	}
	if _, ok := a.store.authenticate(friend); !ok {
		t.Fatal("deleting one account revoked another account's device")
	}
	status, _, body := a.login("owner@example.com", "owner password", testController)
	expectError(t, status, body, http.StatusUnauthorized, codeInvalidCredentials)
	if err := a.store.deleteAccount(owner.ID); err != errUnknownAccount {
		t.Fatalf("deleting twice: %v", err)
	}
	// The installation and the email can be used again.
	a.createAccount("owner@example.com", "another password")
	if status, _, body := a.login("owner@example.com", "another password", testHost); status != http.StatusOK {
		t.Fatalf("login after recreating the account: %d %v", status, body)
	}
}
