package main

import (
	"crypto/rand"
	"crypto/subtle"
	_ "embed"
	"errors"
	"fmt"
	"html/template"
	"log"
	"net/http"
	"net/url"
	"slices"
	"strings"
	"sync"
	"time"
)

// The admin console signs in the admin (ADR 0005, DKS-487), who creates and manages the users.
// It serves "/", "/event-log" (DKS-513) and the update stream "/events". Every page is server-rendered; every
// change is a POST form that redirects back to the overview. While the admin still has the initial
// password, the console only lets them change it or sign out.

const (
	adminCookieName      = "mac_desktop_admin"
	adminSessionLifetime = 12 * time.Hour
	maxAdminSessions     = 64
	maxAdminFormBytes    = 4 << 10
	eventsSessionCheck   = 5 * time.Second
)

//go:embed admin_console.html
var adminConsoleSource string

var adminConsoleTemplate = template.Must(template.New("console").Funcs(template.FuncMap{
	"localTime": func(t time.Time) string {
		if t.IsZero() {
			return "—"
		}
		return t.Local().Format("2006-01-02 15:04")
	},
	"roleName": roleLabel,
}).Parse(adminConsoleSource))

type adminConsole struct {
	signaling *signaling
	accounts  *accountStore
	failures  *failureLimiter
	now       func() time.Time
	// How often an open /events stream rechecks that its session is still signed in.
	eventsCheck time.Duration
	// Tests run this after a sign-in's password check, before its session is created.
	signInChecked func()
	// csvLimit is eventCSVLimit; tests make it smaller.
	csvLimit int
	// certificateExpiry reports when the TLS certificate the Go service presents expires; nil, or a
	// zero time, when it serves plain HTTP.
	certificateExpiry func() time.Time
	startedAt         time.Time

	mu       sync.Mutex
	sessions map[string]*consoleSession // keyed by the cookie's token
}

type consoleSession struct {
	// The admin password generation the session signed in with; the session ends when the
	// password changes, even if it was created while the change was being made.
	generation uint64
	csrf       string
	expires    time.Time
	flashes    map[string]*consoleFlash // keyed by the ID in the reset redirect
	notice     string
}

// consoleFlash is a secret shown exactly once: a temporary password.
type consoleFlash struct {
	Value   string
	Subject string
}

type consoleDevice struct {
	Role           deviceRole
	InstallationID string
	Name           string
	AppVersion     string
	// ProtocolVersion is 0 for a registration without one and for devices not seen since a restart.
	ProtocolVersion int
	Online          bool
	LastSeen        time.Time
	OSVersion       string
	Source          sourceEndpoint
	HostStatus      []consoleHostStatus
	LastDisconnect  *consoleDisconnect
}

type consoleDeviceGroup struct {
	Title   string
	Note    string
	Devices []consoleDevice
}

type consolePage struct {
	Mode     string // "login", "changePassword", "console" or "events"
	Error    string
	Username string
	CSRF     string
	Flash    *consoleFlash
	Notice   string
	Overview consoleOverview
	Groups   []consoleDeviceGroup
	Sessions []adminSession
	Recent   []consoleEndedSession
	Accounts []consoleAccount
	Revision string
	Events   *consoleEventsPage
}

type consoleAccount struct {
	accountView
	Devices int
}

func newAdminConsole(signaling *signaling, accounts *accountStore) *adminConsole {
	return &adminConsole{
		signaling:   signaling,
		accounts:    accounts,
		failures:    accounts.failures,
		now:         accounts.now,
		eventsCheck: eventsSessionCheck,
		csvLimit:    eventCSVLimit,
		startedAt:   accounts.now(),
		sessions:    make(map[string]*consoleSession),
	}
}

