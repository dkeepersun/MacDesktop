package main

import (
	"context"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/http/cookiejar"
	"net/http/httptest"
	"net/url"
	"path/filepath"
	"regexp"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/coder/websocket"
	"golang.org/x/crypto/bcrypt"
)

type consoleTest struct {
	t         *testing.T
	server    *httptest.Server
	store     *accountStore
	signaling *signaling
	clock     *testClock
	// dataDir holds the event log's events/.
	dataDir string
	console *adminConsole
	// The expiry of the TLS certificate the console reports; unset serves without TLS.
	certificateExpiry atomic.Pointer[time.Time]
	// Runs inside a sign-in between its password check and its session (adminConsole.signInChecked).
	signInChecked atomic.Pointer[func()]
}

func newConsoleTest(t *testing.T) *consoleTest {
	t.Helper()
	return newConfiguredConsoleTest(t, nil)
}

// newConfiguredConsoleTest runs configure on the signaling and the account store before the server starts.
func newConfiguredConsoleTest(t *testing.T, configure func(*signaling, *accountStore)) *consoleTest {
	t.Helper()
	clock := &testClock{now: time.Date(2026, 11, 29, 0, 0, 0, 0, time.UTC)}
	store := newMemoryAccountStore()
	store.now = clock.Now
	store.passwordCost = bcrypt.MinCost
	signaling := newSignaling(turnConfig{})
	signaling.accounts = testDeviceAccounts{next: store}
	signaling.statsClock = clock.Now
	dataDir := t.TempDir()
	// The writer starts after configure, which may change the log's limits.
	signaling.events = newIdleEventLog(dataDir, eventQueueSize, clock.Now)
	signaling.events.alerted = signaling.notifyAdminOfAlert
	t.Cleanup(signaling.events.close)
	mux := http.NewServeMux()
	mux.Handle("/api/accounts/", newAccountsHandler(store, signaling.events))
	console := newAdminConsole(signaling, store)
	console.eventsCheck = 20 * time.Millisecond
	c := &consoleTest{t: t, store: store, signaling: signaling, clock: clock, dataDir: dataDir, console: console}
	console.certificateExpiry = func() time.Time {
		if expiry := c.certificateExpiry.Load(); expiry != nil {
			return *expiry
		}
		return time.Time{}
	}
	// Set before the server starts; tests swap the hook atomically while it runs.
	console.signInChecked = func() {
		if hook := c.signInChecked.Swap(nil); hook != nil {
			(*hook)()
		}
	}
	if configure != nil {
		configure(signaling, store)
	}
	go signaling.events.write()
	console.register(mux)
	mux.Handle("/", signaling.handler())
	server := httptest.NewServer(mux)
	t.Cleanup(server.Close)
	c.server = server
	return c
}

// browser returns a client with its own cookies that does not follow redirects.
func (c *consoleTest) browser() *http.Client {
	jar, _ := cookiejar.New(nil)
	return &http.Client{
		Jar:           jar,
		Timeout:       5 * time.Second,
		CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse },
	}
}

func (c *consoleTest) get(client *http.Client, path string) (int, string) {
	c.t.Helper()
	response, err := client.Get(c.server.URL + path)
	if err != nil {
		c.t.Fatal(err)
	}
	defer response.Body.Close()
	body, _ := io.ReadAll(response.Body)
	return response.StatusCode, string(body)
}

func (c *consoleTest) postForm(client *http.Client, path, origin string, form url.Values) (*http.Response, string) {
	c.t.Helper()
	request, _ := http.NewRequest(http.MethodPost, c.server.URL+path, strings.NewReader(form.Encode()))
	request.Header.Set("Content-Type", "application/x-www-form-urlencoded")
	if origin != "" {
		request.Header.Set("Origin", origin)
	}
	response, err := client.Do(request)
	if err != nil {
		c.t.Fatal(err)
	}
	defer response.Body.Close()
	body, _ := io.ReadAll(response.Body)
	return response, string(body)
}

// post sends a same-origin form with the page's CSRF token, as the console's own forms do.
func (c *consoleTest) post(client *http.Client, path string, form url.Values) (*http.Response, string) {
	c.t.Helper()
	if form == nil {
		form = url.Values{}
	}
	if form.Get("csrf") == "" {
		form.Set("csrf", c.csrf(client))
	}
	return c.postForm(client, path, c.server.URL, form)
}

var csrfField = regexp.MustCompile(`name="csrf" value="([^"]+)"`)

func (c *consoleTest) csrf(client *http.Client) string {
	c.t.Helper()
	_, page := c.get(client, "/")
	match := csrfField.FindStringSubmatch(page)
	if match == nil {
		c.t.Fatal("console page has no CSRF token")
	}
	return match[1]
}

const testAdminPassword = "admin password"

// signInAdmin creates the user owner@example.com, signs the admin in with the initial password,
// changes it to testAdminPassword and returns the signed-in browser.
func (c *consoleTest) signInAdmin() *http.Client {
	c.t.Helper()
	if _, err := c.store.createAccount("owner@example.com", "owner password"); err != nil {
		c.t.Fatal(err)
	}
	client, response, _ := c.signIn(adminUsername, initialAdminPassword)
	if response.StatusCode != http.StatusSeeOther {
		c.t.Fatalf("admin sign-in returned %s", response.Status)
	}
	c.post(client, "/admin/password", url.Values{"current": {initialAdminPassword},
		"password": {testAdminPassword}, "confirm": {testAdminPassword}})
	if c.store.adminMustChangePassword() {
		c.t.Fatal("the initial admin password was not changed")
	}
	return client
}

func (c *consoleTest) signIn(username, password string) (*http.Client, *http.Response, string) {
	c.t.Helper()
	client := c.browser()
	response, body := c.postForm(client, "/admin/login", c.server.URL, url.Values{"username": {username}, "password": {password}})
	return client, response, body
}

func TestConsoleAsksForTheAdminAndHidesEverythingElse(t *testing.T) {
	c := newConsoleTest(t)
	connectTestDevices(t, c.server.URL)
	stranger := c.browser()

	_, page := c.get(stranger, "/")
	if !strings.Contains(page, `action="/admin/login"`) || strings.Contains(page, "Mac mini") {
		t.Fatal("a signed-out visitor must see only the login form")
	}
	if status, _ := c.get(stranger, "/events"); status != http.StatusUnauthorized {
		t.Fatalf("GET /events without a session = %d", status)
	}
	for _, path := range []string{"/admin/accounts", "/admin/accounts/delete", "/admin/accounts/reset-password",
		"/admin/password", "/admin/devices/remove", "/admin/logout"} {
		response, _ := c.postForm(stranger, path, c.server.URL, url.Values{"csrf": {"guess"},
			"email": {"stranger@example.com"}, "password": {"long enough"}})
		if response.StatusCode != http.StatusUnauthorized {
			t.Errorf("POST %s without a session = %s", path, response.Status)
		}
	}
	if len(c.store.accounts()) != 0 {
		t.Fatal("a signed-out request created an account")
	}
	// The setup form of the owner-account console is gone.
	if response, _ := c.postForm(stranger, "/admin/setup", c.server.URL, url.Values{"email": {"x@example.com"},
		"password": {"long enough"}}); response.StatusCode == http.StatusSeeOther || len(c.store.accounts()) != 0 {
		t.Fatalf("POST /admin/setup = %s", response.Status)
	}
	admin := c.signInAdmin()
	_, page = c.get(admin, "/")
	if !strings.Contains(page, "Mac mini") || !strings.Contains(page, "owner@example.com") {
		t.Fatal("the signed-in admin does not see devices and users")
	}
}

