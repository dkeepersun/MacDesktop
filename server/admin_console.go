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

// The admin console signs the owner in with their account (ADR 0004, DKS-262) and replaces
// the access-key gate on "/" and "/events". Every page is server-rendered; every change is a
// POST form that redirects back to "/".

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
	"roleName": func(role deviceRole) string {
		if role == roleHost {
			return "主机"
		}
		return "控制端"
	},
}).Parse(adminConsoleSource))

type adminConsole struct {
	signaling *signaling
	accounts  *accountStore
	failures  *failureLimiter
	now       func() time.Time
	// How often an open /events stream rechecks that its session is still signed in.
	eventsCheck time.Duration

	mu       sync.Mutex
	sessions map[string]*consoleSession // keyed by the cookie's token
}

type consoleSession struct {
	accountID string
	csrf      string
	expires   time.Time
	flash     *consoleFlash
	notice    string
}

// consoleFlash is a secret shown exactly once: a new invite code or a temporary password.
type consoleFlash struct {
	Kind    string // "invite" or "password"
	Value   string
	Subject string
	Expires time.Time
}

type consoleDevice struct {
	Role           deviceRole
	InstallationID string
	Name           string
	AppVersion     string
	// ProtocolVersion is 0 for apps that predate DKS-257 and for devices not seen since a restart.
	ProtocolVersion int
	Online          bool
	LastSeen        time.Time
}

type consoleDeviceGroup struct {
	Title   string
	Note    string
	Devices []consoleDevice
}

type consolePage struct {
	Mode     string // "setup", "login" or "console"
	Error    string
	Email    string
	CSRF     string
	Owner    accountView
	Flash    *consoleFlash
	Notice   string
	Groups   []consoleDeviceGroup
	Sessions []adminSession
	Accounts []accountView
	Invites  []inviteView
	Revision string
}

func newAdminConsole(signaling *signaling, accounts *accountStore) *adminConsole {
	return &adminConsole{
		signaling:   signaling,
		accounts:    accounts,
		failures:    accounts.failures,
		now:         accounts.now,
		eventsCheck: eventsSessionCheck,
		sessions:    make(map[string]*consoleSession),
	}
}

// register adds the console's routes. They are more specific than the signaling handler's
// "/" and "/events", so they replace its access-key gate.
func (c *adminConsole) register(mux *http.ServeMux) {
	mux.HandleFunc("GET /{$}", c.servePage)
	mux.HandleFunc("GET /events", c.serveEvents)
	mux.HandleFunc("POST /admin/setup", c.setup)
	mux.HandleFunc("POST /admin/login", c.login)
	mux.HandleFunc("POST /admin/logout", c.changeAction(c.logout))
	mux.HandleFunc("POST /admin/invites", c.changeAction(c.createInvite))
	mux.HandleFunc("POST /admin/invites/revoke", c.changeAction(c.revokeInvite))
	mux.HandleFunc("POST /admin/accounts/reset-password", c.changeAction(c.resetPassword))
	mux.HandleFunc("POST /admin/password", c.changeAction(c.changePassword))
	mux.HandleFunc("POST /admin/devices/remove", c.changeAction(c.removeDevice))
}

func (c *adminConsole) servePage(w http.ResponseWriter, r *http.Request) {
	if !c.accounts.hasAccounts() {
		c.render(w, http.StatusOK, consolePage{Mode: "setup"})
		return
	}
	token, session := c.session(r)
	if session == nil {
		c.render(w, http.StatusOK, consolePage{Mode: "login"})
		return
	}
	owner, ok := c.accounts.account(session.accountID)
	if !ok || !owner.Owner {
		c.endSession(token)
		c.render(w, http.StatusOK, consolePage{Mode: "login"})
		return
	}
	c.mu.Lock()
	flash, notice := session.flash, session.notice
	session.flash, session.notice = nil, ""
	csrf := session.csrf
	c.mu.Unlock()

	snapshot := c.signaling.adminSnapshot()
	page := consolePage{
		Mode:     "console",
		CSRF:     csrf,
		Owner:    owner,
		Flash:    flash,
		Notice:   notice,
		Groups:   c.deviceGroups(),
		Sessions: snapshot.Sessions,
		Accounts: c.accounts.accounts(),
		Invites:  c.accounts.pendingInvites(),
		Revision: snapshot.Revision,
	}
	c.render(w, http.StatusOK, page)
}

// deviceGroups lists devices under the account their credential belongs to. Devices that
// registered with the access key are listed separately until the apps sign in (D-08, D-09).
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
			Note:    "这些设备用访问密钥登记。App 改用账号登录之前，移除后它们重连时会重新出现。",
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
	if !c.now().Before(session.expires) {
		delete(c.sessions, cookie.Value)
		return "", nil
	}
	return cookie.Value, session
}