// register adds the console's routes next to the signaling handler's "/ws".
func (c *adminConsole) register(mux *http.ServeMux) {
	mux.HandleFunc("GET /{$}", c.servePage)
	mux.HandleFunc("GET /events", c.serveEvents)
	mux.HandleFunc("GET /event-log", c.serveEventLog)
	mux.HandleFunc("GET /event-log.csv", c.serveEventCSV)
	mux.HandleFunc("POST /admin/login", c.login)
	// Allowed while the admin still has the initial password.
	mux.HandleFunc("POST /admin/logout", c.changeAction(redirectToOverview(c.logout), true))
	mux.HandleFunc("POST /admin/password", c.changeAction(redirectToOverview(c.changePassword), true))
	// Everything else needs the password changed first.
	mux.HandleFunc("POST /admin/accounts", c.changeAction(redirectToOverview(c.createAccount), false))
	mux.HandleFunc("POST /admin/accounts/reset-password", c.changeAction(c.resetPassword, false))
	mux.HandleFunc("POST /admin/accounts/delete", c.changeAction(redirectToOverview(c.deleteAccount), false))
	mux.HandleFunc("POST /admin/devices/remove", c.changeAction(redirectToOverview(c.removeDevice), false))
}

func (c *adminConsole) servePage(w http.ResponseWriter, r *http.Request) {
	resetID := r.URL.Query().Get("reset")
	if resetID != "" {
		// Strip the claim ID from Referer while keeping same-origin form validation available.
		w.Header().Set("Referrer-Policy", "origin")
	}
	_, session := c.session(r)
	if session == nil {
		c.render(w, http.StatusOK, consolePage{Mode: "login"})
		return
	}
	c.mu.Lock()
	var flash *consoleFlash
	if r.Method == http.MethodGet && resetID != "" {
		flash = session.flashes[resetID]
		delete(session.flashes, resetID)
	}
	notice := session.notice
	session.notice = ""
	csrf := session.csrf
	c.mu.Unlock()
	if c.accounts.adminMustChangePassword() {
		c.render(w, http.StatusOK, consolePage{Mode: "changePassword", CSRF: csrf, Error: notice})
		return
	}

	snapshot := c.signaling.adminSnapshot()
	var accounts []consoleAccount
	for _, account := range c.accounts.accounts() {
		accounts = append(accounts, consoleAccount{accountView: account, Devices: len(c.accounts.accountDevices(account.ID))})
	}
	groups := c.deviceGroups()
	page := consolePage{
		Mode:     "console",
		CSRF:     csrf,
		Flash:    flash,
		Notice:   notice,
		Overview: c.overview(groups, snapshot, len(accounts)),
		Groups:   groups,
		Sessions: snapshot.Sessions,
		Recent:   snapshot.Recent,
		Accounts: accounts,
		Revision: snapshot.Revision,
	}
	c.render(w, http.StatusOK, page)
}

// deviceGroups lists devices under the account their credential belongs to. Registered devices
// without a valid credential, such as controllers whose credentials a password reset revoked,
// are listed separately.
func (c *adminConsole) deviceGroups() []consoleDeviceGroup {
	registered := c.signaling.registeredDevices()
	credentialed := c.accounts.credentialedDevices()
	owners := make(map[deviceID]string, len(credentialed))
	byID := make(map[deviceID]consoleDevice)
	for _, d := range credentialed {
		id := deviceID{role: d.Role, installationID: d.InstallationID}
		owners[id] = d.AccountID
		// Not registered since signing in: never seen online.
		byID[id] = consoleDevice{Role: d.Role, InstallationID: d.InstallationID, Name: d.Name}
	}
	var unlinked []consoleDevice
	for _, d := range registered {
		id := deviceID{role: d.Role, installationID: d.InstallationID}
		device := consoleDevice{
			Role: d.Role, InstallationID: d.InstallationID, Name: d.Name, AppVersion: d.AppVersion,
			ProtocolVersion: d.ProtocolVersion, Online: d.Online, LastSeen: d.LastSeen,
			OSVersion: d.OSVersion, Source: d.Source, HostStatus: d.HostStatus, LastDisconnect: d.LastDisconnect,
		}
		if _, linked := owners[id]; linked {
			byID[id] = device
		} else {
			unlinked = append(unlinked, device)
		}
	}
	var groups []consoleDeviceGroup
	for _, account := range c.accounts.accounts() {
		group := consoleDeviceGroup{Title: account.Email}
		for id, accountID := range owners {
			if accountID == account.ID {
				group.Devices = append(group.Devices, byID[id])
			}
		}
		sortConsoleDevices(group.Devices)
		groups = append(groups, group)
	}
	if len(unlinked) > 0 {
		groups = append(groups, consoleDeviceGroup{
			Title:   "未关联账号",
			Note:    "这些设备没有有效的设备凭证，要重新登录才能连接 Go 服务。登录后，它们会出现在所属账号下面；可以移除这里的记录。",
			Devices: unlinked,
		})
	}
	return groups
}