func TestConsoleCookieIsHttpOnlyAndStrict(t *testing.T) {
	c := newConsoleTest(t)
	_, response, _ := c.signIn(adminUsername, initialAdminPassword)
	cookies := response.Cookies()
	if len(cookies) != 1 || cookies[0].Name != adminCookieName || !cookies[0].HttpOnly ||
		cookies[0].SameSite != http.SameSiteStrictMode || cookies[0].Secure {
		t.Fatalf("cookie over plain HTTP = %+v", cookies)
	}
}

func TestOnlyTheAdminCanSignIn(t *testing.T) {
	c := newConsoleTest(t)
	c.signInAdmin()
	for _, attempt := range []struct{ username, password string }{
		{"owner@example.com", "owner password"}, {adminUsername, "wrong password"}, {adminUsername, initialAdminPassword},
	} {
		_, response, body := c.signIn(attempt.username, attempt.password)
		if response.StatusCode != http.StatusUnauthorized || !strings.Contains(body, "用户名或密码不对") {
			t.Fatalf("sign-in as %q: %s", attempt.username, response.Status)
		}
		if len(response.Cookies()) != 0 {
			t.Fatal("a failed sign-in set a cookie")
		}
	}
	client, response, _ := c.signIn(" Admin ", testAdminPassword)
	if response.StatusCode != http.StatusSeeOther {
		t.Fatalf("admin sign-in: %s", response.Status)
	}
	if _, page := c.get(client, "/"); !strings.Contains(page, "owner@example.com") {
		t.Fatal("the admin console does not list users")
	}
}

func TestTheInitialAdminPasswordMustBeChangedBeforeAnythingElse(t *testing.T) {
	c := newConsoleTest(t)
	connectTestDevices(t, c.server.URL)
	admin, response, _ := c.signIn(adminUsername, initialAdminPassword)
	if response.StatusCode != http.StatusSeeOther {
		t.Fatalf("sign-in with the initial password: %s", response.Status)
	}
	other, _, _ := c.signIn(adminUsername, initialAdminPassword)
	_, page := c.get(admin, "/")
	if !strings.Contains(page, "先修改 admin 的密码") || strings.Contains(page, "Mac mini") || strings.Contains(page, `action="/admin/accounts"`) {
		t.Fatal("with the initial password the console must show only the password form")
	}
	if status, _ := c.get(admin, "/events"); status != http.StatusUnauthorized {
		t.Fatalf("GET /events before the change = %d", status)
	}
	for _, path := range []string{"/admin/accounts", "/admin/accounts/delete", "/admin/accounts/reset-password", "/admin/devices/remove"} {
		response, _ := c.post(admin, path, url.Values{"email": {"friend@example.com"}, "password": {"long enough"},
			"role": {"host"}, "installationId": {"host-1"}})
		if response.StatusCode != http.StatusForbidden {
			t.Errorf("POST %s before the change = %s", path, response.Status)
		}
	}
	if len(c.store.accounts()) != 0 || len(c.signaling.registeredDevices()) != 2 {
		t.Fatal("an action ran before the initial password was changed")
	}

	for _, form := range []url.Values{
		{"current": {initialAdminPassword}, "password": {"admin password"}, "confirm": {"other password"}},
		{"current": {initialAdminPassword}, "password": {"short"}, "confirm": {"short"}},
		{"current": {"wrong password"}, "password": {"admin password"}, "confirm": {"admin password"}},
	} {
		c.post(admin, "/admin/password", form)
		if _, page := c.get(admin, "/"); !strings.Contains(page, "先修改 admin 的密码") || !strings.Contains(page, `class="error"`) {
			t.Fatalf("a rejected change %v did not show an error on the password form", form)
		}
	}
	c.post(admin, "/admin/password", url.Values{"current": {initialAdminPassword},
		"password": {"admin password"}, "confirm": {"admin password"}})
	if _, page := c.get(admin, "/"); !strings.Contains(page, "admin 的密码已修改") || !strings.Contains(page, "Mac mini") {
		t.Fatal("after the change the console does not open")
	}
	if _, page := c.get(other, "/"); !strings.Contains(page, `action="/admin/login"`) {
		t.Fatal("the other browser is still signed in with the initial password")
	}
	if _, response, _ := c.signIn(adminUsername, initialAdminPassword); response.StatusCode != http.StatusUnauthorized {
		t.Fatalf("the initial password still signs in: %s", response.Status)
	}
}

func TestConsoleCreatesUsersWhoSignInToTheApps(t *testing.T) {
	c := newConsoleTest(t)
	admin := c.signInAdmin()
	c.post(admin, "/admin/accounts", url.Values{"email": {" Friend@Example.com "}, "password": {"friend password"}})
	if _, page := c.get(admin, "/"); !strings.Contains(page, "已创建使用者 friend@example.com") {
		t.Fatal("no notice after creating a user")
	}
	a := &accountsTest{t: t, store: c.store, server: c.server}
	if status, _, body := a.login("friend@example.com", "friend password", testHost); status != http.StatusOK {
		t.Fatalf("the new user cannot sign in: %d %v", status, body)
	}
	for form, notice := range map[[2]string]string{
		{"friend@example.com", "another password"}: "这个邮箱已经有使用者了",
		{"not-an-email", "long enough"}:            "邮箱格式不对",
		{"third@example.com", "short"}:             "密码至少 8 个字符",
	} {
		c.post(admin, "/admin/accounts", url.Values{"email": {form[0]}, "password": {form[1]}})
		if _, page := c.get(admin, "/"); !strings.Contains(page, notice) {
			t.Errorf("creating %q did not show %q", form[0], notice)
		}
	}
	if len(c.store.accounts()) != 2 {
		t.Fatalf("users: %+v", c.store.accounts())
	}
}

