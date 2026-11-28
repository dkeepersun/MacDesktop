package main

import (
	"log"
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
func (s *signaling) dropDevice(id deviceID) bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	entry := s.devices[id]
	if entry == nil {
		return false
	}
	reason := reasonHostDisconnected
	if id.role == roleController {
		reason = reasonControllerDisconnected
	}
	for _, current := range entry.sessions {
		s.endSession(current, id, sessionEnded{envelope: envelope{Type: typeSessionEnded}, SessionID: current.id, Reason: reason})
	}
	for otherID, ended := range entry.endReports {
		if other := s.devices[otherID]; other != nil && other.peer == nil {
			// The sender is about to leave the registry, so retain its report on the recipient.
			if other.removedPeerEnds == nil {
				other.removedPeerEnds = make(map[deviceID]sessionEnded)
			}
			other.removedPeerEnds[id] = ended
		}
	}
	delete(s.devices, id)
	for otherID, other := range s.devices {
		delete(other.endReports, id)
		if p := other.peer; p != nil && p.resume != nil && p.resume.other(otherID) == id {
			p.deliverSessionEnd(id, sessionEnded{
				envelope: envelope{Type: typeSessionEnded}, SessionID: p.resume.SessionID, Reason: reason,
			})
		}
	}
	s.offlineDevices = slices.DeleteFunc(s.offlineDevices, func(offline deviceID) bool { return offline == id })
	if p := entry.peer; p != nil {
		// The connection's own disconnect finds the device gone and leaves the registry alone.
		go p.conn.Close(deviceRemoved, "device removed by the owner")
	}
	if err := s.writeDeviceRegistry(true); err != nil {
		log.Printf("save device registry after removing a device: %v", err)
	}
	s.broadcastDevices()
	s.notifyAdmin()
	return true
}