func sortConsoleDevices(devices []consoleDevice) {
	slices.SortFunc(devices, func(a, b consoleDevice) int {
		if a.Role != b.Role {
			return strings.Compare(string(a.Role), string(b.Role))
		}
		return strings.Compare(a.InstallationID, b.InstallationID)
	})
}

func (c *adminConsole) render(w http.ResponseWriter, status int, page consolePage) {
	w.Header().Set("Content-Type", "text/html; charset=utf-8")
	w.Header().Set("Cache-Control", "no-store")
	w.Header().Set("X-Frame-Options", "DENY")
	w.Header().Set("Content-Security-Policy", "default-src 'none'; style-src 'unsafe-inline'; script-src 'unsafe-inline'; connect-src 'self'; form-action 'self'; frame-ancestors 'none'")
	w.WriteHeader(status)
	if err := adminConsoleTemplate.Execute(w, page); err != nil {
		log.Printf("render admin console: %v", err)
	}
}

// session returns the signed-in session for the request's cookie, or nil.
func (c *adminConsole) session(r *http.Request) (string, *consoleSession) {
	cookie, err := r.Cookie(adminCookieName)
	if err != nil || cookie.Value == "" {
		return "", nil
	}
	c.mu.Lock()
	defer c.mu.Unlock()
	session := c.sessions[cookie.Value]
	if session == nil {
		return "", nil
	}
	if !c.now().Before(session.expires) || session.generation != c.accounts.adminGeneration() {
		delete(c.sessions, cookie.Value)
		return "", nil
	}
	return cookie.Value, session
}

func (c *adminConsole) startSession(w http.ResponseWriter, r *http.Request, generation uint64) {
	token := rand.Text() + rand.Text()
	c.mu.Lock()
	now := c.now()
	for key, existing := range c.sessions {
		if !now.Before(existing.expires) {
			delete(c.sessions, key)
		}
	}
	for len(c.sessions) >= maxAdminSessions {
		oldest := ""
		for key, existing := range c.sessions {
			if oldest == "" || existing.expires.Before(c.sessions[oldest].expires) {
				oldest = key
			}
		}
		delete(c.sessions, oldest)
	}
	c.sessions[token] = &consoleSession{generation: generation, csrf: rand.Text(), expires: now.Add(adminSessionLifetime)}
	c.mu.Unlock()
	http.SetCookie(w, &http.Cookie{
		Name:     adminCookieName,
		Value:    token,
		Path:     "/",
		MaxAge:   int(adminSessionLifetime / time.Second),
		HttpOnly: true,
		Secure:   r.TLS != nil,
		SameSite: http.SameSiteStrictMode,
	})
}

func (c *adminConsole) endSession(token string) {
	c.mu.Lock()
	defer c.mu.Unlock()
	delete(c.sessions, token)
}

// endOtherSessions signs the admin out everywhere except the given session.
func (c *adminConsole) endOtherSessions(keep string) {
	c.mu.Lock()
	defer c.mu.Unlock()
	for key := range c.sessions {
		if key != keep {
			delete(c.sessions, key)
		}
	}
}

// signedInAdmin reports whether the request is signed in and the admin's password is no longer
// the initial one.
func (c *adminConsole) signedInAdmin(r *http.Request) bool {
	_, session := c.session(r)
	return session != nil && !c.accounts.adminMustChangePassword()
}