func TestDeletingAUserDisconnectsItsDevicesAndRevokesTheirCredentials(t *testing.T) {
	c := newConsoleTest(t)
	c.signaling.accounts = c.store
	admin := c.signInAdmin()
	friend, err := c.store.createAccount("friend@example.com", "friend password")
	if err != nil {
		t.Fatal(err)
	}
	login := func(email, password string, role deviceRole, id, name string) (*websocket.Conn, string) {
		credential, _, err := c.store.login(email, password, deviceInfo{Role: role, InstallationID: id, Name: name})
		if err != nil {
			t.Fatal(err)
		}
		return connectDevice(t, c.server.URL, role, id, name, credential, false), credential
	}
	friendHost, hostCredential := login("friend@example.com", "friend password", roleHost, "host-1", "Friend Mac mini")
	friendController, _ := login("friend@example.com", "friend password", roleController, "controller-1", "Friend MacBook")
	ownerController, _ := login("owner@example.com", "owner password", roleController, "controller-owner", "Owner MacBook")
	expectDevicesEventually(t, friendController,
		device{Role: roleController, InstallationID: "controller-1", Name: "Friend MacBook", Online: true},
		device{Role: roleHost, InstallationID: "host-1", Name: "Friend Mac mini", Online: true})
	expectDevicesEventually(t, ownerController,
		device{Role: roleController, InstallationID: "controller-owner", Name: "Owner MacBook", Online: true})
	id := startSession(t, friendHost, friendController)

	c.post(admin, "/admin/accounts/delete", url.Values{"accountId": {friend.ID}})
	expectClose(t, friendHost, deviceRemoved, time.Second)
	expectClose(t, friendController, deviceRemoved, time.Second)
	if _, ok := c.store.authenticate(hostCredential); ok {
		t.Fatal("the deleted user's host credential still authenticates")
	}
	_, page := c.get(admin, "/")
	if !strings.Contains(page, "已删除使用者 friend@example.com") || strings.Contains(page, "Friend Mac mini") {
		t.Fatal("the deleted user or its devices are still listed")
	}
	if devices := c.signaling.registeredDevices(); len(devices) != 1 || devices[0].InstallationID != "controller-owner" {
		t.Fatalf("devices left: %+v", devices)
	}
	if sessions := c.signaling.adminSnapshot().Sessions; len(sessions) != 0 {
		t.Fatalf("session %s still listed: %+v", id, sessions)
	}
	// Another user's controller stays connected.
	ctx, cancel := context.WithTimeout(t.Context(), 200*time.Millisecond)
	defer cancel()
	if _, _, err := ownerController.Read(ctx); !errors.Is(err, context.DeadlineExceeded) {
		t.Fatalf("another user's controller was affected: %v", err)
	}
	// The host cannot come back with its old credential.
	expectClose(t, connectDevice(t, c.server.URL, roleHost, "host-1", "Friend Mac mini", hostCredential, false),
		invalidDeviceCredential, time.Second)
	c.post(admin, "/admin/accounts/delete", url.Values{"accountId": {friend.ID}})
	if _, page := c.get(admin, "/"); !strings.Contains(page, "这个使用者已经不在了") {
		t.Fatal("deleting twice did not say the user is gone")
	}
}

func TestDeletingAUserChangesNothingWhenTheAccountsCannotBeSaved(t *testing.T) {
	c := newConsoleTest(t)
	c.signaling.accounts = c.store
	dir := t.TempDir()
	accountsPath := filepath.Join(dir, accountStoreFilename)
	c.store.path = accountsPath
	admin := c.signInAdmin()
	friend, _ := c.store.createAccount("friend@example.com", "friend password")
	credential, _, err := c.store.login("friend@example.com", "friend password", testHost)
	if err != nil {
		t.Fatal(err)
	}
	host := connectDevice(t, c.server.URL, roleHost, testHost.InstallationID, testHost.Name, credential, false)
	waitForDevices(t, c.signaling, func(devices []registeredDeviceSnapshot) bool { return len(devices) == 1 && devices[0].Online })

	restore := blockRegistryReplacement(t, accountsPath)
	c.post(admin, "/admin/accounts/delete", url.Values{"accountId": {friend.ID}})
	if _, page := c.get(admin, "/"); !strings.Contains(page, "没能删除使用者") || !strings.Contains(page, "friend@example.com") {
		t.Fatal("the console did not report the failed deletion")
	}
	if _, ok := c.store.authenticate(credential); !ok {
		t.Fatal("the failed deletion revoked the credential")
	}
	// A read that times out would close the connection, so check the registry instead.
	if devices := c.signaling.registeredDevices(); len(devices) != 1 || !devices[0].Online {
		t.Fatalf("the failed deletion disconnected the host: %+v", devices)
	}
	restore()
	c.post(admin, "/admin/accounts/delete", url.Values{"accountId": {friend.ID}})
	expectClose(t, host, deviceRemoved, time.Second)
}

func TestAdminSignInFailuresAreLimited(t *testing.T) {
	c := newConsoleTest(t)
	c.signInAdmin()
	for range maxFailuresPerAccount {
		c.signIn(adminUsername, "wrong password")
	}
	_, response, body := c.signIn(adminUsername, testAdminPassword)
	if response.StatusCode != http.StatusTooManyRequests || !strings.Contains(body, "尝试次数过多") {
		t.Fatalf("sign-in after repeated failures: %s", response.Status)
	}
}

func TestConsoleRejectsCrossSiteAndTokenlessWrites(t *testing.T) {
	c := newConsoleTest(t)
	owner := c.signInAdmin()
	token := c.csrf(owner)

	for name, origin := range map[string]string{
		"foreign origin": "https://evil.example",
		"other port":     strings.Replace(c.server.URL, "127.0.0.1:", "127.0.0.1:1", 1),
		"no origin":      "",
	} {
		response, _ := c.postForm(owner, "/admin/accounts", origin, url.Values{"csrf": {token},
			"email": {"friend@example.com"}, "password": {"long enough"}})
		if response.StatusCode != http.StatusForbidden {
			t.Errorf("%s: %s", name, response.Status)
		}
	}
	for name, form := range map[string]url.Values{"missing token": {}, "wrong token": {"csrf": {"x" + token}}} {
		form.Set("email", "friend@example.com")
		form.Set("password", "long enough")
		response, _ := c.postForm(owner, "/admin/accounts", c.server.URL, form)
		if response.StatusCode != http.StatusForbidden {
			t.Errorf("%s: %s", name, response.Status)
		}
	}
	// The sign-in form checks the origin too (login CSRF).
	response, _ := c.postForm(c.browser(), "/admin/login", "https://evil.example",
		url.Values{"username": {adminUsername}, "password": {testAdminPassword}})
	if response.StatusCode != http.StatusForbidden {
		t.Errorf("cross-site sign-in: %s", response.Status)
	}
	if len(c.store.accounts()) != 1 {
		t.Fatal("a rejected request created an account")
	}

	// A Referer works when Origin is missing.
	request, _ := http.NewRequest(http.MethodPost, c.server.URL+"/admin/accounts", strings.NewReader("csrf="+url.QueryEscape(token)+
		"&email=friend%40example.com&password=long+enough"))
	request.Header.Set("Content-Type", "application/x-www-form-urlencoded")
	request.Header.Set("Referer", c.server.URL+"/")
	if response, err := owner.Do(request); err != nil || response.StatusCode != http.StatusSeeOther {
		t.Fatalf("same-origin Referer: %v %v", response, err)
	}
}

var temporaryPasswordShown = regexp.MustCompile(`的新密码[^<]*</p>\s*<p><code>([^<]+)</code>`)

func TestConsoleResetsAnotherAccountsPassword(t *testing.T) {
	c := newConsoleTest(t)
	owner := c.signInAdmin()
	friend, _ := c.store.createAccount("friend@example.com", "friend password")

	c.post(owner, "/admin/accounts/reset-password", url.Values{"accountId": {friend.ID}})
	_, page := c.get(owner, "/")
	match := temporaryPasswordShown.FindStringSubmatch(page)
	if match == nil || !strings.Contains(page, "friend@example.com 的新密码") {
		t.Fatal("the temporary password is not shown")
	}
	if _, err := c.store.checkPassword("friend@example.com", "friend password"); err == nil {
		t.Fatal("the old password still works")
	}
	if _, err := c.store.checkPassword("friend@example.com", match[1]); err != nil {
		t.Fatalf("the temporary password does not work: %v", err)
	}

}

