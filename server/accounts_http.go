package main

import (
	"bytes"
	"encoding/json"
	"errors"
	"io"
	"log"
	"net"
	"net/http"
	"slices"
	"strconv"
	"strings"
	"sync"
	"time"
)

// HTTP API for accounts, used by the host and controller apps (D-08, D-09):
//
//	POST /api/accounts/login     {"email", "password", "device": {...}}     → 200 {"account", "deviceCredential"}
//	POST /api/accounts/register  → 403 {"error": "registrationClosed"}: the admin creates users (ADR 0005)
//
// Errors return {"error": "<code>"}; the codes are listed in accountErrorCodes.

const (
	maxAccountRequestBytes = 4 << 10
	failureWindow          = 15 * time.Minute
	maxFailuresPerAccount  = 5
	maxFailuresPerAddress  = 20
	maxTrackedFailureKeys  = 1 << 16
)

type accountErrorCode string

const (
	codeInvalidRequest     accountErrorCode = "invalidRequest"
	codeInvalidEmail       accountErrorCode = "invalidEmail"
	codeWeakPassword       accountErrorCode = "weakPassword"
	codeEmailTaken         accountErrorCode = "emailTaken"
	codeRegistrationClosed accountErrorCode = "registrationClosed"
	codeInvalidCredentials accountErrorCode = "invalidCredentials"
	codeInvalidDevice      accountErrorCode = "invalidDevice"
	codeDeviceInUse        accountErrorCode = "deviceInUse"
	codeTooManyAttempts    accountErrorCode = "tooManyAttempts"
	codeInternal           accountErrorCode = "internalError"
)

type accountErrorBody struct {
	Error accountErrorCode `json:"error"`
}

type loginRequest struct {
	Email    string     `json:"email"`
	Password string     `json:"password"`
	Device   deviceInfo `json:"device"`
}

type loginResponse struct {
	Account          accountView `json:"account"`
	DeviceCredential string      `json:"deviceCredential"`
}

type accountsAPI struct {
	store    *accountStore
	failures *failureLimiter
	events   *eventLog // nil records nothing
}

func newAccountsHandler(store *accountStore, events *eventLog) http.Handler {
	api := &accountsAPI{store: store, failures: store.failures, events: events}
	mux := http.NewServeMux()
	mux.HandleFunc("POST /api/accounts/register", api.register)
	mux.HandleFunc("POST /api/accounts/login", api.login)
	return mux
}

// register answers apps released before DKS-487, which still offer to register: accounts are
// created by the admin in the admin console.
func (api *accountsAPI) register(w http.ResponseWriter, _ *http.Request) {
	writeAccountError(w, errRegistrationClosed)
}

func (api *accountsAPI) login(w http.ResponseWriter, r *http.Request) {
	var request loginRequest
	if !decodeAccountRequest(w, r, &request) {
		return
	}
	address := clientAddress(r)
	// Count per email and address together: someone elsewhere cannot lock a user out,
	// and the limit behaves the same whether or not the email has an account.
	email, err := normalizeEmail(request.Email)
	if err != nil {
		email = strings.TrimSpace(request.Email)
	}
	// The event names the email only when it is an account's: whatever else was typed in its place,
	// even shaped like an email, may be a password (DKS-530).
	loginEvent := event{Account: unknownAccount, Device: request.Device.Name, Role: request.Device.Role, IP: sourceAddress(r).IP}
	if normalized, err := normalizeEmail(request.Email); err == nil && api.store.hasAccountEmail(normalized) {
		loginEvent.Account = normalized
	}
	if loginEvent.Role != roleHost && loginEvent.Role != roleController {
		loginEvent.Role = ""
	}
	attempt, wait := api.failures.begin(address, "account:"+email+"|"+address)
	if wait > 0 {
		loginEvent.Type, loginEvent.Result, loginEvent.Reason = eventLoginFailed, resultFailed, loginRateLimited
		api.events.record(loginEvent)
		writeTooManyAttempts(w, wait)
		return
	}
	// Signing a host in again retires the share code of its old credential (ADR 0006).
	hadShareCode := request.Device.Role == roleHost && api.store.hostShareCodeID(request.Device.InstallationID) != ""
	credential, account, err := api.store.login(request.Email, request.Password, request.Device)
	if !errors.Is(err, errInvalidCredentials) {
		attempt.cancel()
	}
	if err != nil {
		loginEvent.Type, loginEvent.Result, loginEvent.Reason = eventLoginFailed, resultFailed, loginFailureReason(err)
		api.events.record(loginEvent)
		writeAccountError(w, err)
		return
	}
	loginEvent.Type, loginEvent.Result, loginEvent.Account = eventLoginSucceeded, resultOK, account.Email
	api.events.record(loginEvent)
	if hadShareCode && api.store.hostShareCodeID(request.Device.InstallationID) == "" {
		revoked := loginEvent
		revoked.Type, revoked.Reason = eventShareCodeRevoked, shareHostSignedInReason
		api.events.record(revoked)
	}
	writeAccountJSON(w, http.StatusOK, loginResponse{Account: account, DeviceCredential: credential})
}

// loginFailureReason words why a sign-in failed, for the event log.
func loginFailureReason(err error) string {
	switch {
	case errors.Is(err, errInvalidCredentials):
		return loginWrongPassword
	case errors.Is(err, errInvalidEmail):
		return "邮箱格式不对"
	case errors.Is(err, errInvalidDevice):
		return "设备信息不对"
	case errors.Is(err, errDeviceInUse):
		return "这台设备已登录在另一个账号下"
	default:
		return reasonServiceError
	}
}