// serveEvents streams the signaling revision, so an open page reloads after a change, or with a "log"
// parameter the new events of the event log (streamEventLog). It ends the stream once the session is
// signed out or expires, so an open page cannot keep receiving updates.
func (c *adminConsole) serveEvents(w http.ResponseWriter, r *http.Request) {
	if !c.signedInAdmin(r) {
		http.Error(w, "Unauthorized", http.StatusUnauthorized)
		return
	}
	w.Header().Set("Content-Type", "text/event-stream")
	w.Header().Set("Cache-Control", "no-store")
	response := http.NewResponseController(w)
	recheck := time.NewTicker(c.eventsCheck)
	defer recheck.Stop()
	if r.URL.Query().Has("log") {
		c.streamEventLog(w, r, response, recheck)
		return
	}
	s := c.signaling
	for {
		s.mu.Lock()
		revision, changed := s.revision, s.changed
		s.mu.Unlock()
		if _, err := fmt.Fprintf(w, "data: %s\n\n", revision); err != nil {
			return
		}
		if err := response.Flush(); err != nil {
			return
		}
		for waiting := true; waiting; {
			select {
			case <-r.Context().Done():
				return
			case <-changed:
				waiting = false
			case <-recheck.C:
			}
			if !c.signedInAdmin(r) {
				return
			}
		}
	}
}

// sameOrigin rejects cross-site form posts. Browsers send Origin on POST; Referer is the fallback.
func sameOrigin(r *http.Request) bool {
	source := r.Header.Get("Origin")
	if source == "" {
		source = r.Header.Get("Referer")
	}
	parsed, err := url.Parse(source)
	if err != nil || source == "" {
		return false
	}
	scheme := "http"
	if r.TLS != nil {
		scheme = "https"
	}
	return parsed.Scheme == scheme && parsed.Host == r.Host
}

func parseConsoleForm(w http.ResponseWriter, r *http.Request) bool {
	r.Body = http.MaxBytesReader(w, r.Body, maxAdminFormBytes)
	if err := r.ParseForm(); err != nil {
		http.Error(w, "Bad Request", http.StatusBadRequest)
		return false
	}
	return true
}

type consoleAction func(w http.ResponseWriter, r *http.Request, token string, session *consoleSession)

// changeAction runs a signed-in admin's form post after checking its origin and CSRF token.
// Unless allowedBeforePasswordChange, it refuses while the admin still has the initial password.
func (c *adminConsole) changeAction(action consoleAction, allowedBeforePasswordChange bool) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		if !sameOrigin(r) {
			http.Error(w, "Forbidden", http.StatusForbidden)
			return
		}
		token, session := c.session(r)
		if session == nil {
			http.Error(w, "Unauthorized", http.StatusUnauthorized)
			return
		}
		if !parseConsoleForm(w, r) {
			return
		}
		c.mu.Lock()
		expected := session.csrf
		c.mu.Unlock()
		if subtle.ConstantTimeCompare([]byte(r.PostForm.Get("csrf")), []byte(expected)) != 1 {
			http.Error(w, "Forbidden", http.StatusForbidden)
			return
		}
		if !allowedBeforePasswordChange && c.accounts.adminMustChangePassword() {
			http.Error(w, "Change the initial admin password first", http.StatusForbidden)
			return
		}
		action(w, r, token, session)
	}
}

func redirectToOverview(action consoleAction) consoleAction {
	return func(w http.ResponseWriter, r *http.Request, token string, session *consoleSession) {
		action(w, r, token, session)
		http.Redirect(w, r, "/", http.StatusSeeOther)
	}
}

func (c *adminConsole) setNotice(session *consoleSession, notice string) {
	c.mu.Lock()
	defer c.mu.Unlock()
	session.notice = notice
}