func TestAdminChangesTheirPasswordAndOtherConsolesSignOut(t *testing.T) {
	c := newConsoleTest(t)
	admin := c.signInAdmin()
	other, _, _ := c.signIn(adminUsername, testAdminPassword)
	oldCSRF := c.csrf(other)

	c.post(admin, "/admin/password", url.Values{"current": {"wrong password"}, "password": {"new password"}, "confirm": {"new password"}})
	if _, page := c.get(admin, "/"); !strings.Contains(page, "用户名或密码不对") {
		t.Fatal("a wrong current password was accepted")
	}
	c.post(admin, "/admin/password", url.Values{"current": {testAdminPassword}, "password": {"new password"}, "confirm": {"new password"}})
	if _, page := c.get(admin, "/"); !strings.Contains(page, "admin 的密码已修改") {
		t.Fatal("no notice after changing the password")
	}
	if _, page := c.get(other, "/"); !strings.Contains(page, `action="/admin/login"`) {
		t.Fatal("the other console is still signed in")
	}
	response, _ := c.postForm(other, "/admin/login", c.server.URL, url.Values{
		"username": {adminUsername}, "password": {"new password"},
	})
	if response.StatusCode != http.StatusSeeOther {
		t.Fatalf("sign-in with the new password: %s", response.Status)
	}
	if c.csrf(other) == oldCSRF {
		t.Fatal("sign-in after the password change kept the other browser's old session")
	}
}

func TestRemovingADeviceInTheConsoleClosesItsConnectionAndRevokesItsCredential(t *testing.T) {
	c := newConsoleTest(t)
	owner := c.signInAdmin()
	host, controller := connectTestDevices(t, c.server.URL)
	startSession(t, host, controller)
	_, _, body := (&accountsTest{t: t, store: c.store, server: c.server}).login("owner@example.com", "owner password", testHost)
	credential := body["deviceCredential"].(string)

	removedAt := time.Now()
	c.post(owner, "/admin/devices/remove", url.Values{"role": {"host"}, "installationId": {"host-1"}})

	ctx, cancel := context.WithTimeout(t.Context(), time.Second)
	defer cancel()
	for {
		if _, _, err := host.Read(ctx); err != nil {
			if got := websocket.CloseStatus(err); got != deviceRemoved {
				t.Fatalf("host connection closed with %d (%v), want %d", got, err, deviceRemoved)
			}
			break
		}
	}
	if elapsed := time.Since(removedAt); elapsed > time.Second {
		t.Fatalf("closing took %v", elapsed)
	}
	if _, ok := c.store.authenticate(credential); ok {
		t.Fatal("the removed host's credential still authenticates")
	}
	_, page := c.get(owner, "/")
	if strings.Contains(page, "Mac mini") || !strings.Contains(page, "设备已移除") {
		t.Fatal("the removed host is still listed")
	}
	// The controller learns that the session ended and that the host is gone.
	ended := receive[sessionEnded](t, controller)
	if ended.Type != typeSessionEnded || ended.Reason != reasonHostDisconnected {
		t.Fatalf("controller got %+v", ended)
	}
	expectDeviceList(t, controller, device{Role: roleController, InstallationID: "controller-1", Name: "MacBook", Online: true})
}

func TestDeviceRemovalLeavesCredentialAndSessionIntactWhenTheRegistryCannotBeWritten(t *testing.T) {
	console := newConsoleTest(t)
	dir := t.TempDir()
	if err := console.signaling.loadDeviceRegistry(dir); err != nil {
		t.Fatal(err)
	}
	owner := console.signInAdmin()
	host, controller := connectTestDevices(t, console.server.URL)
	id := startSession(t, host, controller)
	_, _, body := (&accountsTest{t: t, store: console.store, server: console.server}).login(
		"owner@example.com", "owner password", testHost,
	)
	credential := body["deviceCredential"].(string)
	restore := blockRegistryReplacement(t, filepath.Join(dir, deviceRegistryFilename))
	form := url.Values{"role": {"host"}, "installationId": {"host-1"}}
	console.post(owner, "/admin/devices/remove", form)
	if _, page := console.get(owner, "/"); !strings.Contains(page, "没能移除设备") {
		t.Fatal("the console did not report the registry write failure")
	}
	if _, valid := console.store.authenticate(credential); !valid {
		t.Fatal("registry failure committed a partial credential revocation")
	}
	answer := sessionDescription{envelope: envelope{Type: typeAnswer}, SessionID: id, SDP: "retained"}
	send(t, controller, answer)
	expect(t, host, answer)

	restore()
	console.post(owner, "/admin/devices/remove", form)
	if _, valid := console.store.authenticate(credential); valid {
		t.Fatal("the successful retry did not revoke the credential")
	}
	expect(t, controller, sessionEnded{envelope: envelope{Type: typeSessionEnded}, SessionID: id, Reason: reasonHostDisconnected})
	ctx, cancel := context.WithTimeout(t.Context(), time.Second)
	defer cancel()
	if _, _, err := host.Read(ctx); websocket.CloseStatus(err) != deviceRemoved {
		t.Fatalf("expected the revoked host to be closed with %d, got %v", deviceRemoved, err)
	}
	reloaded := newTestSignaling(turnConfig{})
	if err := reloaded.loadDeviceRegistry(dir); err != nil {
		t.Fatal(err)
	}
	if entries := reloaded.registeredDevices(); len(entries) != 1 || entries[0].Role != roleController {
		t.Fatalf("the retry did not persist removal: %+v", entries)
	}
	if err := console.signaling.saveDeviceRegistryOnShutdown(); err != nil {
		t.Fatal(err)
	}
}

