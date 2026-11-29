package main

import (
	"bytes"
	"crypto/rand"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"log"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"time"
	"unicode"
	"unicode/utf8"

	"golang.org/x/crypto/bcrypt"
)

// Accounts replace the shared access key (ADR 0004). The store keeps accounts, one-time
// invite codes and device credentials in one file in the Go service's data directory.
// Invite codes and device credentials are stored only as SHA-256 digests; passwords only
// as bcrypt hashes.

const (
	accountStoreFilename  = "accounts.json"
	ownerSetupFilename    = "owner-setup-code"
	maxStoredPasswordCost = 16
	defaultInviteLifetime = 7 * 24 * time.Hour
	defaultPasswordCost   = 12
	minPasswordLength     = 8
	maxPasswordBytes      = 72 // bcrypt ignores anything longer
	maxEmailLength        = 254
	maxDeviceNameLength   = 256
	maxInstallationLength = 256
)

var (
	errInvalidEmail       = errors.New("invalid email")
	errWeakPassword       = errors.New("password must be 8 to 72 bytes")
	errEmailTaken         = errors.New("email already registered")
	errInviteRequired     = errors.New("an invite code is required")
	errInviteInvalid      = errors.New("invite code is invalid, used or expired")
	errInvalidCredentials = errors.New("wrong email or password")
	errInvalidDevice      = errors.New("invalid device")
	errDeviceInUse        = errors.New("this installation is signed in to another account")
	errUnknownAccount     = errors.New("unknown account")
	errNotOwner           = errors.New("only the owner account can sign in to the admin console")
)

type storedAccount struct {
	ID           string    `json:"id"`
	Email        string    `json:"email"`
	PasswordHash string    `json:"passwordHash"`
	Owner        bool      `json:"owner"`
	CreatedAt    time.Time `json:"createdAt"`
}

type storedInvite struct {
	ID         string    `json:"id"`
	CodeDigest string    `json:"codeDigest"`
	CreatedAt  time.Time `json:"createdAt"`
	ExpiresAt  time.Time `json:"expiresAt"`
}

type storedDeviceCredential struct {
	CredentialDigest string     `json:"credentialDigest"`
	AccountID        string     `json:"accountId"`
	Role             deviceRole `json:"role"`
	InstallationID   string     `json:"installationId"`
	Name             string     `json:"name"`
	IssuedAt         time.Time  `json:"issuedAt"`
}

type accountData struct {
	Accounts []storedAccount          `json:"accounts"`
	Invites  []storedInvite           `json:"invites"`
	Devices  []storedDeviceCredential `json:"devices"`
}

func (d accountData) clone() accountData {
	return accountData{
		Accounts: slices.Clone(d.Accounts),
		Invites:  slices.Clone(d.Invites),
		Devices:  slices.Clone(d.Devices),
	}
}

// accountView is what the store hands out: never a hash.
type accountView struct {
	ID        string    `json:"id"`
	Email     string    `json:"email"`
	Owner     bool      `json:"owner"`
	CreatedAt time.Time `json:"createdAt"`
}

func (a storedAccount) view() accountView {
	return accountView{ID: a.ID, Email: a.Email, Owner: a.Owner, CreatedAt: a.CreatedAt}
}

type deviceInfo struct {
	Role           deviceRole `json:"role"`
	InstallationID string     `json:"installationId"`
	Name           string     `json:"name"`
}

func (d deviceInfo) validate() error {
	if d.Role != roleHost && d.Role != roleController {
		return fmt.Errorf("%w: role must be %q or %q", errInvalidDevice, roleHost, roleController)
	}
	if err := validateDeviceRegistrationFields(d.Name, d.InstallationID); err != nil {
		return fmt.Errorf("%w: %v", errInvalidDevice, err)
	}
	if len(d.Name) > maxDeviceNameLength || len(d.InstallationID) > maxInstallationLength {
		return fmt.Errorf("%w: name or installationId is too long", errInvalidDevice)
	}
	return nil
}

