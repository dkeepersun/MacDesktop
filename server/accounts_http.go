package main

import (
	"bytes"
	"encoding/json"
	"errors"
	"io"
	"log"
	"net"
	"net/http"
	"strconv"
	"strings"
	"sync"
	"time"
)

// HTTP API for accounts, used by the host and controller apps (D-08, D-09):
//
//	POST /api/accounts/register  {"email", "password", "inviteCode"?}       → 201 {"account"}
//	POST /api/accounts/login     {"email", "password", "device": {...}}     → 200 {"account", "deviceCredential"}
//
// Errors return {"error": "<code>"}; the codes are listed in accountErrorCodes.

const (
	maxAccountRequestBytes = 4 << 10
	failureWindow          = 15 * time.Minute
	maxFailuresPerAccount  = 5
	maxFailuresPerAddress  = 20
	maxTrackedFailureKeys  = 4096
)

type accountErrorCode string

const (
	codeInvalidRequest     accountErrorCode = "invalidRequest"
	codeInvalidEmail       accountErrorCode = "invalidEmail"
	codeWeakPassword       accountErrorCode = "weakPassword"
	codeEmailTaken         accountErrorCode = "emailTaken"
	codeInviteRequired     accountErrorCode = "inviteRequired"
	codeInviteInvalid      accountErrorCode = "inviteInvalid"
	codeInvalidCredentials accountErrorCode = "invalidCredentials"
	codeInvalidDevice      accountErrorCode = "invalidDevice"
	codeTooManyAttempts    accountErrorCode = "tooManyAttempts"
	codeInternal           accountErrorCode = "internalError"
)

type accountErrorBody struct {
	Error accountErrorCode `json:"error"`
}

type registerRequest struct {
	Email      string `json:"email"`
	Password   string `json:"password"`
	InviteCode string `json:"inviteCode,omitempty"`
}

type registerResponse struct {
	Account accountView `json:"account"`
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
}

func newAccountsHandler(store *accountStore) http.Handler {
	api := &accountsAPI{store: store, failures: newFailureLimiter(store.now)}
	mux := http.NewServeMux()
	mux.HandleFunc("POST /api/accounts/register", api.register)
	mux.HandleFunc("POST /api/accounts/login", api.login)
	return mux
}

func (api *accountsAPI) register(w http.ResponseWriter, r *http.Request) {
	address := clientAddress(r)
	if wait := api.failures.blocked(address); wait > 0 {
		writeTooManyAttempts(w, wait)
		return
	}
	var request registerRequest
	if !decodeAccountRequest(w, r, &request) {
		return
	}
	account, err := api.store.register(request.Email, request.Password, request.InviteCode)
	if err != nil {
		// Guessing invite codes counts against the address.
		if errors.Is(err, errInviteInvalid) || errors.Is(err, errInviteRequired) {
			api.failures.record(address)
		}
		writeAccountError(w, err)
		return
	}
	writeAccountJSON(w, http.StatusCreated, registerResponse{Account: account})
}

func (api *accountsAPI) login(w http.ResponseWriter, r *http.Request) {
	address := clientAddress(r)
	if wait := api.failures.blocked(address); wait > 0 {
		writeTooManyAttempts(w, wait)
		return
	}
	var request loginRequest
	if !decodeAccountRequest(w, r, &request) {
		return
	}
	accountKey := "account:" + strings.ToLower(strings.TrimSpace(request.Email))
	if wait := api.failures.blocked(accountKey); wait > 0 {
		writeTooManyAttempts(w, wait)
		return
	}
	credential, account, err := api.store.login(request.Email, request.Password, request.Device)
	if err != nil {
		if errors.Is(err, errInvalidCredentials) {
			api.failures.record(address)
			// Only real accounts are tracked, so made-up emails cannot crowd them out of the limiter.
			if api.store.hasAccount(request.Email) {
				api.failures.record(accountKey)
			}
		}
		writeAccountError(w, err)
		return
	}
	api.failures.clear(accountKey)
	writeAccountJSON(w, http.StatusOK, loginResponse{Account: account, DeviceCredential: credential})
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
	case errors.Is(err, errEmailTaken):
		status, code = http.StatusConflict, codeEmailTaken
	case errors.Is(err, errInviteRequired):
		status, code = http.StatusForbidden, codeInviteRequired
	case errors.Is(err, errInviteInvalid):
		status, code = http.StatusForbidden, codeInviteInvalid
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

// clientAddress is the peer's IP. The Go service is reached directly, not through a proxy,
// so forwarding headers are ignored.
func clientAddress(r *http.Request) string {
	host, _, err := net.SplitHostPort(r.RemoteAddr)
	if err != nil {
		host = r.RemoteAddr
	}
	return "address:" + host
}

// failureLimiter counts failed attempts per key within a sliding window.
type failureLimiter struct {
	mu       sync.Mutex
	now      func() time.Time
	failures map[string][]time.Time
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

// blocked reports how long key must wait before its next attempt, or 0.
func (l *failureLimiter) blocked(key string) time.Duration {
	l.mu.Lock()
	defer l.mu.Unlock()
	recent := l.recent(key)
	if len(recent) < failureLimit(key) {
		return 0
	}
	return recent[len(recent)-failureLimit(key)].Add(failureWindow).Sub(l.now())
}

func (l *failureLimiter) record(key string) {
	l.mu.Lock()
	defer l.mu.Unlock()
	if len(l.failures) >= maxTrackedFailureKeys {
		for other := range l.failures {
			if len(l.recent(other)) == 0 {
				delete(l.failures, other)
			}
		}
	}
	if _, tracked := l.failures[key]; !tracked && len(l.failures) >= maxTrackedFailureKeys {
		return
	}
	l.failures[key] = append(l.recent(key), l.now())
}

func (l *failureLimiter) clear(key string) {
	l.mu.Lock()
	defer l.mu.Unlock()
	delete(l.failures, key)
}

// recent drops failures older than the window. The caller holds l.mu.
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