func TestDeviceRemovalLeavesRegistrationAndSessionIntactWhenTheCredentialCannotBeRevoked(t *testing.T) {
	console := newConsoleTest(t)
	dir := t.TempDir()
	if err := console.signaling.loadDeviceRegistry(dir); err != nil {
		t.Fatal(err)
	}
	accountsPath := filepath.Join(dir, accountStoreFilename)
	console.store.path = accountsPath
	owner := console.signInAdmin()
	host, controller := connectTestDevices(t, console.server.URL)
	id := startSession(t, host, controller)
	_, _, body := (&accountsTest{t: t, store: console.store, server: console.server}).login(
		"owner@example.com", "owner password", testHost,
	)
	credential := body["deviceCredential"].(string)
	restore := blockRegistryReplacement(t, accountsPath)
	form := url.Values{"role": {"host"}, "installationId": {"host-1"}}
	console.post(owner, "/admin/devices/remove", form)
	if _, page := console.get(owner, "/"); !strings.Contains(page, "没能移除设备") || !strings.Contains(page, "Mac mini") {
		t.Fatal("the console did not report that the host is still there")
	}
	if _, valid := console.store.authenticate(credential); !valid {
		t.Fatal("the failed revocation still invalidated the credential")
	}
	// The session and the host's connection are untouched, so nothing reaches the controller.
	answer := sessionDescription{envelope: envelope{Type: typeAnswer}, SessionID: id, SDP: "retained"}
	send(t, controller, answer)
	expect(t, host, answer)
	reloaded := newTestSignaling(turnConfig{})
	if err := reloaded.loadDeviceRegistry(dir); err != nil {
		t.Fatal(err)
	}
	if entries := reloaded.registeredDevices(); len(entries) != 2 {
		t.Fatalf("the failed removal left the registry without the host: %+v", entries)
	}

	restore()
	console.post(owner, "/admin/devices/remove", form)
	if _, page := console.get(owner, "/"); !strings.Contains(page, "设备已移除") {
		t.Fatal("the console did not report the successful retry")
	}
	if _, valid := console.store.authenticate(credential); valid {
		t.Fatal("the successful retry did not revoke the credential")
	}
	expect(t, controller, sessionEnded{envelope: envelope{Type: typeSessionEnded}, SessionID: id, Reason: reasonHostDisconnected})
	ctx, cancel := context.WithTimeout(t.Context(), time.Second)
	defer cancel()
	if _, _, err := host.Read(ctx); websocket.CloseStatus(err) != deviceRemoved {
		t.Fatalf("expected the removed host to be closed with %d, got %v", deviceRemoved, err)
	}
	reloaded = newTestSignaling(turnConfig{})
	if err := reloaded.loadDeviceRegistry(dir); err != nil {
		t.Fatal(err)
	}
	if entries := reloaded.registeredDevices(); len(entries) != 1 || entries[0].Role != roleController {
		t.Fatalf("the retry did not persist removal: %+v", entries)
	}
	if err := console.signaling.saveDeviceRegistryOnShutdown(); err != nil {
		t.Fatal(err)
	}
}

func TestConsoleRemovalEndsAResumableSessionAcrossSignalingLoss(t *testing.T) {
	for _, test := range []struct {
		name              string
		controllerOffline bool
	}{
		{name: "both offline", controllerOffline: true},
		{name: "controller reconnects after removal"},
	} {
		t.Run(test.name, func(t *testing.T) {
			consoleRemovalEndsAResumableSession(t, test.controllerOffline)
		})
	}
}

func consoleRemovalEndsAResumableSession(t *testing.T, controllerOffline bool) {
	t.Helper()
	c := newConsoleTest(t)
	owner := c.signInAdmin()
	hostDevice := device{Role: roleHost, InstallationID: "host-1", Name: "Mac mini", Online: true}
	controllerDevice := device{Role: roleController, InstallationID: "controller-1", Name: "MacBook", Online: true}
	host, controller, id := startResumableSession(t, c.server, hostDevice, controllerDevice)
	observer := dialPeer(t, c.server)
	observerDevice := device{Role: roleController, InstallationID: "controller-2", Name: "Observer", Online: true}
	registerPeer(t, observer, typeRegisterController, observerDevice.InstallationID, observerDevice.Name)
	expectDeviceList(t, observer, controllerDevice, observerDevice, hostDevice)
	expectDeviceList(t, controller, controllerDevice, observerDevice, hostDevice)

	host.CloseNow()
	hostDevice.Online = false
	expectDeviceList(t, observer, controllerDevice, observerDevice, hostDevice)
	expectDeviceList(t, controller, controllerDevice, observerDevice, hostDevice)
	if controllerOffline {
		controller.CloseNow()
		controllerDevice.Online = false
		expectDeviceList(t, observer, controllerDevice, observerDevice, hostDevice)
	}

	response, _ := c.post(owner, "/admin/devices/remove", url.Values{"role": {"host"}, "installationId": {"host-1"}})
	if response.StatusCode != http.StatusSeeOther {
		t.Fatalf("device removal returned %s", response.Status)
	}
	expectDeviceList(t, observer, controllerDevice, observerDevice)

	ended := sessionEnded{envelope: envelope{Type: typeSessionEnded}, SessionID: id, Reason: reasonHostDisconnected}
	if !controllerOffline {
		expect(t, controller, ended)
		expectDeviceList(t, controller, controllerDevice, observerDevice)
	}
	controllerDevice.Online = true
	// A replacement socket can still claim the session if its predecessor missed the end.
	for _, claim := range []string{id, id, "", ""} {
		restored := dialPeer(t, c.server)
		peerID := ""
		if claim != "" {
			peerID = hostDevice.InstallationID
		}
		registerResumable(t, restored, typeRegisterController, controllerDevice.InstallationID, controllerDevice.Name, claim, peerID)
		expect(t, restored, ended)
		expectDeviceList(t, restored, controllerDevice, observerDevice)
	}
}

func TestConsoleRemovalRejectsAWaitingSessionResume(t *testing.T) {
	for _, removed := range []deviceRole{roleHost, roleController} {
		t.Run(string(removed), func(t *testing.T) {
			consoleRemovalRejectsAWaitingSessionResume(t, removed)
		})
	}
}

func TestConsoleRemovalPreventsSessionRecoveryAcrossRestart(t *testing.T) {
	for _, removed := range []deviceRole{roleHost, roleController} {
		for _, restartFirst := range []bool{false, true} {
			order := "remove then restart"
			if restartFirst {
				order = "restart then remove"
			}
			t.Run(string(removed)+"/"+order, func(t *testing.T) {
				testConsoleRemovalAcrossRestart(t, removed, restartFirst)
			})
		}
	}
}

func testConsoleRemovalAcrossRestart(t *testing.T, removed deviceRole, restartFirst bool) {
	t.Helper()
	dir := t.TempDir()
	boot := func() (*consoleTest, *http.Client) {
		console := newConsoleTest(t)
		if err := console.signaling.loadDeviceRegistry(dir); err != nil {
			t.Fatal(err)
		}
		return console, console.signInAdmin()
	}
	hostDevice := device{Role: roleHost, InstallationID: "host-1", Name: "Mac mini", Online: true}
	controllerDevice := device{Role: roleController, InstallationID: "controller-1", Name: "MacBook", Online: true}
	console, owner := boot()
	host, controller, id := startResumableSession(t, console.server, hostDevice, controllerDevice)
	if restartFirst {
		if err := console.signaling.saveDeviceRegistryOnShutdown(); err != nil {
			t.Fatal(err)
		}
		host.CloseNow()
		controller.CloseNow()
		console.server.Close()
		console, owner = boot()
	}
	installationID := hostDevice.InstallationID
	if removed == roleController {
		installationID = controllerDevice.InstallationID
	}
	console.post(owner, "/admin/devices/remove", url.Values{"role": {string(removed)}, "installationId": {installationID}})
	if _, page := console.get(owner, "/"); !strings.Contains(page, "设备已移除") {
		t.Fatal("the admin console did not confirm device removal")
	}
	if !restartFirst {
		if err := console.signaling.saveDeviceRegistryOnShutdown(); err != nil {
			t.Fatal(err)
		}
		host.CloseNow()
		controller.CloseNow()
		console.server.Close()
		console, _ = boot()
	}

	host, controller = dialPeer(t, console.server), dialPeer(t, console.server)
	registerResumable(t, controller, typeRegisterController, controllerDevice.InstallationID, controllerDevice.Name, id, hostDevice.InstallationID)
	expect(t, controller, interruptedSession(id))
	receive[deviceList](t, controller)
	registerResumable(t, host, typeRegisterHost, hostDevice.InstallationID, hostDevice.Name, id, controllerDevice.InstallationID)
	expectDeviceList(t, controller, controllerDevice, hostDevice)
	expect(t, host, interruptedSession(id))
	if next := startSession(t, host, controller); next == id {
		t.Fatal("the removed session was reused")
	}
	if err := console.signaling.saveDeviceRegistryOnShutdown(); err != nil {
		t.Fatal(err)
	}
}