// authenticatedDevice is the result of checking a device credential.
type authenticatedDevice struct {
	Account accountView
	Device  deviceInfo
}

type accountStore struct {
	mu           sync.Mutex
	path         string // empty: kept in memory only
	now          func() time.Time
	passwordCost int
	data         accountData
	// While there is no account, registering the owner needs the code in this file, so nobody
	// on the internet can claim the owner account first. Empty for an in-memory store.
	setupCodePath string
	// Without a data directory there is no setup code file; the access key, when configured,
	// takes its place so the owner account cannot be claimed by whoever arrives first.
	setupCode string
	// Shared by the account API and the admin console, so each limit counts every attempt.
	failures *failureLimiter
	// Compared against when the email is unknown, so a login takes as long either way.
	dummyOnce sync.Once
	dummyHash []byte
}

func newMemoryAccountStore() *accountStore {
	s := &accountStore{now: time.Now, passwordCost: defaultPasswordCost}
	s.failures = newFailureLimiter(func() time.Time { return s.now() })
	return s
}

// openAccountStore loads accounts.json from dir, or starts empty when the file does not exist yet.
func openAccountStore(dir string) (*accountStore, error) {
	s := newMemoryAccountStore()
	info, err := os.Stat(dir)
	if err != nil {
		return nil, fmt.Errorf("open account store directory: %w", err)
	}
	if !info.IsDir() {
		return nil, fmt.Errorf("account store directory %q is not a directory", dir)
	}
	path := filepath.Join(dir, accountStoreFilename)
	info, err = os.Lstat(path)
	if errors.Is(err, os.ErrNotExist) {
		s.path = path
		return s, s.prepareOwnerSetup(dir)
	}
	if err != nil {
		return nil, fmt.Errorf("open account store: %w", err)
	}
	if !info.Mode().IsRegular() {
		return nil, fmt.Errorf("account store %q must be a regular file", path)
	}
	raw, err := os.ReadFile(path)
	if err != nil {
		return nil, fmt.Errorf("read account store: %w", err)
	}
	data, err := decodeAccountData(raw)
	if err != nil {
		return nil, fmt.Errorf("decode account store %q: %w", path, err)
	}
	s.data = data
	s.path = path
	return s, s.prepareOwnerSetup(dir)
}

// prepareOwnerSetup writes a one-time owner setup code while no account exists yet.
// An existing code is kept, so restarting the service does not change it.
func (s *accountStore) prepareOwnerSetup(dir string) error {
	path := filepath.Join(dir, ownerSetupFilename)
	if len(s.data.Accounts) > 0 {
		_ = os.Remove(path)
		return nil
	}
	s.setupCodePath = path
	if code, err := readOwnerSetupCode(path); err == nil && code != "" {
		return nil
	}
	if err := writeFileAtomically(path, []byte(rand.Text()+"\n")); err != nil {
		return fmt.Errorf("write owner setup code: %w", err)
	}
	return nil
}

func readOwnerSetupCode(path string) (string, error) {
	info, err := os.Lstat(path)
	if err != nil {
		return "", err
	}
	if !info.Mode().IsRegular() {
		return "", fmt.Errorf("%s must be a regular file", path)
	}
	raw, err := os.ReadFile(path)
	return strings.TrimSpace(string(raw)), err
}

