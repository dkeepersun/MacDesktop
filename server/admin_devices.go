package main

import (
	"slices"
	"sort"
	"time"

	"github.com/coder/websocket"
)

// deviceRemoved closes the connection of a device the owner removed in the admin console.
const deviceRemoved websocket.StatusCode = 4005

// registeredDeviceSnapshot is one entry of the signaling device registry for the admin console.
type registeredDeviceSnapshot struct {
	Role           deviceRole
	InstallationID string
	Name           string
	Online         bool
	LastSeen       time.Time
}

func (s *signaling) registeredDevices() []registeredDeviceSnapshot {
	s.mu.Lock()
	defer s.mu.Unlock()
	devices := make([]registeredDeviceSnapshot, 0, len(s.devices))
	for id, entry := range s.devices {
		devices = append(devices, registeredDeviceSnapshot{
			Role: id.role, InstallationID: id.installationID, Name: entry.name,
			Online: entry.peer != nil, LastSeen: entry.lastSeen,
		})
	}
	sort.Slice(devices, func(i, j int) bool {
		if devices[i].Role != devices[j].Role {
			return devices[i].Role < devices[j].Role
		}
		return devices[i].InstallationID < devices[j].InstallationID
	})
	return devices
}

// dropDevice removes a device from the registry, ends its sessions and closes its connection.
// It reports whether the device was registered.
func (s *signaling) dropDevice(id deviceID, credentialRevoked bool) (bool, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	entry := s.devices[id]
	if entry == nil {
		// A previous attempt may have closed a revoked device while storage was down.
		return false, s.writeDeviceRegistry(true)
	}
	// Commit removal of the registration and its resume key before ending its
	// live routes. Keep the entry available while notifying the other devices.
	delete(s.devices, id)
	err := s.writeDeviceRegistry(true)
	s.devices[id] = entry
	if err != nil && !credentialRevoked {
		return false, err
	}
	reason := reasonHostDisconnected
	if id.role == roleController {
		reason = reasonControllerDisconnected
	}
	end := func(sessionID string) sessionEnded {
		return sessionEnded{envelope: envelope{Type: typeSessionEnded}, SessionID: sessionID, Reason: reason}
	}
	for _, current := range entry.sessions {
		s.endSession(current, id, end(current.id))
	}
	if p := entry.peer; p != nil && p.resume != nil {
		s.recordSessionEnd(id, p.resume.other(id), end(p.resume.SessionID))
	}
	for otherID, ended := range entry.endReports {
		if other := s.devices[otherID]; other != nil {
			other.rememberRemovedPeerEnd(id, ended)
		}
	}
	delete(s.devices, id)
	for otherID, other := range s.devices {
		delete(other.endReports, id)
		if p := other.peer; p != nil && p.resume != nil && p.resume.other(otherID) == id {
			ended := end(p.resume.SessionID)
			other.rememberRemovedPeerEnd(id, ended)
			p.deliverSessionEnd(id, ended)
		}
	}
	s.offlineDevices = slices.DeleteFunc(s.offlineDevices, func(offline deviceID) bool { return offline == id })
	if p := entry.peer; p != nil {
		// The connection's own disconnect finds the device gone and leaves the registry alone.
		go p.conn.Close(deviceRemoved, "device removed by the owner")
	}
	s.broadcastDevices()
	s.notifyAdmin()
	return true, err
}

// Removing the sender must not drop the notice when the recipient replaces its socket.
func (entry *registeredDevice) rememberRemovedPeerEnd(sender deviceID, ended sessionEnded) {
	if entry.removedPeerEnds == nil {
		entry.removedPeerEnds = make(map[deviceID]sessionEnded)
	}
	entry.removedPeerEnds[sender] = ended
}