// decodeAccountRequest accepts exactly one JSON object with known fields and no duplicate keys.
func decodeAccountRequest(w http.ResponseWriter, r *http.Request, destination any) bool {
	body, err := io.ReadAll(http.MaxBytesReader(w, r.Body, maxAccountRequestBytes))
	if err == nil {
		err = validateUniqueJSONKeys(body)
	}
	if err == nil {
		decoder := json.NewDecoder(bytes.NewReader(body))
		decoder.DisallowUnknownFields()
		err = decoder.Decode(destination)
		if err == nil && decoder.More() {
			err = errors.New("unexpected data after the JSON object")
		}
	}
	if err != nil {
		writeAccountJSON(w, http.StatusBadRequest, accountErrorBody{Error: codeInvalidRequest})
		return false
	}
	return true
}

func writeAccountError(w http.ResponseWriter, err error) {
	status, code := http.StatusInternalServerError, codeInternal
	switch {
	case errors.Is(err, errInvalidEmail):
		status, code = http.StatusBadRequest, codeInvalidEmail
	case errors.Is(err, errWeakPassword):
		status, code = http.StatusBadRequest, codeWeakPassword
	case errors.Is(err, errInvalidDevice):
		status, code = http.StatusBadRequest, codeInvalidDevice
	case errors.Is(err, errDeviceInUse):
		status, code = http.StatusConflict, codeDeviceInUse
	case errors.Is(err, errEmailTaken):
		status, code = http.StatusConflict, codeEmailTaken
	case errors.Is(err, errRegistrationClosed):
		status, code = http.StatusForbidden, codeRegistrationClosed
	case errors.Is(err, errInvalidCredentials):
		status, code = http.StatusUnauthorized, codeInvalidCredentials
	default:
		log.Printf("account request failed: %v", err)
	}
	writeAccountJSON(w, status, accountErrorBody{Error: code})
}

func writeTooManyAttempts(w http.ResponseWriter, wait time.Duration) {
	w.Header().Set("Retry-After", strconv.Itoa(int(wait.Round(time.Second)/time.Second)+1))
	writeAccountJSON(w, http.StatusTooManyRequests, accountErrorBody{Error: codeTooManyAttempts})
}

func writeAccountJSON(w http.ResponseWriter, status int, body any) {
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	w.Header().Set("Cache-Control", "no-store")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(body)
}

// clientAddress is the peer's IPv4 address or IPv6 /64. The Go service is reached directly,
// not through a proxy, so forwarding headers are ignored.
func clientAddress(r *http.Request) string {
	host, _, err := net.SplitHostPort(r.RemoteAddr)
	if err != nil {
		host = r.RemoteAddr
	}
	if ip := net.ParseIP(host); ip != nil && ip.To4() == nil {
		host = ip.Mask(net.CIDRMask(64, 128)).String() + "/64"
	}
	return "address:" + host
}

// failureLimiter counts failed attempts per key within a sliding window. An attempt is
// counted when it begins and given back with cancel when it turns out not to be a failure.
type failureLimiter struct {
	mu       sync.Mutex
	now      func() time.Time
	failures map[string][]time.Time
}

type failureAttempt struct {
	limiter *failureLimiter
	keys    []string
	at      time.Time
}

func newFailureLimiter(now func() time.Time) *failureLimiter {
	return &failureLimiter{now: now, failures: make(map[string][]time.Time)}
}

func failureLimit(key string) int {
	if strings.HasPrefix(key, "account:") {
		return maxFailuresPerAccount
	}
	return maxFailuresPerAddress
}

// begin counts an attempt against every key, or reports how long to wait when any key is at
// its limit. When the table is full of recent failures, new keys wait too, so filling the
// table cannot switch the limit off.
func (l *failureLimiter) begin(keys ...string) (failureAttempt, time.Duration) {
	l.mu.Lock()
	defer l.mu.Unlock()
	now := l.now()
	var wait time.Duration
	for _, key := range keys {
		recent := l.recent(key)
		if len(recent) >= failureLimit(key) {
			wait = max(wait, recent[len(recent)-failureLimit(key)].Add(failureWindow).Sub(now))
		} else if recent == nil && len(l.failures) >= maxTrackedFailureKeys {
			l.prune()
			if len(l.failures) >= maxTrackedFailureKeys {
				wait = max(wait, failureWindow)
			}
		}
	}
	if wait > 0 {
		return failureAttempt{}, wait
	}
	for _, key := range keys {
		l.failures[key] = append(l.failures[key], now)
	}
	return failureAttempt{limiter: l, keys: keys, at: now}, 0
}

// cancel gives the attempt back.
func (a failureAttempt) cancel() {
	if a.limiter == nil {
		return
	}
	l := a.limiter
	l.mu.Lock()
	defer l.mu.Unlock()
	for _, key := range a.keys {
		times := l.failures[key]
		if index := slices.Index(times, a.at); index >= 0 {
			times = slices.Delete(times, index, index+1)
		}
		if len(times) == 0 {
			delete(l.failures, key)
		} else {
			l.failures[key] = times
		}
	}
}

// prune drops keys with no failure inside the window. The caller holds l.mu.
func (l *failureLimiter) prune() {
	for key := range l.failures {
		l.recent(key)
	}
}

// recent drops failures older than the window and returns the rest. The caller holds l.mu.
func (l *failureLimiter) recent(key string) []time.Time {
	cutoff := l.now().Add(-failureWindow)
	times := l.failures[key]
	first := 0
	for first < len(times) && !times[first].After(cutoff) {
		first++
	}
	if first == len(times) {
		delete(l.failures, key)
		return nil
	}
	times = times[first:]
	l.failures[key] = times
	return times
}