func decodeAccountData(raw []byte) (accountData, error) {
	var data accountData
	if !utf8.Valid(raw) {
		return data, errors.New("invalid UTF-8")
	}
	if err := validateUniqueJSONKeys(raw); err != nil {
		return data, err
	}
	decoder := json.NewDecoder(bytes.NewReader(raw))
	decoder.DisallowUnknownFields()
	if err := decoder.Decode(&data); err != nil {
		return data, err
	}
	if decoder.More() {
		return data, errors.New("unexpected data after the JSON object")
	}
	accounts := make(map[string]bool)
	emails := make(map[string]bool)
	owners := 0
	for i, a := range data.Accounts {
		if a.ID == "" || accounts[a.ID] {
			return data, fmt.Errorf("account %d: missing or duplicate id", i+1)
		}
		if email, err := normalizeEmail(a.Email); err != nil || email != a.Email || emails[email] {
			return data, fmt.Errorf("account %d: invalid or duplicate email", i+1)
		}
		if cost, err := bcrypt.Cost([]byte(a.PasswordHash)); err != nil || cost > maxStoredPasswordCost ||
			len(a.PasswordHash) != 60 {
			return data, fmt.Errorf("account %d: invalid password hash", i+1)
		}
		if a.CreatedAt.IsZero() {
			return data, fmt.Errorf("account %d: missing createdAt", i+1)
		}
		if a.Owner {
			owners++
		}
		accounts[a.ID] = true
		emails[a.Email] = true
	}
	if len(data.Accounts) > 0 && owners != 1 {
		return data, fmt.Errorf("expected exactly one owner account, found %d", owners)
	}
	invites := make(map[string]bool)
	for i, invite := range data.Invites {
		if invite.ID == "" || invites[invite.ID] || !validDigest(invite.CodeDigest) || invites[invite.CodeDigest] ||
			invite.CreatedAt.IsZero() || !invite.ExpiresAt.After(invite.CreatedAt) {
			return data, fmt.Errorf("invite %d: missing or duplicate id or digest, or invalid timestamps", i+1)
		}
		invites[invite.ID] = true
		invites[invite.CodeDigest] = true
	}
	credentials := make(map[string]bool)
	installations := make(map[deviceID]bool)
	for i, d := range data.Devices {
		id := deviceID{role: d.Role, installationID: d.InstallationID}
		if !validDigest(d.CredentialDigest) || credentials[d.CredentialDigest] || installations[id] {
			return data, fmt.Errorf("device %d: invalid or duplicate credential or installation", i+1)
		}
		if !accounts[d.AccountID] {
			return data, fmt.Errorf("device %d: unknown account", i+1)
		}
		if err := (deviceInfo{Role: d.Role, InstallationID: d.InstallationID, Name: d.Name}).validate(); err != nil {
			return data, fmt.Errorf("device %d: %w", i+1, err)
		}
		if d.IssuedAt.IsZero() {
			return data, fmt.Errorf("device %d: missing issuedAt", i+1)
		}
		credentials[d.CredentialDigest] = true
		installations[id] = true
	}
	return data, nil
}

func validDigest(value string) bool {
	decoded, err := hex.DecodeString(value)
	return err == nil && len(decoded) == sha256.Size && value == strings.ToLower(value)
}

func digest(secret string) string {
	sum := sha256.Sum256([]byte(secret))
	return hex.EncodeToString(sum[:])
}

// normalizeEmail returns the login name used for lookups: trimmed and lowercased.
func normalizeEmail(email string) (string, error) {
	email = strings.ToLower(strings.TrimSpace(email))
	at := strings.IndexByte(email, '@')
	if len(email) > maxEmailLength || at <= 0 || at != strings.LastIndexByte(email, '@') ||
		at == len(email)-1 || !strings.Contains(email[at+1:], ".") || !utf8.ValidString(email) {
		return "", errInvalidEmail
	}
	for _, r := range email {
		if unicode.IsSpace(r) || unicode.IsControl(r) {
			return "", errInvalidEmail
		}
	}
	return email, nil
}

func validPassword(password string) bool {
	return utf8.RuneCountInString(password) >= minPasswordLength && len(password) <= maxPasswordBytes
}

// update applies change to a copy of the data, saves it, and only then makes it current,
// so a failed save leaves the store unchanged.
func (s *accountStore) update(change func(*accountData) error) error {
	next := s.data.clone()
	if err := change(&next); err != nil {
		return err
	}
	if err := s.save(next); err != nil {
		return err
	}
	s.data = next
	return nil
}

