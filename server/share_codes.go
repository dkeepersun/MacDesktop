package main

import (
	"bytes"
	"crypto/rand"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"time"
	"unicode/utf8"
)

// Share codes (DKS-488, ADR 0006) let a signed-in user of another account control one host. The
// host creates its code over signaling; a controller of another account sends it on its own
// signaling connection (DKS-508) and then sees and controls that host, and nothing else of its
// account. A code does not expire: it works until the
// host replaces it, or until the host's device credential is revoked (the host is removed, its
// user deleted, or it signs in again).
//
// The codes live in their own file next to accounts.json, as SHA-256 digests. A Go service that
// predates share codes ignores the file, so a rollback keeps accounts.json readable.

const (
	shareCodeFilename = "share-codes.json"
	shareCodeLength   = 12
	// Crockford's base32: no I, L, O or U, so a code read aloud or copied by hand stays unambiguous.
	shareCodeAlphabet = "0123456789ABCDEFGHJKMNPQRSTVWXYZ"
)

var (
	errShareCodeRejected        = errors.New("share code is unknown or was replaced")
	errTooManyShareCodeAttempts = errors.New("too many wrong share codes")
	errShareCodeHostSignedOut   = errors.New("the host's device credential is no longer valid")
)

// storedShareCode is one host's current share code. It belongs to the device credential the
// host had when it created the code, so it stops working once that credential is revoked.
type storedShareCode struct {
	HostInstallationID   string `json:"hostInstallationId"`
	HostCredentialDigest string `json:"hostCredentialDigest"`
	CodeDigest           string `json:"codeDigest"`
	// CodeID tells the host whether the code it keeps is still the current one, without the code.
	CodeID    string    `json:"codeId"`
	CreatedAt time.Time `json:"createdAt"`
}

// shareAdmission is what a valid share code admits a controller to.
type shareAdmission struct {
	HostInstallationID string
	AccountID          string
	CodeID             string
}

// newShareCode returns 12 random characters of shareCodeAlphabet: 60 bits.
func newShareCode() string {
	random := make([]byte, shareCodeLength)
	rand.Read(random)
	code := make([]byte, shareCodeLength)
	for i, b := range random {
		code[i] = shareCodeAlphabet[b&31] // 256 is a multiple of 32, so each character is uniform
	}
	return string(code)
}

// formatShareCode groups a normalized code as XXXX-XXXX-XXXX, the way the host shows it.
func formatShareCode(code string) string {
	return code[:4] + "-" + code[4:8] + "-" + code[8:]
}

// normalizeShareCode accepts a code as people type it: any case, with or without hyphens and
// spaces, and with I, L and O read as 1, 1 and 0.
func normalizeShareCode(input string) (string, bool) {
	var code strings.Builder
	for _, r := range strings.ToUpper(input) {
		switch r {
		case '-', ' ':
			continue
		case 'I', 'L':
			r = '1'
		case 'O':
			r = '0'
		}
		if !strings.ContainsRune(shareCodeAlphabet, r) {
			return "", false
		}
		code.WriteRune(r)
	}
	if code.Len() != shareCodeLength {
		return "", false
	}
	return code.String(), true
}

func (s *accountStore) openShareCodes(dir string) error {
	path := filepath.Join(dir, shareCodeFilename)
	info, err := os.Lstat(path)
	if errors.Is(err, os.ErrNotExist) {
		s.shareCodePath = path
		return nil
	}
	if err != nil {
		return fmt.Errorf("open share codes: %w", err)
	}
	if !info.Mode().IsRegular() {
		return fmt.Errorf("share codes %q must be a regular file", path)
	}
	raw, err := os.ReadFile(path)
	if err != nil {
		return fmt.Errorf("read share codes: %w", err)
	}
	codes, err := decodeShareCodes(raw)
	if err != nil {
		return fmt.Errorf("decode share codes %q: %w", path, err)
	}
	s.shareCodes = codes
	s.shareCodePath = path
	return nil
}

func decodeShareCodes(raw []byte) ([]storedShareCode, error) {
	if !utf8.Valid(raw) {
		return nil, errors.New("invalid UTF-8")
	}
	if err := validateUniqueJSONKeys(raw); err != nil {
		return nil, err
	}
	var codes []storedShareCode
	decoder := json.NewDecoder(bytes.NewReader(raw))
	decoder.DisallowUnknownFields()
	if err := decoder.Decode(&codes); err != nil {
		return nil, err
	}
	if decoder.More() {
		return nil, errors.New("unexpected data after the JSON array")
	}
	hosts := make(map[string]bool)
	digests := make(map[string]bool)
	for i, c := range codes {
		if c.HostInstallationID == "" || hosts[c.HostInstallationID] {
			return nil, fmt.Errorf("share code %d: missing or duplicate host", i+1)
		}
		if !validDigest(c.HostCredentialDigest) || !validDigest(c.CodeDigest) || digests[c.CodeDigest] {
			return nil, fmt.Errorf("share code %d: invalid or duplicate digest", i+1)
		}
		if c.CodeID == "" || c.CreatedAt.IsZero() {
			return nil, fmt.Errorf("share code %d: missing codeId or createdAt", i+1)
		}
		hosts[c.HostInstallationID] = true
		digests[c.CodeDigest] = true
	}
	return codes, nil
}

