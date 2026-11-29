package main

import (
	"context"
	"io"
	"net/http"
	"net/http/cookiejar"
	"net/http/httptest"
	"net/url"
	"path/filepath"
	"regexp"
	"strings"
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
}

func newConsoleTest(t *testing.T) *consoleTest {
	t.Helper()
	clock := &testClock{now: time.Date(2026, 11, 29, 0, 0, 0, 0, time.UTC)}
	store := newMemoryAccountStore()
	store.now = clock.Now
	store.passwordCost = bcrypt.MinCost
	signaling := newSignaling(turnConfig{}, "")
	mux := http.NewServeMux()
	mux.Handle("/api/accounts/", newAccountsHandler(store))
	console := newAdminConsole(signaling, store)
	console.eventsCheck = 20 * time.Millisecond
	console.register(mux)
	mux.Handle("/", signaling.handler())
	server := httptest.NewServer(mux)
	t.Cleanup(server.Close)
	return &consoleTest{t: t, server: server, store: store, signaling: signaling, clock: clock}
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

// signInOwner creates the owner account through the setup form and returns a signed-in browser.
func (c *consoleTest) signInOwner() *http.Client {
	c.t.Helper()
	client := c.browser()
	response, _ := c.postForm(client, "/admin/setup", c.server.URL,
		url.Values{"email": {"owner@example.com"}, "password": {"owner password"}})
	if response.StatusCode != http.StatusSeeOther {
		c.t.Fatalf("owner setup returned %s", response.Status)
	}
	return client
}

func (c *consoleTest) signIn(email, password string) (*http.Client, *http.Response, string) {
	c.t.Helper()
	client := c.browser()
	response, body := c.postForm(client, "/admin/login", c.server.URL, url.Values{"email": {email}, "password": {password}})
	return client, response, body
}

func TestConsoleAsksForTheOwnerAndHidesEverythingElse(t *testing.T) {
	c := newConsoleTest(t)
	connectTestDevices(t, c.server.URL)
	stranger := c.browser()

	_, page := c.get(stranger, "/")
	if !strings.Contains(page, `action="/admin/setup"`) || strings.Contains(page, "Mac mini") {
		t.Fatal("before the owner exists, the console must show only the setup form")
	}
	owner := c.signInOwner()
	_, page = c.get(stranger, "/")
	if !strings.Contains(page, `action="/admin/login"`) || strings.Contains(page, "Mac mini") {
		t.Fatal("a signed-out visitor must see only the login form")
	}
	if status, _ := c.get(stranger, "/events"); status != http.StatusUnauthorized {
		t.Fatalf("GET /events without a session = %d", status)
	}
	for _, path := range []string{"/admin/invites", "/admin/invites/revoke", "/admin/accounts/reset-password",
		"/admin/password", "/admin/devices/remove", "/admin/logout"} {
		response, _ := c.postForm(stranger, path, c.server.URL, url.Values{"csrf": {"guess"}})
		if response.StatusCode != http.StatusUnauthorized {
			t.Errorf("POST %s without a session = %s", path, response.Status)
		}
	}
	if len(c.store.pendingInvites()) != 0 {
		t.Fatal("a signed-out request created an invite")
	}
	// A second setup does nothing once the owner exists.
	c.postForm(stranger, "/admin/setup", c.server.URL, url.Values{"email": {"second@example.com"}, "password": {"long enough"}})
	if len(c.store.accounts()) != 1 {
		t.Fatal("setup created a second account")
	}
	_, page = c.get(owner, "/")
	if !strings.Contains(page, "Mac mini") || !strings.Contains(page, "owner@example.com") {
		t.Fatal("the signed-in owner does not see devices")
	}
}

func TestConsoleCookieIsHttpOnlyAndStrict(t *testing.T) {
	c := newConsoleTest(t)
	response, _ := c.postForm(c.browser(), "/admin/setup", c.server.URL,
		url.Values{"email": {"owner@example.com"}, "password": {"owner password"}})
	cookies := response.Cookies()
	if len(cookies) != 1 || cookies[0].Name != adminCookieName || !cookies[0].HttpOnly ||
		cookies[0].SameSite != http.SameSiteStrictMode || cookies[0].Secure {
		t.Fatalf("cookie over plain HTTP = %+v", cookies)
	}
}

func TestOnlyTheOwnerCanSignIn(t *testing.T) {
	c := newConsoleTest(t)
	c.signInOwner()
	code, _, _ := c.store.createInvite(0)
	if _, err := c.store.register("friend@example.com", "friend password", code); err != nil {
		t.Fatal(err)
	}

	_, response, body := c.signIn("friend@example.com", "friend password")
	if response.StatusCode != http.StatusUnauthorized || !strings.Contains(body, "只有机主账号能登录管理台") {
		t.Fatalf("invited account sign-in: %s", response.Status)
	}
	_, response, body = c.signIn("owner@example.com", "wrong password")
	if response.StatusCode != http.StatusUnauthorized || !strings.Contains(body, "邮箱或密码不对") {
		t.Fatalf("wrong password: %s", response.Status)
	}
	if len(response.Cookies()) != 0 {
		t.Fatal("a failed sign-in set a cookie")
	}
	client, response, _ := c.signIn("Owner@Example.com", "owner password")
	if response.StatusCode != http.StatusSeeOther {
		t.Fatalf("owner sign-in: %s", response.Status)
	}
	if _, page := c.get(client, "/"); !strings.Contains(page, "friend@example.com") {
		t.Fatal("the owner console does not list accounts")
	}
}

func TestOwnerSignInFailuresAreLimited(t *testing.T) {
	c := newConsoleTest(t)
	c.signInOwner()
	for range maxFailuresPerAccount {
		c.signIn("owner@example.com", "wrong password")
	}
	_, response, body := c.signIn("owner@example.com", "owner password")
	if response.StatusCode != http.StatusTooManyRequests || !strings.Contains(body, "尝试次数过多") {
		t.Fatalf("sign-in after repeated failures: %s", response.Status)
	}
}

func TestConsoleRejectsCrossSiteAndTokenlessWrites(t *testing.T) {
	c := newConsoleTest(t)
	owner := c.signInOwner()
	token := c.csrf(owner)

	for name, origin := range map[string]string{
		"foreign origin": "https://evil.example",
		"other port":     strings.Replace(c.server.URL, "127.0.0.1:", "127.0.0.1:1", 1),
		"no origin":      "",
	} {
		response, _ := c.postForm(owner, "/admin/invites", origin, url.Values{"csrf": {token}})
		if response.StatusCode != http.StatusForbidden {
			t.Errorf("%s: %s", name, response.Status)
		}
	}
	for name, form := range map[string]url.Values{"missing token": {}, "wrong token": {"csrf": {"x" + token}}} {
		response, _ := c.postForm(owner, "/admin/invites", c.server.URL, form)
		if response.StatusCode != http.StatusForbidden {
			t.Errorf("%s: %s", name, response.Status)
		}
	}
	// Sign-in and setup forms check the origin too (login CSRF).
	response, _ := c.postForm(c.browser(), "/admin/login", "https://evil.example",
		url.Values{"email": {"owner@example.com"}, "password": {"owner password"}})
	if response.StatusCode != http.StatusForbidden {
		t.Errorf("cross-site sign-in: %s", response.Status)
	}
	if len(c.store.pendingInvites()) != 0 {
		t.Fatal("a rejected request created an invite")
	}

	// A Referer works when Origin is missing.
	request, _ := http.NewRequest(http.MethodPost, c.server.URL+"/admin/invites", strings.NewReader("csrf="+url.QueryEscape(token)))
	request.Header.Set("Content-Type", "application/x-www-form-urlencoded")
	request.Header.Set("Referer", c.server.URL+"/")
	if response, err := owner.Do(request); err != nil || response.StatusCode != http.StatusSeeOther {
		t.Fatalf("same-origin Referer: %v %v", response, err)
	}
}

var inviteCodeShown = regexp.MustCompile(`新的邀请码[^<]*</p>\s*<p><code>([^<]+)</code>`)

func TestConsoleInviteIsShownOnceAndRegistersOneAccount(t *testing.T) {
	c := newConsoleTest(t)
	owner := c.signInOwner()
	if response, _ := c.post(owner, "/admin/invites", nil); response.StatusCode != http.StatusSeeOther {
		t.Fatalf("create invite: %s", response.Status)
	}
	_, page := c.get(owner, "/")
	match := inviteCodeShown.FindStringSubmatch(page)
	if match == nil {
		t.Fatal("the new invite code is not shown")
	}
	code := match[1]
	if _, again := c.get(owner, "/"); strings.Contains(again, code) {
		t.Fatal("the invite code is shown a second time")
	}
	if len(c.store.pendingInvites()) != 1 {
		t.Fatal("the invite is not listed")
	}

	a := &accountsTest{t: t, store: c.store, server: c.server}
	if status, body := a.register("friend@example.com", "friend password", code); status != http.StatusCreated {
		t.Fatalf("register with the console's invite: %d %v", status, body)
	}
	status, body := a.register("second@example.com", "second password", code)
	expectError(t, status, body, http.StatusForbidden, codeInviteInvalid)
	if len(c.store.pendingInvites()) != 0 {
		t.Fatal("a used invite is still listed")
	}
}

func TestConsoleRevokesAnInvite(t *testing.T) {
	c := newConsoleTest(t)
	owner := c.signInOwner()
	code, _, _ := c.store.createInvite(0)
	id := c.store.pendingInvites()[0].ID
	c.post(owner, "/admin/invites/revoke", url.Values{"id": {id}})
	if _, page := c.get(owner, "/"); !strings.Contains(page, "邀请码已作废") {
		t.Fatal("no notice after revoking")
	}
	if _, err := c.store.register("friend@example.com", "friend password", code); err != errInviteInvalid {
		t.Fatalf("register with a revoked invite: %v", err)
	}
}

var temporaryPasswordShown = regexp.MustCompile(`的临时密码[^<]*</p>\s*<p><code>([^<]+)</code>`)

func TestConsoleResetsAnotherAccountsPassword(t *testing.T) {
	c := newConsoleTest(t)
	owner := c.signInOwner()
	code, _, _ := c.store.createInvite(0)
	friend, _ := c.store.register("friend@example.com", "friend password", code)

	c.post(owner, "/admin/accounts/reset-password", url.Values{"accountId": {friend.ID}})
	_, page := c.get(owner, "/")
	match := temporaryPasswordShown.FindStringSubmatch(page)
	if match == nil || !strings.Contains(page, "friend@example.com 的临时密码") {
		t.Fatal("the temporary password is not shown")
	}
	if _, err := c.store.checkPassword("friend@example.com", "friend password"); err == nil {
		t.Fatal("the old password still works")
	}
	if _, err := c.store.checkPassword("friend@example.com", match[1]); err != nil {
		t.Fatalf("the temporary password does not work: %v", err)
	}

	// The owner changes their own password in the password form, not with a reset.
	ownerAccount := c.store.accounts()[0]
	c.post(owner, "/admin/accounts/reset-password", url.Values{"accountId": {ownerAccount.ID}})
	if _, page := c.get(owner, "/"); !strings.Contains(page, "修改自己的密码请用") {
		t.Fatal("resetting the owner's own password was not refused")
	}
	if _, err := c.store.checkPassword("owner@example.com", "owner password"); err != nil {
		t.Fatal("the owner's password changed")
	}
}

func TestOwnerChangesTheirPasswordAndOtherConsolesSignOut(t *testing.T) {
	c := newConsoleTest(t)
	owner := c.signInOwner()
	other, _, _ := c.signIn("owner@example.com", "owner password")

	c.post(owner, "/admin/password", url.Values{"current": {"wrong password"}, "password": {"new password"}})
	if _, page := c.get(owner, "/"); !strings.Contains(page, "邮箱或密码不对") {
		t.Fatal("a wrong current password was accepted")
	}
	c.post(owner, "/admin/password", url.Values{"current": {"owner password"}, "password": {"new password"}})
	if _, page := c.get(owner, "/"); !strings.Contains(page, "密码已修改") {
		t.Fatal("no notice after changing the password")
	}
	if _, page := c.get(other, "/"); !strings.Contains(page, `action="/admin/login"`) {
		t.Fatal("the other console is still signed in")
	}
	if _, response, _ := c.signIn("owner@example.com", "new password"); response.StatusCode != http.StatusSeeOther {
		t.Fatalf("sign-in with the new password: %s", response.Status)
	}
}

func TestRemovingADeviceInTheConsoleClosesItsConnectionAndRevokesItsCredential(t *testing.T) {
	c := newConsoleTest(t)
	owner := c.signInOwner()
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
	owner := console.signInOwner()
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
	reloaded := newSignaling(turnConfig{}, "")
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
	owner := console.signInOwner()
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
	reloaded := newSignaling(turnConfig{}, "")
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
	reloaded = newSignaling(turnConfig{}, "")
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
	owner := c.signInOwner()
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
		return console, console.signInOwner()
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
	owner := c.signInOwner()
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
	owner := c.signInOwner()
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
	owner := c.signInOwner()
	controller := dialWebSocketPeer(t, c.server.URL, nil)
	send(t, controller, registration{
		envelope: envelope{Type: typeRegisterController}, Name: "MacBook", InstallationID: "controller-1",
		ProtocolVersion: 1, AppVersion: "0.1.0",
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
	// Apps released before DKS-257 do not report a version.
	if !strings.Contains(row("Mac mini"), "<td>—</td>") {
		t.Errorf("unversioned host row does not show a placeholder: %s", row("Mac mini"))
	}
}

func TestConsoleSessionsExpireAndSignOut(t *testing.T) {
	c := newConsoleTest(t)
	owner := c.signInOwner()
	c.post(owner, "/admin/logout", nil)
	if _, page := c.get(owner, "/"); !strings.Contains(page, `action="/admin/login"`) {
		t.Fatal("still signed in after signing out")
	}
	owner, _, _ = c.signIn("owner@example.com", "owner password")
	c.clock.advance(adminSessionLifetime)
	if _, page := c.get(owner, "/"); !strings.Contains(page, `action="/admin/login"`) {
		t.Fatal("still signed in after the session lifetime")
	}
}

func TestConsoleEscapesNamesAndEmails(t *testing.T) {
	c := newConsoleTest(t)
	owner := c.signInOwner()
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

func TestConsoleSetupNeedsTheOwnerSetupCode(t *testing.T) {
	c := newConsoleTest(t)
	c.store.setupCode = "access-key-as-setup-code"
	for _, code := range []string{"", "wrong"} {
		response, body := c.postForm(c.browser(), "/admin/setup", c.server.URL,
			url.Values{"email": {"owner@example.com"}, "password": {"owner password"}, "setupCode": {code}})
		if response.StatusCode != http.StatusBadRequest || !strings.Contains(body, "机主设置码不对") {
			t.Fatalf("setup with code %q: %s", code, response.Status)
		}
	}
	if c.store.hasAccounts() {
		t.Fatal("setup without the right code created the owner")
	}
	response, _ := c.postForm(c.browser(), "/admin/setup", c.server.URL, url.Values{"email": {"owner@example.com"},
		"password": {"owner password"}, "setupCode": {" access-key-as-setup-code "}})
	if response.StatusCode != http.StatusSeeOther {
		t.Fatalf("setup with the right code: %s", response.Status)
	}
}

func TestConsoleAndAPIShareTheSignInLimit(t *testing.T) {
	c := newConsoleTest(t)
	c.signInOwner()
	a := &accountsTest{t: t, store: c.store, server: c.server}
	for range maxFailuresPerAccount {
		a.login("owner@example.com", "wrong password", testController)
	}
	_, response, _ := c.signIn("owner@example.com", "owner password")
	if response.StatusCode != http.StatusTooManyRequests {
		t.Fatalf("console sign-in after API failures: %s", response.Status)
	}
}

func TestChangingThePasswordSignsOutControllersAndLimitsGuesses(t *testing.T) {
	c := newConsoleTest(t)
	owner := c.signInOwner()
	a := &accountsTest{t: t, store: c.store, server: c.server}
	_, _, body := a.login("owner@example.com", "owner password", testController)
	controller := body["deviceCredential"].(string)
	_, _, body = a.login("owner@example.com", "owner password", testHost)
	host := body["deviceCredential"].(string)

	for range maxFailuresPerAccount {
		c.post(owner, "/admin/password", url.Values{"current": {"guess password"}, "password": {"new password"}})
	}
	c.post(owner, "/admin/password", url.Values{"current": {"owner password"}, "password": {"new password"}})
	if _, page := c.get(owner, "/"); !strings.Contains(page, "尝试次数过多") {
		t.Fatal("current-password guesses are not limited")
	}
	c.clock.advance(failureWindow)
	c.post(owner, "/admin/password", url.Values{"current": {"owner password"}, "password": {"new password"}})
	if _, ok := c.store.authenticate(controller); ok {
		t.Fatal("a controller signed in with the old password still authenticates")
	}
	if _, ok := c.store.authenticate(host); !ok {
		t.Fatal("the host credential was revoked")
	}
}

func TestOpenEventStreamsEndWhenTheSessionSignsOut(t *testing.T) {
	c := newConsoleTest(t)
	owner := c.signInOwner()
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
	owner := c.signInOwner()
	other, _, _ := c.signIn("owner@example.com", "owner password")
	otherToken := c.csrf(other)

	response, _ := c.postForm(owner, "/admin/invites", "null", url.Values{"csrf": {c.csrf(owner)}})
	if response.StatusCode != http.StatusForbidden {
		t.Errorf("null origin: %s", response.Status)
	}
	request, _ := http.NewRequest(http.MethodPost, c.server.URL+"/admin/invites", strings.NewReader("csrf="+url.QueryEscape(c.csrf(owner))))
	request.Header.Set("Content-Type", "application/x-www-form-urlencoded")
	request.Header.Set("Referer", "https://evil.example/"+c.server.URL)
	if response, err := owner.Do(request); err != nil || response.StatusCode != http.StatusForbidden {
		t.Errorf("foreign Referer: %v %v", response, err)
	}
	response, _ = c.postForm(owner, "/admin/invites", c.server.URL, url.Values{"csrf": {otherToken}})
	if response.StatusCode != http.StatusForbidden {
		t.Errorf("another session's token: %s", response.Status)
	}
	if len(c.store.pendingInvites()) != 0 {
		t.Fatal("a rejected request created an invite")
	}
}

func TestConsoleRemovesAControllerAndAnOfflineDevice(t *testing.T) {
	c := newConsoleTest(t)
	owner := c.signInOwner()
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
	owner := c.signInOwner()
	code, _, _ := c.store.createInvite(0)
	if _, err := c.store.register(`x"><b>y@example.com`, "friend password", code); err != nil {
		t.Fatal(err)
	}
	_, page := c.get(owner, "/")
	if strings.Contains(page, `"><b>y@`) || !strings.Contains(page, "&#34;&gt;&lt;b&gt;y@example.com") {
		t.Fatal("account emails are not escaped")
	}
}