func (s *accountStore) save(data accountData) error {
	if s.path == "" {
		return nil
	}
	encoded, err := json.MarshalIndent(data, "", "  ")
	if err != nil {
		return err
	}
	if err := writeFileAtomically(s.path, append(encoded, '\n')); err != nil {
		return fmt.Errorf("save account store: %w", err)
	}
	return nil
}

// writeFileAtomically replaces path with a 0600 file holding contents, durably.
func writeFileAtomically(path string, contents []byte) error {
	dir := filepath.Dir(path)
	file, err := os.CreateTemp(dir, "."+filepath.Base(path)+"-*")
	if err != nil {
		return err
	}
	temporary := file.Name()
	defer os.Remove(temporary)
	_, writeErr := file.Write(contents)
	chmodErr := file.Chmod(0o600)
	syncErr := file.Sync()
	closeErr := file.Close()
	if err := errors.Join(writeErr, chmodErr, syncErr, closeErr); err != nil {
		return err
	}
	if err := os.Rename(temporary, path); err != nil {
		return err
	}
	directory, err := os.Open(dir)
	if err != nil {
		return err
	}
	return errors.Join(directory.Sync(), directory.Close())
}

func (s *accountStore) hashPassword(password string) (string, error) {
	hash, err := bcrypt.GenerateFromPassword([]byte(password), s.passwordCost)
	return string(hash), err
}

// register creates an account. The first account becomes the owner; it needs the owner setup
// code when the store has one. Every later account consumes a valid invite code.
func (s *accountStore) register(email, password, inviteCode string) (accountView, error) {
	email, err := normalizeEmail(email)
	if err != nil {
		return accountView{}, err
	}
	if !validPassword(password) {
		return accountView{}, errWeakPassword
	}
	// Check the code before anything else: without one, a caller learns nothing about which
	// emails exist and cannot make the service compute bcrypt hashes.
	s.mu.Lock()
	_, _, err = s.authorizeRegistration(s.data, inviteCode)
	s.mu.Unlock()
	if err != nil {
		return accountView{}, err
	}
	hash, err := s.hashPassword(password)
	if err != nil {
		return accountView{}, err
	}

	s.mu.Lock()
	defer s.mu.Unlock()
	var created storedAccount
	err = s.update(func(data *accountData) error {
		// Another registration may have used the code while the password was being hashed.
		owner, invite, err := s.authorizeRegistration(*data, inviteCode)
		if err != nil {
			return err
		}
		if slices.ContainsFunc(data.Accounts, func(a storedAccount) bool { return a.Email == email }) {
			return errEmailTaken
		}
		now := s.now().UTC()
		if invite >= 0 {
			data.Invites = slices.Delete(data.Invites, invite, invite+1)
		}
		data.Invites = slices.DeleteFunc(data.Invites, func(i storedInvite) bool { return !now.Before(i.ExpiresAt) })
		created = storedAccount{ID: rand.Text(), Email: email, PasswordHash: hash, Owner: owner, CreatedAt: now}
		data.Accounts = append(data.Accounts, created)
		return nil
	})
	if err != nil {
		return accountView{}, err
	}
	if created.Owner && s.setupCodePath != "" {
		if err := os.Remove(s.setupCodePath); err != nil && !errors.Is(err, os.ErrNotExist) {
			log.Printf("remove owner setup code: %v", err)
		}
		s.setupCodePath = ""
	}
	return created.view(), nil
}