func (c *adminConsole) login(w http.ResponseWriter, r *http.Request) {
	if !sameOrigin(r) {
		http.Error(w, "Forbidden", http.StatusForbidden)
		return
	}
	if !parseConsoleForm(w, r) {
		return
	}
	username := r.PostForm.Get("username")
	address := clientAddress(r)
	// The event names the admin only: never whatever else was typed as the username.
	signIn := c.adminEvent(r, eventLoginFailed, unknownAccount)
	if username == adminUsername {
		signIn.Account = adminUsername
	}
	signIn.Result = resultFailed
	// Count per address, and for the admin from this address, like the account API's logins.
	attempt, wait := c.failures.begin(address, "account:"+adminUsername+"|"+address)
	if wait > 0 {
		signIn.Reason = loginRateLimited
		c.signaling.events.record(signIn)
		c.render(w, http.StatusTooManyRequests, consolePage{Mode: "login", Username: username, Error: "尝试次数过多，请稍后再试。"})
		return
	}
	generation, _, err := c.accounts.verifyAdmin(username, r.PostForm.Get("password"))
	if !errors.Is(err, errInvalidCredentials) {
		attempt.cancel()
	}
	if err != nil {
		signIn.Reason = loginAdminWrongPassword
		if !errors.Is(err, errInvalidCredentials) {
			signIn.Reason = reasonServiceError
		}
		c.signaling.events.record(signIn)
		c.render(w, http.StatusUnauthorized, consolePage{Mode: "login", Username: username, Error: consoleErrorText(err)})
		return
	}
	signIn.Type, signIn.Result = eventLoginSucceeded, resultOK
	c.signaling.events.record(signIn)
	if c.signInChecked != nil {
		c.signInChecked()
	}
	// A session started for a generation that already ended is dropped on its first request.
	c.startSession(w, r, generation)
	http.Redirect(w, r, "/", http.StatusSeeOther)
}

func (c *adminConsole) logout(w http.ResponseWriter, r *http.Request, token string, _ *consoleSession) {
	c.endSession(token)
	http.SetCookie(w, &http.Cookie{Name: adminCookieName, Value: "", Path: "/", MaxAge: -1, HttpOnly: true,
		Secure: r.TLS != nil, SameSite: http.SameSiteStrictMode})
}

func (c *adminConsole) resetPassword(w http.ResponseWriter, r *http.Request, _ string, session *consoleSession) {
	accountID := r.PostForm.Get("accountId")
	account, ok := c.accounts.account(accountID)
	if !ok {
		c.setNotice(session, "找不到这个使用者。")
		http.Redirect(w, r, "/", http.StatusSeeOther)
		return
	}
	password, err := c.accounts.resetToTemporaryPassword(accountID)
	if err != nil {
		log.Printf("reset password: %v", err)
		c.recordAdminChange(r, eventPasswordReset, account.Email, resultFailed, reasonNotSaved)
		c.setNotice(session, "没能重置密码，请重试。")
		http.Redirect(w, r, "/", http.StatusSeeOther)
		return
	}
	c.recordAdminChange(r, eventPasswordReset, account.Email, resultOK, "它的控制端都要重新登录")
	c.signaling.signOutControllers(accountID)
	resetID := rand.Text()
	c.mu.Lock()
	if session.flashes == nil {
		session.flashes = make(map[string]*consoleFlash)
	}
	session.flashes[resetID] = &consoleFlash{Value: password, Subject: account.Email}
	c.mu.Unlock()
	http.Redirect(w, r, "/?reset="+resetID, http.StatusSeeOther)
}

func (c *adminConsole) createAccount(_ http.ResponseWriter, r *http.Request, _ string, session *consoleSession) {
	account, err := c.accounts.createAccount(r.PostForm.Get("email"), r.PostForm.Get("password"))
	if err != nil {
		email, _ := normalizeEmail(r.PostForm.Get("email"))
		text := consoleErrorText(err)
		c.recordAdminChange(r, eventAccountCreated, email, resultFailed, text)
		c.setNotice(session, text)
		return
	}
	c.recordAdminChange(r, eventAccountCreated, account.Email, resultOK, "")
	c.setNotice(session, "已创建使用者 "+account.Email+"。把邮箱和初始密码交给对方，在主机和控制端登录。")
}