func consoleRemovalRejectsAWaitingSessionResume(t *testing.T, removed deviceRole) {
	t.Helper()
	c := newConsoleTest(t)
	owner := c.signInAdmin()
	host := dialPeer(t, c.server)
	controller := dialPeer(t, c.server)
	hostDevice := device{Role: roleHost, InstallationID: "host-1", Name: "Mac mini", Online: true}
	controllerDevice := device{Role: roleController, InstallationID: "controller-1", Name: "MacBook", Online: true}
	registerResumable(t, controller, typeRegisterController, controllerDevice.InstallationID, controllerDevice.Name, "", "")
	expectDeviceList(t, controller, controllerDevice)
	registerResumable(t, host, typeRegisterHost, hostDevice.InstallationID, hostDevice.Name, "", "")
	expectDeviceList(t, controller, controllerDevice, hostDevice)
	host.CloseNow()
	hostDevice.Online = false
	expectDeviceList(t, controller, controllerDevice, hostDevice)

	restored := dialPeer(t, c.server)
	registerResumable(t, restored, typeRegisterController, controllerDevice.InstallationID, controllerDevice.Name, "retained", hostDevice.InstallationID)
	expectDeviceList(t, restored, controllerDevice, hostDevice)
	if removed == roleController {
		c.post(owner, "/admin/devices/remove", url.Values{"role": {"controller"}, "installationId": {"controller-1"}})
		restoredHost := dialPeer(t, c.server)
		registerResumable(t, restoredHost, typeRegisterHost, hostDevice.InstallationID, hostDevice.Name, "retained", controllerDevice.InstallationID)
		expect(t, restoredHost, sessionEnded{
			envelope: envelope{Type: typeSessionEnded}, SessionID: "retained", Reason: reasonControllerDisconnected,
		})
		return
	}
	c.post(owner, "/admin/devices/remove", url.Values{"role": {"host"}, "installationId": {"host-1"}})

	ended := sessionEnded{envelope: envelope{Type: typeSessionEnded}, SessionID: "retained", Reason: reasonHostDisconnected}
	expect(t, restored, ended)
	expectDeviceList(t, restored, controllerDevice)
	replacement := dialPeer(t, c.server)
	registerResumable(t, replacement, typeRegisterController, controllerDevice.InstallationID, controllerDevice.Name, "retained", hostDevice.InstallationID)
	expect(t, replacement, ended)
	expectDeviceList(t, replacement, controllerDevice)
}

func TestConsoleGroupsDevicesByAccount(t *testing.T) {
	c := newConsoleTest(t)
	owner := c.signInAdmin()
	connectTestDevices(t, c.server.URL)
	a := &accountsTest{t: t, store: c.store, server: c.server}
	a.login("owner@example.com", "owner password", deviceInfo{Role: roleController, InstallationID: "laptop", Name: "Owner laptop"})

	_, page := c.get(owner, "/")
	ownerGroup := strings.Index(page, "<h3>owner@example.com")
	unlinked := strings.Index(page, "<h3>未关联账号")
	laptop := strings.Index(page, "Owner laptop")
	mini := strings.Index(page, "Mac mini")
	if ownerGroup < 0 || unlinked < 0 || !(ownerGroup < laptop && laptop < unlinked && unlinked < mini) {
		t.Fatalf("groups out of order: owner %d laptop %d unlinked %d mini %d", ownerGroup, laptop, unlinked, mini)
	}
}

func TestConsoleShowsTheAppVersionOfEachDevice(t *testing.T) {
	c := newConsoleTest(t)
	owner := c.signInAdmin()
	controller := dialWebSocketPeer(t, c.server.URL, nil)
	send(t, controller, registration{
		envelope: envelope{Type: typeRegisterController}, Name: "MacBook", InstallationID: "controller-1",
		DeviceCredential: testCredential(roleController, "controller-1"), ProtocolVersion: 1, AppVersion: "0.1.0",
	})
	receive[deviceList](t, controller)
	host := dialWebSocketPeer(t, c.server.URL, nil)
	registerPeer(t, host, typeRegisterHost, "host-1", "Mac mini")
	receive[deviceList](t, controller)

	_, page := c.get(owner, "/")
	if !strings.Contains(page, `<th scope="col">App 版本</th>`) {
		t.Fatal("the device table has no App version column")
	}
	row := func(name string) string {
		start := strings.Index(page, "<td>"+name+"</td>")
		if start < 0 {
			t.Fatalf("no row for %s", name)
		}
		end := strings.Index(page[start:], "</tr>")
		return page[start : start+end]
	}
	if !strings.Contains(row("MacBook"), `<td>0.1.0 <span class="muted">· 协议 1</span></td>`) {
		t.Errorf("controller row does not show its App version: %s", row("MacBook"))
	}
	// A registration without a version shows a placeholder.
	if !strings.Contains(row("Mac mini"), "<td>—</td>") {
		t.Errorf("unversioned host row does not show a placeholder: %s", row("Mac mini"))
	}
}

func TestConsoleAcceptsTheFirstTabsFormAfterSigningInAgain(t *testing.T) {
	c := newConsoleTest(t)
	admin := c.signInAdmin()
	firstTabCSRF := c.csrf(admin)

	response, _ := c.postForm(admin, "/admin/login", c.server.URL, url.Values{
		"username": {adminUsername}, "password": {testAdminPassword},
	})
	if response.StatusCode != http.StatusSeeOther {
		t.Fatalf("second tab sign-in: %s", response.Status)
	}
	response, _ = c.postForm(admin, "/admin/login", c.server.URL, url.Values{
		"username": {adminUsername}, "password": {"wrong password"},
	})
	if response.StatusCode != http.StatusUnauthorized {
		t.Fatalf("sign-in with a valid session but a wrong password: %s", response.Status)
	}
	response, _ = c.post(admin, "/admin/accounts", url.Values{"csrf": {firstTabCSRF},
		"email": {"first-tab@example.com"}, "password": {"friend password"}})
	if response.StatusCode != http.StatusSeeOther {
		t.Fatalf("first tab's create-account form after second tab sign-in: %s", response.Status)
	}
	if _, page := c.get(admin, "/"); !strings.Contains(page, "已创建使用者 first-tab@example.com") {
		t.Fatal("the first tab's form did not create the user")
	}
}