// authorizeRegistration checks the code for a new account against data. It reports whether
// the account becomes the owner and which invite it consumes (-1 for none). The caller holds s.mu.
func (s *accountStore) authorizeRegistration(data accountData, code string) (owner bool, invite int, err error) {
	if len(data.Accounts) == 0 {
		expected := s.setupCode
		if s.setupCodePath != "" {
			var err error
			if expected, err = readOwnerSetupCode(s.setupCodePath); err != nil || expected == "" {
				return false, -1, errInviteInvalid
			}
		}
		if expected == "" {
			return true, -1, nil // local development: no data directory and no access key
		}
		if code == "" {
			return false, -1, errInviteRequired
		}
		if subtle.ConstantTimeCompare([]byte(expected), []byte(code)) != 1 {
			return false, -1, errInviteInvalid
		}
		return true, -1, nil
	}
	if code == "" {
		return false, -1, errInviteRequired
	}
	key := digest(code)
	now := s.now()
	index := slices.IndexFunc(data.Invites, func(i storedInvite) bool { return i.CodeDigest == key })
	if index < 0 || !now.Before(data.Invites[index].ExpiresAt) {
		return false, -1, errInviteInvalid
	}
	return false, index, nil
}

// login checks the password and issues a new device credential for this installation,
// replacing any earlier credential for the same role and installation ID.
func (s *accountStore) login(email, password string, device deviceInfo) (string, accountView, error) {
	if err := device.validate(); err != nil {
		return "", accountView{}, err
	}
	checked, err := s.checkPassword(email, password)
	if err != nil {
		return "", accountView{}, err
	}

	credential := rand.Text() + rand.Text()
	s.mu.Lock()
	defer s.mu.Unlock()
	var account storedAccount
	err = s.update(func(data *accountData) error {
		// The account may have changed while the password was being checked.
		index := slices.IndexFunc(data.Accounts, func(a storedAccount) bool { return a.ID == checked.ID })
		if index < 0 || data.Accounts[index].PasswordHash != checked.PasswordHash {
			return errInvalidCredentials
		}
		account = data.Accounts[index]
		// An installation ID is visible to other devices; it must not let one account take
		// over another account's device. Remove the device in the admin console first.
		if slices.ContainsFunc(data.Devices, func(d storedDeviceCredential) bool {
			return d.Role == device.Role && d.InstallationID == device.InstallationID && d.AccountID != account.ID
		}) {
			return errDeviceInUse
		}
		data.Devices = slices.DeleteFunc(data.Devices, func(d storedDeviceCredential) bool {
			return d.Role == device.Role && d.InstallationID == device.InstallationID
		})
		data.Devices = append(data.Devices, storedDeviceCredential{
			CredentialDigest: digest(credential),
			AccountID:        account.ID,
			Role:             device.Role,
			InstallationID:   device.InstallationID,
			Name:             device.Name,
			IssuedAt:         s.now().UTC(),
		})
		return nil
	})
	if err != nil {
		return "", accountView{}, err
	}
	return credential, account.view(), nil
}

// checkPassword verifies an email and password and returns the account as it was checked.
// An unknown email is compared against a dummy hash, so it takes as long as a wrong password.
func (s *accountStore) checkPassword(email, password string) (storedAccount, error) {
	email, emailErr := normalizeEmail(email)
	// bcrypt only looks at the first 72 bytes; registration never accepts a longer password.
	if len(password) > maxPasswordBytes {
		return storedAccount{}, errInvalidCredentials
	}
	s.dummyOnce.Do(func() {
		s.dummyHash, _ = bcrypt.GenerateFromPassword([]byte("unknown account"), s.passwordCost)
	})

	s.mu.Lock()
	index := slices.IndexFunc(s.data.Accounts, func(a storedAccount) bool { return a.Email == email })
	var account storedAccount
	hash := s.dummyHash
	if emailErr == nil && index >= 0 {
		account = s.data.Accounts[index]
		hash = []byte(account.PasswordHash)
	}
	s.mu.Unlock()

	if bcrypt.CompareHashAndPassword(hash, []byte(password)) != nil || emailErr != nil || index < 0 {
		return storedAccount{}, errInvalidCredentials
	}
	return account, nil
}

// verifyOwner checks the owner's email and password for the admin console.
func (s *accountStore) verifyOwner(email, password string) (accountView, error) {
	account, err := s.checkPassword(email, password)
	if err != nil {
		return accountView{}, err
	}
	if !account.Owner {
		return accountView{}, errNotOwner
	}
	return account.view(), nil
}