func (c *adminConsole) deleteAccount(_ http.ResponseWriter, r *http.Request, _ string, session *consoleSession) {
	accountID := r.PostForm.Get("accountId")
	account, ok := c.accounts.account(accountID)
	if !ok {
		c.setNotice(session, "这个使用者已经不在了。")
		return
	}
	// A failed write leaves the account, its devices and their sessions as they were.
	err := c.signaling.dropAccount(accountID, func() error { return c.accounts.deleteAccount(accountID) })
	if err != nil {
		log.Printf("delete account: %v", err)
		c.recordAdminChange(r, eventAccountDeleted, account.Email, resultFailed, reasonNotSaved)
		c.setNotice(session, "没能删除使用者，请重试。")
		return
	}
	c.recordAdminChange(r, eventAccountDeleted, account.Email, resultOK, "")
	c.setNotice(session, "已删除使用者 "+account.Email+"，它的主机和控制端都已断开。")
}

func (c *adminConsole) changePassword(_ http.ResponseWriter, r *http.Request, token string, session *consoleSession) {
	address := clientAddress(r)
	// Guessing the current password counts like a failed sign-in.
	attempt, wait := c.failures.begin(address, "account:"+adminUsername+"|"+address)
	if wait > 0 {
		c.recordAdminChange(r, eventAdminPasswordChanged, adminUsername, resultFailed, loginRateLimited)
		c.setNotice(session, "尝试次数过多，请稍后再试。")
		return
	}
	if r.PostForm.Get("password") != r.PostForm.Get("confirm") {
		attempt.cancel()
		c.recordAdminChange(r, eventAdminPasswordChanged, adminUsername, resultFailed, "两次输入的新密码不一样")
		c.setNotice(session, "两次输入的新密码不一样。")
		return
	}
	generation, err := c.accounts.changeAdminPasswordFrom(r.PostForm.Get("current"), r.PostForm.Get("password"))
	if !errors.Is(err, errInvalidCredentials) {
		attempt.cancel()
	}
	if err != nil {
		text := consoleErrorText(err)
		if errors.Is(err, errInvalidCredentials) {
			text = "当前密码不对"
		}
		c.recordAdminChange(r, eventAdminPasswordChanged, adminUsername, resultFailed, text)
		c.setNotice(session, consoleErrorText(err))
		return
	}
	c.recordAdminChange(r, eventAdminPasswordChanged, adminUsername, resultOK, "其他浏览器里的管理台已退出")
	// This session moves to the new generation; every other one ends, including sessions
	// still being created by a sign-in that checked the old password.
	c.mu.Lock()
	session.generation = generation
	c.mu.Unlock()
	c.endOtherSessions(token)
	c.setNotice(session, "admin 的密码已修改。其他浏览器里的管理台已退出。")
}

func (c *adminConsole) removeDevice(_ http.ResponseWriter, r *http.Request, _ string, session *consoleSession) {
	role := deviceRole(r.PostForm.Get("role"))
	installationID := r.PostForm.Get("installationId")
	if (role != roleHost && role != roleController) || installationID == "" {
		c.setNotice(session, "找不到这台设备。")
		return
	}
	// A failed write leaves the device, its sessions and its credential as they were.
	id := deviceID{role: role, installationID: installationID}
	removed := c.adminEvent(r, eventDeviceRemoved, "")
	removed.Role = role
	removed.Device, removed.Account = c.deviceOwner(id)
	dropped, revoked, err := c.signaling.dropDevice(id, func() (bool, error) {
		return c.accounts.removeDevice(role, installationID)
	})
	if err != nil {
		log.Printf("remove device: %v", err)
		removed.Result, removed.Reason = resultFailed, reasonNotSaved
		c.signaling.events.record(removed)
		c.setNotice(session, "没能移除设备，请重试。")
		return
	}
	if revoked || dropped {
		c.signaling.events.record(removed)
		c.setNotice(session, "设备已移除。")
	} else {
		c.setNotice(session, "这台设备已经不在了。")
	}
}

func consoleErrorText(err error) string {
	switch {
	case errors.Is(err, errInvalidCredentials):
		return "用户名或密码不对。"
	case errors.Is(err, errInvalidEmail):
		return "邮箱格式不对。"
	case errors.Is(err, errWeakPassword):
		return "密码至少 8 个字符，最多 72 字节。"
	case errors.Is(err, errEmailTaken):
		return "这个邮箱已经有使用者了。"
	default:
		log.Printf("admin console: %v", err)
		return "出错了，请重试。"
	}
}