func TestConsoleSessionsExpireAndSignOut(t *testing.T) {
	c := newConsoleTest(t)
	admin := c.signInAdmin()
	c.post(admin, "/admin/logout", nil)
	if _, page := c.get(admin, "/"); !strings.Contains(page, `action="/admin/login"`) {
		t.Fatal("still signed in after signing out")
	}
	admin, _, _ = c.signIn(adminUsername, testAdminPassword)
	oldCSRF := c.csrf(admin)
	c.clock.advance(adminSessionLifetime)
	response, _ := c.postForm(admin, "/admin/login", c.server.URL, url.Values{
		"username": {adminUsername}, "password": {testAdminPassword},
	})
	if response.StatusCode != http.StatusSeeOther || c.csrf(admin) == oldCSRF {
		t.Fatalf("sign-in at expiration must start a new session: %s", response.Status)
	}
	c.clock.advance(adminSessionLifetime)
	if _, page := c.get(admin, "/"); !strings.Contains(page, `action="/admin/login"`) {
		t.Fatal("still signed in after the session lifetime")
	}
}

func TestConsoleEscapesNamesAndEmails(t *testing.T) {
	c := newConsoleTest(t)
	owner := c.signInAdmin()
	peer := dialWebSocketPeer(t, c.server.URL, nil)
	registerPeer(t, peer, typeRegisterHost, "host-x", `<script>alert(1)</script>`)
	expectDeviceListEventually(t, c)
	_, page := c.get(owner, "/")
	if strings.Contains(page, "<script>alert(1)</script>") || !strings.Contains(page, "&lt;script&gt;alert(1)&lt;/script&gt;") {
		t.Fatal("device names are not escaped")
	}
}

func expectDeviceListEventually(t *testing.T, c *consoleTest) {
	t.Helper()
	deadline := time.Now().Add(5 * time.Second)
	for time.Now().Before(deadline) {
		if len(c.signaling.registeredDevices()) > 0 {
			return
		}
		time.Sleep(10 * time.Millisecond)
	}
	t.Fatal("the device did not register")
}

func TestConsoleAndAPIShareTheSignInLimitPerAddress(t *testing.T) {
	c := newConsoleTest(t)
	c.signInAdmin()
	a := &accountsTest{t: t, store: c.store, server: c.server}
	for i := range maxFailuresPerAddress {
		a.login(fmt.Sprintf("guess%d@example.com", i), "wrong password", testController)
	}
	_, response, _ := c.signIn(adminUsername, testAdminPassword)
	if response.StatusCode != http.StatusTooManyRequests {
		t.Fatalf("console sign-in after API failures from the same address: %s", response.Status)
	}
}

func TestChangingTheAdminPasswordLimitsGuessesAndKeepsUsersSignedIn(t *testing.T) {
	c := newConsoleTest(t)
	admin := c.signInAdmin()
	a := &accountsTest{t: t, store: c.store, server: c.server}
	_, _, body := a.login("owner@example.com", "owner password", testController)
	controller := body["deviceCredential"].(string)

	for range maxFailuresPerAccount {
		c.post(admin, "/admin/password", url.Values{"current": {"guess password"}, "password": {"new password"}, "confirm": {"new password"}})
	}
	c.post(admin, "/admin/password", url.Values{"current": {testAdminPassword}, "password": {"new password"}, "confirm": {"new password"}})
	if _, page := c.get(admin, "/"); !strings.Contains(page, "尝试次数过多") {
		t.Fatal("current-password guesses are not limited")
	}
	c.clock.advance(failureWindow)
	c.post(admin, "/admin/password", url.Values{"current": {testAdminPassword}, "password": {"new password"}, "confirm": {"new password"}})
	if _, err := c.store.checkAdmin(adminUsername, "new password"); err != nil {
		t.Fatalf("the admin password did not change: %v", err)
	}
	if _, ok := c.store.authenticate(controller); !ok {
		t.Fatal("changing the admin password signed a user's controller out")
	}
}

func TestOpenEventStreamsEndWhenTheSessionSignsOut(t *testing.T) {
	c := newConsoleTest(t)
	owner := c.signInAdmin()
	ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
	defer cancel()
	request, _ := http.NewRequestWithContext(ctx, http.MethodGet, c.server.URL+"/events", nil)
	response, err := owner.Do(request)
	if err != nil || response.StatusCode != http.StatusOK {
		t.Fatalf("GET /events: %v %v", response, err)
	}
	defer response.Body.Close()
	first := make([]byte, 64)
	if n, err := response.Body.Read(first); err != nil || !strings.HasPrefix(string(first[:n]), "data: ") {
		t.Fatalf("first event %q: %v", first[:n], err)
	}

	c.post(owner, "/admin/logout", nil)
	if _, err := io.ReadAll(response.Body); err != nil {
		t.Fatalf("the stream did not end cleanly: %v", err)
	}
	if ctx.Err() != nil {
		t.Fatal("the stream stayed open after signing out")
	}
}

func TestConsoleRejectsNullOriginForeignRefererAndAnotherSessionsToken(t *testing.T) {
	c := newConsoleTest(t)
	owner := c.signInAdmin()
	other, _, _ := c.signIn(adminUsername, testAdminPassword)
	otherToken := c.csrf(other)

	create := url.Values{"email": {"friend@example.com"}, "password": {"long enough"}}
	create.Set("csrf", c.csrf(owner))
	response, _ := c.postForm(owner, "/admin/accounts", "null", create)
	if response.StatusCode != http.StatusForbidden {
		t.Errorf("null origin: %s", response.Status)
	}
	request, _ := http.NewRequest(http.MethodPost, c.server.URL+"/admin/accounts", strings.NewReader(create.Encode()))
	request.Header.Set("Content-Type", "application/x-www-form-urlencoded")
	request.Header.Set("Referer", "https://evil.example/"+c.server.URL)
	if response, err := owner.Do(request); err != nil || response.StatusCode != http.StatusForbidden {
		t.Errorf("foreign Referer: %v %v", response, err)
	}
	create.Set("csrf", otherToken)
	response, _ = c.postForm(owner, "/admin/accounts", c.server.URL, create)
	if response.StatusCode != http.StatusForbidden {
		t.Errorf("another session's token: %s", response.Status)
	}
	if len(c.store.accounts()) != 1 {
		t.Fatal("a rejected request created an account")
	}
}

func TestConsoleRemovesAControllerAndAnOfflineDevice(t *testing.T) {
	c := newConsoleTest(t)
	owner := c.signInAdmin()
	host, controller := connectTestDevices(t, c.server.URL)
	if err := host.CloseNow(); err != nil {
		t.Fatal(err)
	}
	expectDeviceList(t, controller,
		device{Role: roleController, InstallationID: "controller-1", Name: "MacBook", Online: true},
		device{Role: roleHost, InstallationID: "host-1", Name: "Mac mini"})

	c.post(owner, "/admin/devices/remove", url.Values{"role": {"host"}, "installationId": {"host-1"}})
	expectDeviceList(t, controller, device{Role: roleController, InstallationID: "controller-1", Name: "MacBook", Online: true})

	c.post(owner, "/admin/devices/remove", url.Values{"role": {"controller"}, "installationId": {"controller-1"}})
	ctx, cancel := context.WithTimeout(t.Context(), time.Second)
	defer cancel()
	for {
		if _, _, err := controller.Read(ctx); err != nil {
			if websocket.CloseStatus(err) != deviceRemoved {
				t.Fatalf("controller closed with %v", err)
			}
			break
		}
	}
	if devices := c.signaling.registeredDevices(); len(devices) != 0 {
		t.Fatalf("devices left: %+v", devices)
	}
}