// authenticate looks up the device a credential was issued to.
func (s *accountStore) authenticate(credential string) (authenticatedDevice, bool) {
	if credential == "" {
		return authenticatedDevice{}, false
	}
	key := digest(credential)
	s.mu.Lock()
	defer s.mu.Unlock()
	index := slices.IndexFunc(s.data.Devices, func(d storedDeviceCredential) bool { return d.CredentialDigest == key })
	if index < 0 {
		return authenticatedDevice{}, false
	}
	d := s.data.Devices[index]
	account := slices.IndexFunc(s.data.Accounts, func(a storedAccount) bool { return a.ID == d.AccountID })
	if account < 0 {
		return authenticatedDevice{}, false
	}
	return authenticatedDevice{
		Account: s.data.Accounts[account].view(),
		Device:  deviceInfo{Role: d.Role, InstallationID: d.InstallationID, Name: d.Name},
	}, true
}

// credentialAccount reports the account an installation holds a credential for.
func (s *accountStore) credentialAccount(role deviceRole, installationID string) (string, bool) {
	s.mu.Lock()
	defer s.mu.Unlock()
	for _, d := range s.data.Devices {
		if d.Role == role && d.InstallationID == installationID {
			return d.AccountID, true
		}
	}
	return "", false
}

// createInvite issues a one-time invite code for the admin console.
func (s *accountStore) createInvite(lifetime time.Duration) (string, time.Time, error) {
	if lifetime <= 0 {
		lifetime = defaultInviteLifetime
	}
	code := rand.Text()
	s.mu.Lock()
	defer s.mu.Unlock()
	now := s.now().UTC()
	expires := now.Add(lifetime)
	err := s.update(func(data *accountData) error {
		data.Invites = slices.DeleteFunc(data.Invites, func(i storedInvite) bool { return !now.Before(i.ExpiresAt) })
		data.Invites = append(data.Invites, storedInvite{ID: rand.Text(), CodeDigest: digest(code), CreatedAt: now, ExpiresAt: expires})
		return nil
	})
	if err != nil {
		return "", time.Time{}, err
	}
	return code, expires, nil
}

// removeDevice revokes a device's credential. It reports whether the device was found.
func (s *accountStore) removeDevice(role deviceRole, installationID string) (bool, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	removed := false
	err := s.update(func(data *accountData) error {
		before := len(data.Devices)
		data.Devices = slices.DeleteFunc(data.Devices, func(d storedDeviceCredential) bool {
			return d.Role == role && d.InstallationID == installationID
		})
		removed = len(data.Devices) < before
		return nil
	})
	return removed, err
}

// resetPassword sets a new password and revokes the account's controller credentials.
// Host credentials stay valid so an unattended Mac mini keeps its connection.
func (s *accountStore) resetPassword(accountID, password string) error {
	if !validPassword(password) {
		return errWeakPassword
	}
	hash, err := s.hashPassword(password)
	if err != nil {
		return err
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.update(func(data *accountData) error {
		index := slices.IndexFunc(data.Accounts, func(a storedAccount) bool { return a.ID == accountID })
		if index < 0 {
			return errUnknownAccount
		}
		data.Accounts[index].PasswordHash = hash
		data.Devices = slices.DeleteFunc(data.Devices, func(d storedDeviceCredential) bool {
			return d.AccountID == accountID && d.Role == roleController
		})
		return nil
	})
}

// accountDevices lists the devices holding a credential for an account, for the admin console.
func (s *accountStore) accountDevices(accountID string) []deviceInfo {
	s.mu.Lock()
	defer s.mu.Unlock()
	var devices []deviceInfo
	for _, d := range s.data.Devices {
		if d.AccountID == accountID {
			devices = append(devices, deviceInfo{Role: d.Role, InstallationID: d.InstallationID, Name: d.Name})
		}
	}
	return devices
}

func (s *accountStore) accounts() []accountView {
	s.mu.Lock()
	defer s.mu.Unlock()
	views := make([]accountView, len(s.data.Accounts))
	for i, a := range s.data.Accounts {
		views[i] = a.view()
	}
	return views
}

// account returns one account by ID.
func (s *accountStore) account(id string) (accountView, bool) {
	s.mu.Lock()
	defer s.mu.Unlock()
	index := slices.IndexFunc(s.data.Accounts, func(a storedAccount) bool { return a.ID == id })
	if index < 0 {
		return accountView{}, false
	}
	return s.data.Accounts[index].view(), true
}

// hasAccounts reports whether any account exists, that is, whether the owner has registered.
func (s *accountStore) hasAccounts() bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	return len(s.data.Accounts) > 0
}

