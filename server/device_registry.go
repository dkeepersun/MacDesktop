package main

import (
	"bytes"
	"cmp"
	"encoding/json"
	"errors"
	"fmt"
	"log"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strconv"
	"time"
	"unicode/utf16"
	"unicode/utf8"
)

const deviceRegistryFilename = "devices.json"

// time.Parse accepts some values outside RFC 3339, including out-of-range UTC offsets.
var registryTimestampPattern = regexp.MustCompile(`^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d+)?(?:Z|[+-](?:[01]\d|2[0-3]):[0-5]\d)$`)

type savedDevice struct {
	Role           deviceRole `json:"role"`
	InstallationID string     `json:"installationId"`
	Name           string     `json:"name"`
	LastSeen       time.Time  `json:"lastSeen"`
	ResumeKey      string     `json:"resumeKey,omitempty"`
	// The account whose credential the device last registered with. Required (DKS-593).
	AccountID string `json:"accountId"`
}

func (d *savedDevice) decodeFields(fields map[string]json.RawMessage) error {
	var lastSeen string
	for key, value := range fields {
		var destination any
		switch key {
		case "role":
			destination = &d.Role
		case "installationId":
			destination = &d.InstallationID
		case "name":
			destination = &d.Name
		case "lastSeen":
			destination = &lastSeen
		case "resumeKey":
			destination = &d.ResumeKey
		case "accountId":
			destination = &d.AccountID
		default:
			return fmt.Errorf("unknown field %q", key)
		}
		if err := json.Unmarshal(value, destination); err != nil {
			return fmt.Errorf("field %q: %w", key, err)
		}
	}
	if d.Role != roleHost && d.Role != roleController {
		return errors.New(`field "role": expected "host" or "controller"`)
	}
	if err := validateDeviceRegistrationFields(d.Name, d.InstallationID); err != nil {
		return err
	}
	if d.AccountID == "" {
		return errors.New(`field "accountId": required`)
	}
	if lastSeen == "" {
		return errors.New(`field "lastSeen": timestamp is required`)
	}
	if !registryTimestampPattern.MatchString(lastSeen) {
		return errors.New(`field "lastSeen": expected an RFC 3339 timestamp with a valid UTC offset`)
	}
	parsed, err := time.Parse(time.RFC3339Nano, lastSeen)
	if err != nil {
		return fmt.Errorf("field \"lastSeen\": invalid RFC 3339 timestamp: %w", err)
	}
	if parsed.IsZero() {
		return errors.New(`field "lastSeen": zero time cannot represent a registration`)
	}
	d.LastSeen = parsed
	return nil
}

func (d *registeredDevice) registryRecord(id deviceID) savedDevice {
	return savedDevice{
		Role: id.role, InstallationID: id.installationID, Name: d.name, LastSeen: d.lastSeen, ResumeKey: d.resumeKey,
		AccountID: d.accountID,
	}
}

func (s *signaling) loadDeviceRegistry(dir string) error {
	info, err := os.Stat(dir)
	if err != nil {
		return fmt.Errorf("open device registry directory: %w", err)
	}
	if !info.IsDir() {
		return fmt.Errorf("device registry directory %q is not a directory", dir)
	}
	path := filepath.Join(dir, deviceRegistryFilename)
	info, err = os.Lstat(path)
	if errors.Is(err, os.ErrNotExist) {
		s.registryPath = path
		return nil
	}
	if err != nil {
		return fmt.Errorf("open device registry: %w", err)
	}
	if !info.Mode().IsRegular() {
		return fmt.Errorf("device registry %q must be a regular file", path)
	}
	data, err := os.ReadFile(path)
	if err != nil {
		return fmt.Errorf("read device registry: %w", err)
	}
	if !utf8.Valid(data) {
		return fmt.Errorf("decode device registry %q: invalid UTF-8", path)
	}
	var records []map[string]json.RawMessage
	if err := json.Unmarshal(data, &records); err != nil {
		return fmt.Errorf("decode device registry %q: %w", path, err)
	}
	if records == nil {
		return fmt.Errorf("decode device registry %q: expected a device array", path)
	}
	if !validRegistryUnicodeEscapes(data) {
		return fmt.Errorf("decode device registry %q: unpaired UTF-16 surrogate", path)
	}
	if err := validateUniqueJSONKeys(data); err != nil {
		return fmt.Errorf("decode device registry %q: %w", path, err)
	}
	for index, fields := range records {
		var record savedDevice
		if err := record.decodeFields(fields); err != nil {
			return fmt.Errorf("decode device registry %q: invalid device at entry %d: %w", path, index+1, err)
		}
		id := deviceID{role: record.Role, installationID: record.InstallationID}
		if _, exists := s.devices[id]; exists {
			return fmt.Errorf("decode device registry %q: duplicate device at entry %d", path, index+1)
		}
		s.devices[id] = &registeredDevice{
			name: record.Name, accountID: record.AccountID, lastSeen: record.LastSeen, resumeKey: record.ResumeKey,
		}
		s.offlineDevices = append(s.offlineDevices, id)
	}
	s.registryPath = path
	return nil
}