func (s *accountStore) saveShareCodes(codes []storedShareCode) error {
	if s.shareCodePath == "" {
		return nil
	}
	if codes == nil {
		codes = []storedShareCode{}
	}
	encoded, err := json.MarshalIndent(codes, "", "  ")
	if err != nil {
		return err
	}
	if err := writeFileAtomically(s.shareCodePath, append(encoded, '\n')); err != nil {
		return fmt.Errorf("save share codes: %w", err)
	}
	return nil
}

// hostCredential returns the account of the host credential with this digest. The caller holds s.mu.
func (s *accountStore) hostCredential(installationID, credentialDigest string) (string, bool) {
	index := slices.IndexFunc(s.data.Devices, func(d storedDeviceCredential) bool {
		return d.Role == roleHost && d.InstallationID == installationID && d.CredentialDigest == credentialDigest
	})
	if index < 0 {
		return "", false
	}
	return s.data.Devices[index].AccountID, true
}

// createShareCode replaces the host's share code with a new one and returns it, formatted, with its
// ID. The host must still hold the credential it registered with. Codes whose host credential was
// revoked meanwhile are dropped from the file at the same time.
func (s *accountStore) createShareCode(hostInstallationID, credentialDigest string) (code, codeID string, err error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if _, ok := s.hostCredential(hostInstallationID, credentialDigest); !ok {
		return "", "", errShareCodeHostSignedOut
	}
	code = newShareCode()
	created := storedShareCode{
		HostInstallationID: hostInstallationID, HostCredentialDigest: credentialDigest,
		CodeDigest: digest(code), CodeID: rand.Text(), CreatedAt: s.now().UTC(),
	}
	next := slices.DeleteFunc(slices.Clone(s.shareCodes), func(c storedShareCode) bool {
		_, valid := s.hostCredential(c.HostInstallationID, c.HostCredentialDigest)
		return c.HostInstallationID == hostInstallationID || !valid || c.CodeDigest == created.CodeDigest
	})
	next = append(next, created)
	if err := s.saveShareCodes(next); err != nil {
		return "", "", err
	}
	s.shareCodes = next
	return formatShareCode(code), created.CodeID, nil
}

// deleteShareCode removes the host's share code, if it has one with this credential.
func (s *accountStore) deleteShareCode(hostInstallationID, credentialDigest string) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	next := slices.DeleteFunc(slices.Clone(s.shareCodes), func(c storedShareCode) bool {
		return c.HostInstallationID == hostInstallationID && c.HostCredentialDigest == credentialDigest
	})
	if len(next) == len(s.shareCodes) {
		return nil
	}
	if err := s.saveShareCodes(next); err != nil {
		return err
	}
	s.shareCodes = next
	return nil
}

// shareCodeID is the ID of the host's current share code, or "" when it has none that works with
// this credential.
func (s *accountStore) shareCodeID(hostInstallationID, credentialDigest string) string {
	s.mu.Lock()
	defer s.mu.Unlock()
	for _, c := range s.shareCodes {
		if c.HostInstallationID == hostInstallationID && c.HostCredentialDigest == credentialDigest {
			if _, ok := s.hostCredential(c.HostInstallationID, c.HostCredentialDigest); ok {
				return c.CodeID
			}
		}
	}
	return ""
}

// hostShareCodeID is the ID of the host's current share code, whichever credential it belongs to, or ""
// when the host has none that still works.
func (s *accountStore) hostShareCodeID(hostInstallationID string) string {
	s.mu.Lock()
	defer s.mu.Unlock()
	for _, c := range s.shareCodes {
		if c.HostInstallationID == hostInstallationID {
			if _, ok := s.hostCredential(c.HostInstallationID, c.HostCredentialDigest); ok {
				return c.CodeID
			}
		}
	}
	return ""
}

// accountEmail is the email of an account, for naming its controllers where they borrow a host.
func (s *accountStore) accountEmail(accountID string) string {
	account, _ := s.account(accountID)
	return account.Email
}

// admitShareCode checks a share code from a signed-in controller. Wrong codes count against each of
// limits like failed sign-ins: the address and "account:<id>|<address>" (failureLimit), so codes
// cannot be guessed.
func (s *accountStore) admitShareCode(input string, limits ...string) (shareAdmission, error) {
	attempt, wait := s.failures.begin(limits...)
	if wait > 0 {
		return shareAdmission{}, errTooManyShareCodeAttempts
	}
	code, ok := normalizeShareCode(input)
	if !ok {
		return shareAdmission{}, errShareCodeRejected
	}
	key := digest(code)
	s.mu.Lock()
	defer s.mu.Unlock()
	index := slices.IndexFunc(s.shareCodes, func(c storedShareCode) bool { return c.CodeDigest == key })
	if index < 0 {
		return shareAdmission{}, errShareCodeRejected
	}
	stored := s.shareCodes[index]
	accountID, ok := s.hostCredential(stored.HostInstallationID, stored.HostCredentialDigest)
	if !ok {
		return shareAdmission{}, errShareCodeRejected
	}
	attempt.cancel()
	return shareAdmission{HostInstallationID: stored.HostInstallationID, AccountID: accountID, CodeID: stored.CodeID}, nil
}