func TestConsoleEscapesAccountEmails(t *testing.T) {
	c := newConsoleTest(t)
	owner := c.signInAdmin()
	if _, err := c.store.createAccount(`x"><b>y@example.com`, "friend password"); err != nil {
		t.Fatal(err)
	}
	_, page := c.get(owner, "/")
	if strings.Contains(page, `"><b>y@`) || !strings.Contains(page, "&#34;&gt;&lt;b&gt;y@example.com") {
		t.Fatal("account emails are not escaped")
	}
}

func TestASignInCheckedAgainstTheOldPasswordDoesNotSurviveTheChange(t *testing.T) {
	c := newConsoleTest(t)
	connectTestDevices(t, c.server.URL)
	admin, _, _ := c.signIn(adminUsername, initialAdminPassword)
	token := c.csrf(admin)
	// A second sign-in with 123qwe passes its password check, then the admin changes the
	// password before that sign-in creates its session.
	change := func() {
		c.postForm(admin, "/admin/password", c.server.URL, url.Values{"csrf": {token}, "current": {initialAdminPassword},
			"password": {testAdminPassword}, "confirm": {testAdminPassword}})
	}
	c.signInChecked.Store(&change)
	late, response, _ := c.signIn(adminUsername, initialAdminPassword)
	if response.StatusCode != http.StatusSeeOther || c.store.adminMustChangePassword() {
		t.Fatalf("the sign-in or the change did not happen: %s", response.Status)
	}
	if _, page := c.get(late, "/"); !strings.Contains(page, `action="/admin/login"`) || strings.Contains(page, "Mac mini") {
		t.Fatal("a sign-in checked against 123qwe kept a session after the password changed")
	}
	response, _ = c.postForm(late, "/admin/accounts", c.server.URL, url.Values{"csrf": {"x"},
		"email": {"intruder@example.com"}, "password": {"long enough"}})
	if response.StatusCode != http.StatusUnauthorized || len(c.store.accounts()) != 0 {
		t.Fatalf("the late session could act: %s, accounts %+v", response.Status, c.store.accounts())
	}
	if _, page := c.get(admin, "/"); !strings.Contains(page, "Mac mini") {
		t.Fatal("the session that changed the password was signed out")
	}
}

func TestConsoleKeepsThePasswordChangingSessionDuringAnotherTabsSignIn(t *testing.T) {
	passwordSaved := make(chan struct{})
	finishChange := make(chan struct{})
	resumeChange := sync.OnceFunc(func() { close(finishChange) })
	defer resumeChange()
	var pauseChange atomic.Bool
	c := newConfiguredConsoleTest(t, func(s *signaling, store *accountStore) {
		// Keep file cleanup from sharing the clock hook with the password change.
		s.events.dir = ""
		now := s.events.now
		s.events.now = func() time.Time {
			// The password change logs its result before updating the browser's session.
			if !store.adminMustChangePassword() && pauseChange.Swap(false) {
				close(passwordSaved)
				<-finishChange
			}
			return now()
		}
	})
	admin, _, _ := c.signIn(adminUsername, initialAdminPassword)
	csrf := c.csrf(admin)
	// Send the same cookie in both requests without applying the second login's response.
	consoleURL, _ := url.Parse(c.server.URL)
	secondTab := c.browser()
	secondTab.Jar.SetCookies(consoleURL, admin.Jar.Cookies(consoleURL))
	changeForm := url.Values{"csrf": {csrf}, "current": {initialAdminPassword},
		"password": {testAdminPassword}, "confirm": {testAdminPassword}}
	change, err := http.NewRequest(http.MethodPost, c.server.URL+"/admin/password", strings.NewReader(changeForm.Encode()))
	if err != nil {
		t.Fatal(err)
	}
	change.Header.Set("Content-Type", "application/x-www-form-urlencoded")
	change.Header.Set("Origin", c.server.URL)
	changeDone := make(chan error, 1)
	overlap := func() {
		pauseChange.Store(true)
		go func() {
			response, err := admin.Do(change)
			if err == nil {
				defer response.Body.Close()
				if response.StatusCode != http.StatusSeeOther {
					err = fmt.Errorf("password change: %s", response.Status)
				}
			}
			changeDone <- err
		}()
		select {
		case <-passwordSaved:
		case <-time.After(2 * time.Second):
			t.Error("the password change did not reach the event log")
		}
	}
	c.signInChecked.Store(&overlap)
	response, _ := c.postForm(secondTab, "/admin/login", c.server.URL, url.Values{
		"username": {adminUsername}, "password": {initialAdminPassword},
	})
	resumeChange()
	if response.StatusCode != http.StatusSeeOther {
		t.Fatalf("second tab sign-in: %s", response.Status)
	}
	if len(response.Cookies()) != 0 {
		t.Fatal("sign-in with the previous password replaced the active session cookie")
	}
	select {
	case err := <-changeDone:
		if err != nil {
			t.Fatal(err)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("password change did not finish")
	}
	if _, page := c.get(admin, "/"); !strings.Contains(page, "admin 的密码已修改") {
		t.Fatal("the browser that changed the password lost its session")
	}
}

func TestTheAdminPasswordCannotBeChangedFromAPasswordThatChangedMeanwhile(t *testing.T) {
	c := newConsoleTest(t)
	// Someone starts a change from 123qwe; while it is hashed, the admin changes the password.
	c.store.adminPasswordHashed = func() {
		c.store.adminPasswordHashed = nil
		if err := c.store.changeAdminPassword(initialAdminPassword, testAdminPassword); err != nil {
			t.Fatal(err)
		}
	}
	if err := c.store.changeAdminPassword(initialAdminPassword, "intruder password"); err != errInvalidCredentials {
		t.Fatalf("the stale change: %v", err)
	}
	if _, err := c.store.checkAdmin(adminUsername, testAdminPassword); err != nil {
		t.Fatalf("the admin's new password was replaced: %v", err)
	}
	if _, err := c.store.checkAdmin(adminUsername, "intruder password"); err != errInvalidCredentials {
		t.Fatal("the stale change took effect")
	}
}

func TestASessionFromTheInitialPasswordCannotOverwriteTheNewOne(t *testing.T) {
	c := newConsoleTest(t)
	first, _, _ := c.signIn(adminUsername, initialAdminPassword)
	second, _, _ := c.signIn(adminUsername, initialAdminPassword)
	staleToken := c.csrf(second)
	c.post(first, "/admin/password", url.Values{"current": {initialAdminPassword},
		"password": {testAdminPassword}, "confirm": {testAdminPassword}})
	response, _ := c.postForm(second, "/admin/password", c.server.URL, url.Values{"csrf": {staleToken},
		"current": {initialAdminPassword}, "password": {"intruder password"}, "confirm": {"intruder password"}})
	if response.StatusCode != http.StatusUnauthorized {
		t.Fatalf("the other 123qwe session changed the password: %s", response.Status)
	}
	if _, err := c.store.checkAdmin(adminUsername, testAdminPassword); err != nil {
		t.Fatalf("the new password was overwritten: %v", err)
	}
}