// JSON syntax has already been validated. Reject surrogate escapes that encoding/json would replace.
func validRegistryUnicodeEscapes(data []byte) bool {
	const escapeLength = 6 // \u followed by four hexadecimal digits
	for i := 0; i < len(data); i++ {
		if data[i] != '\\' {
			continue
		}
		i++
		if data[i] != 'u' {
			continue
		}
		code, _ := strconv.ParseUint(string(data[i+1:i+5]), 16, 16)
		i += 4
		if !utf16.IsSurrogate(rune(code)) {
			continue
		}
		next := data[i+1:]
		if code >= 0xdc00 || len(next) < escapeLength || !bytes.HasPrefix(next, []byte("\\u")) {
			return false
		}
		low, _ := strconv.ParseUint(string(next[2:escapeLength]), 16, 16)
		if low < 0xdc00 || low > 0xdfff {
			return false
		}
		i += escapeLength
	}
	return true
}

func (s *signaling) saveDeviceRegistryOnShutdown() error {
	s.mu.Lock()
	defer s.mu.Unlock()

	// Freeze signaling so disconnects cannot prune the final snapshot.
	s.stopping = true
	if s.registryPath == "" || len(s.devices) == 0 {
		return nil
	}
	stoppedAt := time.Now().UTC()
	for _, entry := range s.devices {
		if entry.peer != nil {
			entry.lastSeen = stoppedAt
		}
	}
	// A failed disconnect save can leave changes even when every device is offline.
	if err := s.writeDeviceRegistry(true); err != nil {
		return fmt.Errorf("save device registry %q on shutdown: %w", s.registryPath, err)
	}
	return nil
}

// The caller holds s.mu, so concurrent registrations cannot overwrite newer data.
func (s *signaling) writeDeviceRegistry(publish bool) error {
	return s.writeDeviceRegistryBeforePublish(publish, func() error { return nil })
}

// beforePublish can reject the prepared snapshot before it replaces the existing file.
func (s *signaling) writeDeviceRegistryBeforePublish(publish bool, beforePublish func() error) error {
	if s.registryPath == "" {
		return beforePublish()
	}
	if !publish {
		info, err := os.Lstat(s.registryPath)
		if err != nil && !errors.Is(err, os.ErrNotExist) {
			return err
		}
		if info != nil && !info.Mode().IsRegular() {
			return fmt.Errorf("device registry %q must be a regular file", s.registryPath)
		}
	}
	records := make([]savedDevice, 0, len(s.devices))
	// A restart makes the previously connected devices offline after the existing queue.
	for _, id := range s.offlineDevices {
		if entry := s.devices[id]; entry != nil && entry.peer == nil {
			records = append(records, entry.registryRecord(id))
		}
	}
	offlineCount := len(records)
	for id, entry := range s.devices {
		if entry.peer != nil {
			records = append(records, entry.registryRecord(id))
		}
	}
	slices.SortFunc(records[offlineCount:], func(left, right savedDevice) int {
		return cmp.Or(cmp.Compare(left.Role, right.Role), cmp.Compare(left.InstallationID, right.InstallationID))
	})
	dir, err := os.Open(filepath.Dir(s.registryPath))
	if err != nil {
		return err
	}
	defer dir.Close()

	file, err := os.CreateTemp(dir.Name(), ".devices-*")
	if err != nil {
		return err
	}
	defer os.Remove(file.Name())
	writeErr := json.NewEncoder(file).Encode(records)
	if writeErr == nil {
		writeErr = file.Sync()
	}
	closeErr := file.Close()
	if err := errors.Join(writeErr, closeErr); err != nil {
		return err
	}
	if !publish {
		return nil
	}
	if err := beforePublish(); err != nil {
		return err
	}
	if err := os.Rename(file.Name(), s.registryPath); err != nil {
		return err
	}
	// The file has been replaced. Keep memory consistent with the visible snapshot.
	if err := dir.Sync(); err != nil {
		log.Printf("sync device registry directory: %v", err)
	}
	return nil
}