type inviteView struct {
	ID        string
	CreatedAt time.Time
	ExpiresAt time.Time
}

// pendingInvites lists invites that can still be used, newest first. Codes are not stored.
func (s *accountStore) pendingInvites() []inviteView {
	s.mu.Lock()
	defer s.mu.Unlock()
	now := s.now()
	var invites []inviteView
	for _, invite := range slices.Backward(s.data.Invites) {
		if now.Before(invite.ExpiresAt) {
			invites = append(invites, inviteView{ID: invite.ID, CreatedAt: invite.CreatedAt, ExpiresAt: invite.ExpiresAt})
		}
	}
	return invites
}

// revokeInvite deletes an unused invite. It reports whether the invite existed.
func (s *accountStore) revokeInvite(id string) (bool, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	revoked := false
	err := s.update(func(data *accountData) error {
		before := len(data.Invites)
		data.Invites = slices.DeleteFunc(data.Invites, func(i storedInvite) bool { return i.ID == id })
		revoked = len(data.Invites) < before
		return nil
	})
	return revoked, err
}

// changePassword replaces an account's password after checking the current one and revokes
// the account's controller credentials. Host credentials stay valid (see resetPassword).
func (s *accountStore) changePassword(accountID, current, replacement string) error {
	account, ok := s.account(accountID)
	if !ok {
		return errUnknownAccount
	}
	if _, err := s.checkPassword(account.Email, current); err != nil {
		return err
	}
	if !validPassword(replacement) {
		return errWeakPassword
	}
	hash, err := s.hashPassword(replacement)
	if err != nil {
		return err
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.update(func(data *accountData) error {
		index := slices.IndexFunc(data.Accounts, func(a storedAccount) bool { return a.ID == accountID })
		if index < 0 {
			return errUnknownAccount
		}
		data.Accounts[index].PasswordHash = hash
		// Like a reset: whoever signed in a controller with the old password is signed out.
		data.Devices = slices.DeleteFunc(data.Devices, func(d storedDeviceCredential) bool {
			return d.AccountID == accountID && d.Role == roleController
		})
		return nil
	})
}

// resetToTemporaryPassword gives an account a new random password, shown once to the owner,
// and revokes the account's controller credentials (see resetPassword).
func (s *accountStore) resetToTemporaryPassword(accountID string) (string, error) {
	password := rand.Text()
	return password, s.resetPassword(accountID, password)
}

type credentialedDevice struct {
	AccountID      string
	Role           deviceRole
	InstallationID string
	Name           string
	IssuedAt       time.Time
}

// credentialedDevices lists every device holding a credential, for the admin console.
func (s *accountStore) credentialedDevices() []credentialedDevice {
	s.mu.Lock()
	defer s.mu.Unlock()
	devices := make([]credentialedDevice, len(s.data.Devices))
	for i, d := range s.data.Devices {
		devices[i] = credentialedDevice{AccountID: d.AccountID, Role: d.Role, InstallationID: d.InstallationID,
			Name: d.Name, IssuedAt: d.IssuedAt}
	}
	return devices
}
