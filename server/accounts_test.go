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
	invite := a.invite()
	status, body := a.register(" OWNER@example.COM ", "another password", invite)
	expectError(t, status, body, http.StatusConflict, codeEmailTaken)

	// The rejected registration did not consume the invite.
	if status, body := a.register("friend@example.com", "friend password", invite); status != http.StatusCreated {
		t.Fatalf("invite after a rejected registration: %d %v", status, body)
	}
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

func TestRepeatedLoginFailuresAreLimitedPerEmailAndAddress(t *testing.T) {
	a := newAccountsTest(t)
	a.register("owner@example.com", "owner password", "")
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
	a.register("owner@example.com", "owner password", "")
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

func TestRegistrationWithoutAValidCodeRevealsNothingAboutEmails(t *testing.T) {
	a := newAccountsTest(t)
	a.register("owner@example.com", "owner password", "")
	for _, email := range []string{"owner@example.com", "nobody@example.com"} {
		status, body := a.register(email, "long enough", "")
		expectError(t, status, body, http.StatusForbidden, codeInviteRequired)
		status, body = a.register(email, "long enough", "made-up-code")
		expectError(t, status, body, http.StatusForbidden, codeInviteInvalid)
	}
}

func TestConcurrentRegistrationsCreateOneOwnerAndUseAnInviteOnce(t *testing.T) {
	a := newAccountsTest(t)
	register := func(count int, invite string) []int {
		statuses := make([]int, count)
		var wg sync.WaitGroup
		for i := range count {
			wg.Go(func() {
				statuses[i], _ = a.register(fmt.Sprintf("user%d-%s@example.com", i, invite), "long enough", invite)
			})
		}
		wg.Wait()
		return statuses
	}
	count := func(statuses []int, status int) (n int) {
		for _, s := range statuses {
			if s == status {
				n++
			}
		}
		return n
	}

	first := register(10, "")
	if count(first, http.StatusCreated) != 1 || count(first, http.StatusForbidden) != 9 {
		t.Fatalf("concurrent first registrations: %v", first)
	}
	owners := 0
	for _, account := range a.store.accounts() {
		if account.Owner {
			owners++
		}
	}
	if owners != 1 {
		t.Fatalf("%d owners", owners)
	}
	invited := register(10, a.invite())
	if count(invited, http.StatusCreated) != 1 || count(invited, http.StatusForbidden) != 9 {
		t.Fatalf("concurrent registrations with one invite: %v", invited)
	}
}

func TestAnInstallationCannotMoveToAnotherAccountByLoggingIn(t *testing.T) {
	a := newAccountsTest(t)
	a.register("owner@example.com", "owner password", "")
	a.register("friend@example.com", "friend password", a.invite())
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
	a.register("owner@example.com", password, "")
	status, _, body := a.login("owner@example.com", password+"anything", testController)
	expectError(t, status, body, http.StatusUnauthorized, codeInvalidCredentials)
	if status, _, body := a.login("owner@example.com", password, testController); status != http.StatusOK {
		t.Fatalf("login with the exact password: %d %v", status, body)
	}
}

func TestOwnerRegistrationNeedsTheSetupCodeFromTheDataDirectory(t *testing.T) {
	dir := t.TempDir()
	store, err := openAccountStore(dir)
	if err != nil {
		t.Fatal(err)
	}
	store.passwordCost = bcrypt.MinCost
	path := filepath.Join(dir, ownerSetupFilename)
	info, err := os.Stat(path)
	if err != nil || info.Mode().Perm() != 0o600 {
		t.Fatalf("setup code file: %v, %v", info, err)
	}
	code, _ := readOwnerSetupCode(path)

	// Restarting before the owner registers keeps the same code.
	if _, err := openAccountStore(dir); err != nil {
		t.Fatal(err)
	}
	if again, _ := readOwnerSetupCode(path); again != code {
		t.Fatal("the setup code changed on restart")
	}

	if _, err := store.register("owner@example.com", "owner password", ""); err != errInviteRequired {
		t.Fatalf("without the code: %v", err)
	}
	if _, err := store.register("owner@example.com", "owner password", "wrong"); err != errInviteInvalid {
		t.Fatalf("with a wrong code: %v", err)
	}
	owner, err := store.register("owner@example.com", "owner password", code)
	if err != nil || !owner.Owner {
		t.Fatalf("with the code: %+v, %v", owner, err)
	}
	if _, err := os.Stat(path); !os.IsNotExist(err) {
		t.Fatalf("the setup code is still on disk: %v", err)
	}
	if _, err := store.register("second@example.com", "second password", code); err != errInviteInvalid {
		t.Fatalf("reusing the setup code: %v", err)
	}
	if _, err := openAccountStore(dir); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(path); !os.IsNotExist(err) {
		t.Fatal("a restart with an owner wrote a new setup code")
	}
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
	invite := a.invite()
	_, owner := a.register("owner@example.com", "owner password", "")
	_, invited := a.register(register.Email, register.Password, invite)
	_, _, loggedInBody := a.login(login.Email, login.Password, login.Device)
	_, _, failed := a.login(login.Email, "wrong password", login.Device)
	for name, actual := range map[string]map[string]any{
		"register-response.json": invited, "login-response.json": loggedInBody, "error-invalid-credentials.json": failed,
	} {
		if !slices.Equal(keys(fixture(name)), keys(actual)) {
			t.Errorf("%s keys %v, service returned %v", name, keys(fixture(name)), keys(actual))
		}
	}
	if !slices.Equal(keys(owner), keys(invited)) {
		t.Errorf("owner registration keys %v differ from %v", keys(owner), keys(invited))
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
	setupCode, err := readOwnerSetupCode(filepath.Join(dir, ownerSetupFilename))
	if err != nil {
		t.Fatal(err)
	}
	if status, body := a.register("owner@example.com", "owner password", setupCode); status != http.StatusCreated {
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
	code, _ := readOwnerSetupCode(filepath.Join(dir, ownerSetupFilename))
	if _, err := store.register("owner@example.com", "owner password", code); err == nil {
		t.Fatal("register succeeded although the store could not be saved")
	}
	if len(store.accounts()) != 0 {
		t.Fatal("the failed registration is visible in memory")
	}
}
