package main

import (
	"cmp"
	"encoding/json"
	"errors"
	"fmt"
	"log"
	"os"
	"path/filepath"
	"slices"
	"time"
)

const deviceRegistryFilename = "devices.json"

type savedDevice struct {
	Role           deviceRole `json:"role"`
	InstallationID string     `json:"installationId"`
	Name           string     `json:"name"`
	LastSeen       time.Time  `json:"lastSeen"`
}

func (d *registeredDevice) savedWithID(id deviceID) savedDevice {
	return savedDevice{Role: id.role, InstallationID: id.installationID, Name: d.name, LastSeen: d.lastSeen}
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
	var records []savedDevice
	if err := json.Unmarshal(data, &records); err != nil {
		return fmt.Errorf("decode device registry %q: %w", path, err)
	}
	if records == nil {
		return fmt.Errorf("decode device registry %q: expected a device array", path)
	}
	for index, record := range records {
		id := deviceID{role: record.Role, installationID: record.InstallationID}
		if (id.role != roleHost && id.role != roleController) ||
			!validDeviceIdentity(record.Name, id.installationID) || record.LastSeen.IsZero() {
			return fmt.Errorf("decode device registry %q: invalid device at entry %d", path, index+1)
		}
		if _, exists := s.devices[id]; exists {
			return fmt.Errorf("decode device registry %q: duplicate device at entry %d", path, index+1)
		}
		s.devices[id] = &registeredDevice{name: record.Name, lastSeen: record.LastSeen}
		s.offlineDevices = append(s.offlineDevices, id)
	}
	s.registryPath = path
	return nil
}

// The caller holds s.mu, so concurrent registrations cannot overwrite newer data.
func (s *signaling) saveDeviceRegistry() error {
	if s.registryPath == "" {
		return nil
	}
	records := make([]savedDevice, 0, len(s.devices))
	// A restart makes the previously connected devices offline after the existing queue.
	for _, id := range s.offlineDevices {
		if entry := s.devices[id]; entry.peer == nil {
			records = append(records, entry.savedWithID(id))
		}
	}
	offlineCount := len(records)
	for id, entry := range s.devices {
		if entry.peer != nil {
			records = append(records, entry.savedWithID(id))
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
	if err := os.Rename(file.Name(), s.registryPath); err != nil {
		return err
	}
	// The file has been replaced. Keep memory consistent with the visible snapshot.
	if err := dir.Sync(); err != nil {
		log.Printf("sync device registry directory: %v", err)
	}
	return nil
}