func (c *adminConsole) startSession(w http.ResponseWriter, r *http.Request, accountID string) {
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
	c.sessions[token] = &consoleSession{accountID: accountID, csrf: rand.Text(), expires: now.Add(adminSessionLifetime)}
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

// endOtherSessions signs an account out everywhere except the given session.
func (c *adminConsole) endOtherSessions(accountID, keep string) {
	c.mu.Lock()
	defer c.mu.Unlock()
	for key, session := range c.sessions {
		if session.accountID == accountID && key != keep {
			delete(c.sessions, key)
		}
	}
}

// signedInOwner reports whether the request's session still belongs to the owner account.
func (c *adminConsole) signedInOwner(r *http.Request) bool {
	_, session := c.session(r)
	if session == nil {
		return false
	}
	owner, ok := c.accounts.account(session.accountID)
	return ok && owner.Owner
}

// serveEvents streams the signaling revision like serveAdminEvents, and ends the stream once
// the session is signed out or expires, so an open page cannot keep receiving updates.
func (c *adminConsole) serveEvents(w http.ResponseWriter, r *http.Request) {
	if !c.signedInOwner(r) {
		http.Error(w, "Unauthorized", http.StatusUnauthorized)
		return
	}
	w.Header().Set("Content-Type", "text/event-stream")
	w.Header().Set("Cache-Control", "no-store")
	response := http.NewResponseController(w)
	recheck := time.NewTicker(c.eventsCheck)
	defer recheck.Stop()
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
			if !c.signedInOwner(r) {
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

// changeAction runs a signed-in owner's form post after checking its origin and CSRF token,
// then redirects back to the console.
func (c *adminConsole) changeAction(action consoleAction) http.HandlerFunc {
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
		if owner, ok := c.accounts.account(session.accountID); !ok || !owner.Owner {
			c.endSession(token)
			http.Error(w, "Unauthorized", http.StatusUnauthorized)
			return
		}
		action(w, r, token, session)
		http.Redirect(w, r, "/", http.StatusSeeOther)
	}
}

func (c *adminConsole) setNotice(session *consoleSession, notice string, flash *consoleFlash) {
	c.mu.Lock()
	defer c.mu.Unlock()
	session.notice = notice
	session.flash = flash
}

func (c *adminConsole) setup(w http.ResponseWriter, r *http.Request) {
	if !sameOrigin(r) {
		http.Error(w, "Forbidden", http.StatusForbidden)
		return
	}
	if !parseConsoleForm(w, r) {
		return
	}
	email := r.PostForm.Get("email")
	attempt, wait := c.failures.begin(clientAddress(r))
	if wait > 0 {
		c.render(w, http.StatusTooManyRequests, consolePage{Mode: "setup", Email: email, Error: "尝试次数过多，请稍后再试。"})
		return
	}
	if c.accounts.hasAccounts() {
		attempt.cancel()
		http.Redirect(w, r, "/", http.StatusSeeOther)
		return
	}
	account, err := c.accounts.register(email, r.PostForm.Get("password"), strings.TrimSpace(r.PostForm.Get("setupCode")))
	if !errors.Is(err, errInviteInvalid) && !errors.Is(err, errInviteRequired) {
		attempt.cancel()
	}
	if err == nil && !account.Owner {
		err = errInviteInvalid
	}
	if err != nil {
		c.render(w, http.StatusBadRequest, consolePage{Mode: "setup", Email: email, Error: consoleErrorText(err)})
		return
	}
	c.startSession(w, r, account.ID)
	http.Redirect(w, r, "/", http.StatusSeeOther)
}

func (c *adminConsole) login(w http.ResponseWriter, r *http.Request) {
	if !sameOrigin(r) {
		http.Error(w, "Forbidden", http.StatusForbidden)
		return
	}
	if !parseConsoleForm(w, r) {
		return
	}
	email := r.PostForm.Get("email")
	address := clientAddress(r)
	key := strings.TrimSpace(email)
	if normalized, err := normalizeEmail(email); err == nil {
		key = normalized
	}
	attempt, wait := c.failures.begin(address, "account:"+key+"|"+address)
	if wait > 0 {
		c.render(w, http.StatusTooManyRequests, consolePage{Mode: "login", Email: email, Error: "尝试次数过多，请稍后再试。"})
		return
	}
	owner, err := c.accounts.verifyOwner(email, r.PostForm.Get("password"))
	if !errors.Is(err, errInvalidCredentials) {
		attempt.cancel()
	}
	if err != nil {
		c.render(w, http.StatusUnauthorized, consolePage{Mode: "login", Email: email, Error: consoleErrorText(err)})
		return
	}
	c.startSession(w, r, owner.ID)
	http.Redirect(w, r, "/", http.StatusSeeOther)
}

func (c *adminConsole) logout(w http.ResponseWriter, r *http.Request, token string, _ *consoleSession) {
	c.endSession(token)
	http.SetCookie(w, &http.Cookie{Name: adminCookieName, Value: "", Path: "/", MaxAge: -1, HttpOnly: true,
		Secure: r.TLS != nil, SameSite: http.SameSiteStrictMode})
}

func (c *adminConsole) createInvite(_ http.ResponseWriter, _ *http.Request, _ string, session *consoleSession) {
	code, expires, err := c.accounts.createInvite(0)
	if err != nil {
		log.Printf("create invite: %v", err)
		c.setNotice(session, "没能生成邀请码，请重试。", nil)
		return
	}
	c.setNotice(session, "", &consoleFlash{Kind: "invite", Value: code, Expires: expires})
}

func (c *adminConsole) revokeInvite(_ http.ResponseWriter, r *http.Request, _ string, session *consoleSession) {
	revoked, err := c.accounts.revokeInvite(r.PostForm.Get("id"))
	switch {
	case err != nil:
		log.Printf("revoke invite: %v", err)
		c.setNotice(session, "没能作废邀请码，请重试。", nil)
	case revoked:
		c.setNotice(session, "邀请码已作废。", nil)
	default:
		c.setNotice(session, "这个邀请码已经用掉或过期了。", nil)
	}
}

func (c *adminConsole) resetPassword(_ http.ResponseWriter, r *http.Request, _ string, session *consoleSession) {
	accountID := r.PostForm.Get("accountId")
	account, ok := c.accounts.account(accountID)
	if !ok {
		c.setNotice(session, "找不到这个账号。", nil)
		return
	}
	if accountID == session.accountID {
		c.setNotice(session, "修改自己的密码请用下面的「修改密码」。", nil)
		return
	}
	password, err := c.accounts.resetToTemporaryPassword(accountID)
	if err != nil {
		log.Printf("reset password: %v", err)
		c.setNotice(session, "没能重置密码，请重试。", nil)
		return
	}
	c.signaling.signOutControllers(accountID)
	c.setNotice(session, "", &consoleFlash{Kind: "password", Value: password, Subject: account.Email})
}

func (c *adminConsole) changePassword(_ http.ResponseWriter, r *http.Request, token string, session *consoleSession) {
	owner, _ := c.accounts.account(session.accountID)
	address := clientAddress(r)
	// Guessing the current password counts like a failed sign-in.
	attempt, wait := c.failures.begin(address, "account:"+owner.Email+"|"+address)
	if wait > 0 {
		c.setNotice(session, "尝试次数过多，请稍后再试。", nil)
		return
	}
	err := c.accounts.changePassword(session.accountID, r.PostForm.Get("current"), r.PostForm.Get("password"))
	if !errors.Is(err, errInvalidCredentials) {
		attempt.cancel()
	}
	if err != nil {
		c.setNotice(session, consoleErrorText(err), nil)
		return
	}
	c.endOtherSessions(session.accountID, token)
	c.signaling.signOutControllers(session.accountID)
	c.setNotice(session, "密码已修改。其他浏览器里的管理台已退出，这个账号的控制端要重新登录。", nil)
}

func (c *adminConsole) removeDevice(_ http.ResponseWriter, r *http.Request, _ string, session *consoleSession) {
	role := deviceRole(r.PostForm.Get("role"))
	installationID := r.PostForm.Get("installationId")
	if (role != roleHost && role != roleController) || installationID == "" {
		c.setNotice(session, "找不到这台设备。", nil)
		return
	}
	// Invalidate resumable sessions before committing account credential revocation.
	id := deviceID{role: role, installationID: installationID}
	dropped, err := c.signaling.dropDevice(id)
	if err != nil {
		log.Printf("save device registry after removing a device: %v", err)
		c.setNotice(session, "没能移除设备，请重试。", nil)
		return
	}
	revoked, err := c.accounts.removeDevice(role, installationID)
	if err != nil {
		log.Printf("remove device credential: %v", err)
		c.setNotice(session, "没能移除设备，请重试。", nil)
		return
	}
	if revoked {
		// The device may have reconnected with its credential between the two steps. Registration
		// checks credentials under the signaling lock, so it has registered by now and this drops it.
		if _, err := c.signaling.dropDevice(id); err != nil {
			log.Printf("save device registry after removing a reconnected device: %v", err)
		}
	}
	if revoked || dropped {
		c.setNotice(session, "设备已移除。", nil)
	} else {
		c.setNotice(session, "这台设备已经不在了。", nil)
	}
}

func consoleErrorText(err error) string {
	switch {
	case errors.Is(err, errInvalidCredentials):
		return "邮箱或密码不对。"
	case errors.Is(err, errNotOwner):
		return "只有机主账号能登录管理台。"
	case errors.Is(err, errInvalidEmail):
		return "邮箱格式不对。"
	case errors.Is(err, errWeakPassword):
		return "密码至少 8 个字符，最多 72 字节。"
	case errors.Is(err, errInviteRequired), errors.Is(err, errInviteInvalid):
		return "机主设置码不对。在 Go 服务的数据目录里查看 owner-setup-code。"
	case errors.Is(err, errEmailTaken):
		return "这个邮箱已经注册过了。"
	default:
		log.Printf("admin console: %v", err)
		return "出错了，请重试。"
	}
}
