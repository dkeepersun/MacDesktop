package main

import (
	"bytes"
	"crypto/rand"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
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

// Accounts replace the shared access key (ADR 0004). Users are created by the admin in the
// admin console (ADR 0005); nobody registers from the apps. The store keeps the admin, the
// users and their device credentials in one file in the Go service's data directory. Device
// credentials are stored only as SHA-256 digests; passwords only as bcrypt hashes.

const (
	accountStoreFilename  = "accounts.json"
	maxStoredPasswordCost = 16
	defaultPasswordCost   = 12
	// The admin console's only sign-in. Until the admin changes it, the password is the
	// well-known initial one, and the console offers nothing but changing it (DKS-487).
	adminUsername         = "admin"
	initialAdminPassword  = "123qwe"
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
	errRegistrationClosed = errors.New("accounts are created by the admin")
	errInvalidCredentials = errors.New("wrong email or password")
	errInvalidDevice      = errors.New("invalid device")
	errDeviceInUse        = errors.New("this installation is signed in to another account")
	errUnknownAccount     = errors.New("unknown account")
)

type storedAccount struct {
	ID           string    `json:"id"`
	Email        string    `json:"email"`
	PasswordHash string    `json:"passwordHash"`
	CreatedAt    time.Time `json:"createdAt"`
}

// storedAdmin is the admin console's sign-in. It is saved once the admin changes the initial
// password; until then the store has none and the initial password applies.
type storedAdmin struct {
	PasswordHash string    `json:"passwordHash"`
	ChangedAt    time.Time `json:"changedAt"`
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
	Admin    *storedAdmin             `json:"admin,omitempty"`
	Accounts []storedAccount          `json:"accounts"`
	Devices  []storedDeviceCredential `json:"devices"`
}

func (d accountData) clone() accountData {
	clone := accountData{Accounts: slices.Clone(d.Accounts), Devices: slices.Clone(d.Devices)}
	if d.Admin != nil {
		admin := *d.Admin
		clone.Admin = &admin
	}
	return clone
}

// accountFile is how accounts.json is read. Files written before DKS-487 also hold an owner
// flag on one account and invite codes; both are accepted and dropped, so the former owner
// becomes an ordinary user with the same password and devices.
type accountFile struct {
	Admin    *storedAdmin             `json:"admin,omitempty"`
	Accounts []fileAccount            `json:"accounts"`
	Invites  []json.RawMessage        `json:"invites,omitempty"`
	Devices  []storedDeviceCredential `json:"devices"`
}

type fileAccount struct {
	storedAccount
	Owner bool `json:"owner,omitempty"`
}

// accountView is what the store hands out: never a hash. Apps released before DKS-487 expect
// an "owner" field in the account API's responses, so it is always sent, always false.
type accountView struct {
	ID        string    `json:"id"`
	Email     string    `json:"email"`
	Owner     bool      `json:"owner"`
	CreatedAt time.Time `json:"createdAt"`
}

func (a storedAccount) view() accountView {
	return accountView{ID: a.ID, Email: a.Email, CreatedAt: a.CreatedAt}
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
	// Shared by the account API and the admin console, so each limit counts every attempt.
	failures *failureLimiter
	// Compared against when the email is unknown, so a login takes as long either way.
	dummyOnce sync.Once
	dummyHash []byte
	// The initial admin password's hash, compared against until the admin changes it.
	initialAdminOnce sync.Once
	initialAdminHash []byte
	// Counts admin password changes since the service started. Console sessions live only in
	// memory, so the count does not need to survive a restart.
	adminGenerationCount uint64
	// Tests run this after the new admin password is hashed, before it is written.
	adminPasswordHashed func()
	// Each host's current share code (share_codes.go), saved to shareCodePath, guarded by mu.
	shareCodes    []storedShareCode
	shareCodePath string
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
	if err := s.openShareCodes(dir); err != nil {
		return nil, err
	}
	path := filepath.Join(dir, accountStoreFilename)
	info, err = os.Lstat(path)
	if errors.Is(err, os.ErrNotExist) {
		s.path = path
		return s, nil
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
	return s, nil
}

func decodeAccountData(raw []byte) (accountData, error) {
	var data accountData
	var file accountFile
	if !utf8.Valid(raw) {
		return data, errors.New("invalid UTF-8")
	}
	if err := validateUniqueJSONKeys(raw); err != nil {
		return data, err
	}
	decoder := json.NewDecoder(bytes.NewReader(raw))
	decoder.DisallowUnknownFields()
	if err := decoder.Decode(&file); err != nil {
		return data, err
	}
	if decoder.More() {
		return data, errors.New("unexpected data after the JSON object")
	}
	if admin := file.Admin; admin != nil {
		if !validPasswordHash(admin.PasswordHash) || admin.ChangedAt.IsZero() {
			return data, errors.New("admin: invalid password hash or missing changedAt")
		}
	}
	data.Admin = file.Admin
	data.Devices = file.Devices
	for _, a := range file.Accounts {
		data.Accounts = append(data.Accounts, a.storedAccount)
	}
	accounts := make(map[string]bool)
	emails := make(map[string]bool)
	for i, a := range data.Accounts {
		if a.ID == "" || accounts[a.ID] {
			return data, fmt.Errorf("account %d: missing or duplicate id", i+1)
		}
		if email, err := normalizeEmail(a.Email); err != nil || email != a.Email || emails[email] {
			return data, fmt.Errorf("account %d: invalid or duplicate email", i+1)
		}
		if !validPasswordHash(a.PasswordHash) {
			return data, fmt.Errorf("account %d: invalid password hash", i+1)
		}
		if a.CreatedAt.IsZero() {
			return data, fmt.Errorf("account %d: missing createdAt", i+1)
		}
		accounts[a.ID] = true
		emails[a.Email] = true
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

func validPasswordHash(hash string) bool {
	cost, err := bcrypt.Cost([]byte(hash))
	return err == nil && cost <= maxStoredPasswordCost && len(hash) == 60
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

// createAccount adds a user with an initial password, for the admin console.
func (s *accountStore) createAccount(email, password string) (accountView, error) {
	email, err := normalizeEmail(email)
	if err != nil {
		return accountView{}, err
	}
	if !validPassword(password) {
		return accountView{}, errWeakPassword
	}
	hash, err := s.hashPassword(password)
	if err != nil {
		return accountView{}, err
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	var created storedAccount
	err = s.update(func(data *accountData) error {
		if slices.ContainsFunc(data.Accounts, func(a storedAccount) bool { return a.Email == email }) {
			return errEmailTaken
		}
		created = storedAccount{ID: rand.Text(), Email: email, PasswordHash: hash, CreatedAt: s.now().UTC()}
		data.Accounts = append(data.Accounts, created)
		return nil
	})
	if err != nil {
		return accountView{}, err
	}
	return created.view(), nil
}

// deleteAccount removes a user and revokes every device credential it holds. The caller
// disconnects its devices (signaling.dropAccount).
func (s *accountStore) deleteAccount(accountID string) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.update(func(data *accountData) error {
		before := len(data.Accounts)
		data.Accounts = slices.DeleteFunc(data.Accounts, func(a storedAccount) bool { return a.ID == accountID })
		if len(data.Accounts) == before {
			return errUnknownAccount
		}
		data.Devices = slices.DeleteFunc(data.Devices, func(d storedDeviceCredential) bool { return d.AccountID == accountID })
		return nil
	})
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

func (s *accountStore) initialAdminPasswordHash() []byte {
	s.initialAdminOnce.Do(func() {
		s.initialAdminHash, _ = bcrypt.GenerateFromPassword([]byte(initialAdminPassword), s.passwordCost)
	})
	return s.initialAdminHash
}

// verifyAdmin checks the admin console's username and password. It returns the admin password
// generation the password was checked against and whether that is still the initial password.
// The generation changes with every password change, so a sign-in that was checked against
// the old password while the password changed cannot use the new one (see adminGeneration).
func (s *accountStore) verifyAdmin(username, password string) (generation uint64, initial bool, err error) {
	if len(password) > maxPasswordBytes {
		return 0, false, errInvalidCredentials
	}
	s.mu.Lock()
	admin, generation := s.data.Admin, s.adminGenerationCount
	s.mu.Unlock()
	hash := s.initialAdminPasswordHash()
	if admin != nil {
		hash = []byte(admin.PasswordHash)
	}
	matches := bcrypt.CompareHashAndPassword(hash, []byte(password)) == nil
	if !matches || !strings.EqualFold(strings.TrimSpace(username), adminUsername) {
		return 0, false, errInvalidCredentials
	}
	return generation, admin == nil, nil
}

// checkAdmin verifies the admin console's username and password. It reports whether the admin
// still has the initial password and so has to change it before doing anything else.
func (s *accountStore) checkAdmin(username, password string) (mustChangePassword bool, err error) {
	_, initial, err := s.verifyAdmin(username, password)
	return initial, err
}

// adminGeneration is the current admin password generation. A console session belongs to the
// generation it signed in with and ends once the password changes (adminConsole.session).
func (s *accountStore) adminGeneration() uint64 {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.adminGenerationCount
}

// adminMustChangePassword reports whether the admin still has the initial password.
func (s *accountStore) adminMustChangePassword() bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.data.Admin == nil
}

// changeAdminPassword replaces the admin's password after checking the current one.
func (s *accountStore) changeAdminPassword(current, replacement string) error {
	_, err := s.changeAdminPasswordFrom(current, replacement)
	return err
}

// changeAdminPasswordFrom replaces the admin's password after checking the current one, and
// returns the new generation. If the password changed while the current one was being checked,
// the change is refused: the current password no longer is the one that was checked.
func (s *accountStore) changeAdminPasswordFrom(current, replacement string) (uint64, error) {
	checked, _, err := s.verifyAdmin(adminUsername, current)
	if err != nil {
		return 0, err
	}
	if !validPassword(replacement) {
		return 0, errWeakPassword
	}
	// The initial password is shorter than any valid one, so it cannot be chosen again.
	hash, err := s.hashPassword(replacement)
	if err != nil {
		return 0, err
	}
	if s.adminPasswordHashed != nil {
		s.adminPasswordHashed()
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.adminGenerationCount != checked {
		return 0, errInvalidCredentials
	}
	err = s.update(func(data *accountData) error {
		data.Admin = &storedAdmin{PasswordHash: hash, ChangedAt: s.now().UTC()}
		return nil
	})
	if err != nil {
		return 0, err
	}
	s.adminGenerationCount++
	return s.adminGenerationCount, nil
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

// hasAccountEmail reports whether a normalized email is an account's.
func (s *accountStore) hasAccountEmail(email string) bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	return slices.ContainsFunc(s.data.Accounts, func(a storedAccount) bool { return a.Email == email })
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

// resetToTemporaryPassword gives an account a new random password, shown once to the admin,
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
