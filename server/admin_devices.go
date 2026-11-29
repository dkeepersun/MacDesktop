package main

import (
	"log"
	"slices"
	"sort"
	"time"

	"github.com/coder/websocket"
)

// deviceRemoved closes the connection of a device the admin removed in the admin console.
const deviceRemoved websocket.StatusCode = 4005

// registeredDeviceSnapshot is one entry of the signaling device registry for the admin console.
type registeredDeviceSnapshot struct {
	Role            deviceRole
	InstallationID  string
	Name            string
	AppVersion      string
	ProtocolVersion int
	Online          bool
	LastSeen        time.Time
	// ViaShareCode marks a controller admitted with a host's share code (DKS-488).
	ViaShareCode bool
}

func (s *signaling) registeredDevices() []registeredDeviceSnapshot {
	s.mu.Lock()
	defer s.mu.Unlock()
	devices := make([]registeredDeviceSnapshot, 0, len(s.devices))
	for id, entry := range s.devices {
		devices = append(devices, registeredDeviceSnapshot{
			Role: id.role, InstallationID: id.installationID, Name: entry.name, AppVersion: entry.appVersion,
			ProtocolVersion: entry.protocolVersion, Online: entry.peer != nil, LastSeen: entry.lastSeen,
			ViaShareCode: entry.viaShareCode(),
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

// dropDevice removes a device from the registry, revokes its credential with revoke, ends its
// sessions and closes its connection. It reports whether the device was registered and whether
// revoke found a credential. Both writes happen under the signaling lock, so the device cannot
// reconnect with its credential in between, and when either fails the device keeps its
// registration, sessions and connection, so the admin can retry.
func (s *signaling) dropDevice(id deviceID, revoke func() (bool, error)) (dropped, revoked bool, err error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	entry := s.devices[id]
	if entry == nil {
		revoked, err = revoke()
		return false, revoked, err
	}
	if entry.viaShareCode() {
		// It holds no credential, and it is never saved: there is nothing to revoke or write. 4008 makes
		// it forget the code instead of registering with it again.
		s.teardownDevice(id, entry, shareCodeEnded, shareRemovedByAdminReason)
		s.broadcastDevices(entry.accountID)
		s.notifyAdmin()
		return true, false, nil
	}
	// Commit removal of the registration and its resume key before ending its
	// live routes. Keep the entry available while notifying the other devices.
	delete(s.devices, id)
	if err := s.writeDeviceRegistry(true); err != nil {
		s.devices[id] = entry
		return false, false, err
	}
	revoked, err = revoke()
	s.devices[id] = entry
	if err != nil {
		// Keep the resume key on disk too, so the sessions still resume after a restart.
		if restoreErr := s.writeDeviceRegistry(true); restoreErr != nil {
			log.Printf("restore device registry after a failed credential revocation: %v", restoreErr)
		}
		return false, false, err
	}
	s.teardownDevice(id, entry, deviceRemoved, "device removed by the admin")
	if id.role == roleHost {
		// Its share code went with its credential.
		s.dropShareControllers(id.installationID, "", shareHostRemovedReason)
	}
	s.broadcastDevices(entry.accountID)
	s.notifyAdmin()
	return true, revoked, nil
}

// teardownDevice ends a removed device's sessions, tells its peers, forgets it and closes its
// connection with status and reason. The caller holds s.mu, has already revoked its credential and
// saved the registry without it, and broadcasts the device lists afterwards.
func (s *signaling) teardownDevice(id deviceID, entry *registeredDevice, status websocket.StatusCode, reason string) {
	ended := reasonHostDisconnected
	if id.role == roleController {
		ended = reasonControllerDisconnected
	}
	end := func(sessionID string) sessionEnded {
		return sessionEnded{envelope: envelope{Type: typeSessionEnded}, SessionID: sessionID, Reason: ended}
	}
	for _, current := range entry.sessions {
		s.endSession(current, id, end(current.id))
	}
	if p := entry.peer; p != nil && p.resume != nil {
		s.recordSessionEnd(id, p.resume.other(id), end(p.resume.SessionID))
	}
	for otherID, ended := range entry.endReports {
		if other := s.devices[otherID]; other != nil && other.accountID == entry.accountID {
			other.rememberRemovedPeerEnd(id, ended)
		}
	}
	delete(s.devices, id)
	for otherID, other := range s.devices {
		delete(other.endReports, id)
		if other.accountID != entry.accountID {
			continue // another account's resume claim never matched this device
		}
		if p := other.peer; p != nil && p.resume != nil && p.resume.other(otherID) == id {
			ended := end(p.resume.SessionID)
			other.rememberRemovedPeerEnd(id, ended)
			p.deliverSessionEnd(id, ended)
		}
	}
	s.offlineDevices = slices.DeleteFunc(s.offlineDevices, func(offline deviceID) bool { return offline == id })
	if p := entry.peer; p != nil {
		// The connection's own disconnect finds the device gone and leaves the registry alone.
		go p.conn.Close(status, reason)
	}
}

// dropShareControllers disconnects and forgets the controllers admitted with one of the host's share
// codes other than currentCodeID ("" for any), closing them with shareCodeEnded and reason so they
// show it and ask for a code again (DKS-488). They are never saved, so the registry stays as it is.
// The caller holds s.mu.
func (s *signaling) dropShareControllers(hostInstallationID, currentCodeID, reason string) {
	dropped := make(map[deviceID]*registeredDevice)
	for id, entry := range s.devices {
		if entry.sharedHost == hostInstallationID && entry.shareCodeID != currentCodeID {
			dropped[id] = entry
		}
	}
	for id, entry := range dropped {
		s.teardownDevice(id, entry, shareCodeEnded, reason)
	}
	if len(dropped) > 0 {
		s.notifyAdmin()
	}
}

// replaceShareCode gives a host a new share code and disconnects the controllers admitted with the old
// one. When the code cannot be created, the host is told its current one instead, marked failed.
// The caller holds s.mu.
func (s *signaling) replaceShareCode(p *peer) {
	if s.shareCodes == nil || p.credentialDigest == "" {
		log.Printf("ignored a share code request from host %s: share codes are not available", p.id.installationID)
		return
	}
	code, codeID, err := s.shareCodes.createShareCode(p.id.installationID, p.credentialDigest)
	if err != nil {
		log.Printf("create share code for host %s: %v", p.id.installationID, err)
		p.send(shareCodeState{
			envelope: envelope{Type: typeShareCodeState},
			CodeID:   s.shareCodes.shareCodeID(p.id.installationID, p.credentialDigest), Failed: true,
		})
		return
	}
	p.send(shareCode{envelope: envelope{Type: typeShareCode}, Code: code, CodeID: codeID})
	s.dropShareControllers(p.id.installationID, codeID, shareCodeReplacedReason)
}

// removeShareCode retires a host's share code as the host signs out, and disconnects the
// controllers admitted with it. The caller holds s.mu.
func (s *signaling) removeShareCode(p *peer) {
	if s.shareCodes == nil || p.credentialDigest == "" {
		return
	}
	if err := s.shareCodes.deleteShareCode(p.id.installationID, p.credentialDigest); err != nil {
		// The code stays in the file, but works again only if this host registers with the
		// credential it gave up by signing out.
		log.Printf("delete share code for host %s: %v", p.id.installationID, err)
	}
	s.dropShareControllers(p.id.installationID, "", shareHostSignedOutReason)
}

// reportShareCode tells a host that just registered which share code is current, and disconnects the
// controllers of a code that no longer works with its credential: it signed in again. Only hosts
// that said they offer share codes are told. The caller holds s.mu.
func (s *signaling) reportShareCode(p *peer) {
	if s.shareCodes == nil || p.credentialDigest == "" {
		return
	}
	codeID := s.shareCodes.shareCodeID(p.id.installationID, p.credentialDigest)
	s.dropShareControllers(p.id.installationID, codeID, shareHostSignedInReason)
	if p.supportsShareCodes {
		p.send(shareCodeState{envelope: envelope{Type: typeShareCodeState}, CodeID: codeID})
	}
}

// dropAccount removes every device of a deleted user like dropDevice, with revoke deleting the
// account and its credentials. When saving the registry or revoke fails, nothing changes.
func (s *signaling) dropAccount(accountID string, revoke func() error) error {
	if accountID == "" {
		return errUnknownAccount // devices registered with the access key before D-10 belong to no account
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	removed := make(map[deviceID]*registeredDevice)
	for id, entry := range s.devices {
		if entry.accountID == accountID {
			removed[id] = entry
		}
	}
	restore := func() {
		for id, entry := range removed {
			s.devices[id] = entry
		}
	}
	for id := range removed {
		delete(s.devices, id)
	}
	if len(removed) > 0 {
		if err := s.writeDeviceRegistry(true); err != nil {
			restore()
			return err
		}
	}
	if err := revoke(); err != nil {
		restore()
		if len(removed) > 0 {
			if restoreErr := s.writeDeviceRegistry(true); restoreErr != nil {
				log.Printf("restore device registry after a failed account deletion: %v", restoreErr)
			}
		}
		return err
	}
	// Tear the devices down one at a time with all of them still known, as dropDevice does. The
	// controllers that borrowed one of its hosts with a share code belong to the account too.
	restore()
	for id, entry := range removed {
		if entry.viaShareCode() {
			s.teardownDevice(id, entry, shareCodeEnded, shareUserDeletedReason)
		} else {
			s.teardownDevice(id, entry, deviceRemoved, "device removed by the admin")
		}
	}
	s.broadcastDevices(accountID)
	s.notifyAdmin()
	return nil
}

// Removing the sender must not drop the notice when the recipient replaces its socket.
func (entry *registeredDevice) rememberRemovedPeerEnd(sender deviceID, ended sessionEnded) {
	if entry.removedPeerEnds == nil {
		entry.removedPeerEnds = make(map[deviceID]sessionEnded)
	}
	entry.removedPeerEnds[sender] = ended
}

// signOutControllers ends the sessions of an account's controllers after their credentials were
// revoked (a password change or reset), online or not, and closes their connections with
// invalidDeviceCredential so the apps return to the sign-in screen. Hosts stay connected.
func (s *signaling) signOutControllers(accountID string) {
	if accountID == "" {
		return
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	end := func(sessionID string) sessionEnded {
		return sessionEnded{envelope: envelope{Type: typeSessionEnded}, SessionID: sessionID, Reason: reasonControllerDisconnected}
	}
	for id, entry := range s.devices {
		// A share-code controller holds no credential of the account: the host's code still works.
		if id.role != roleController || entry.accountID != accountID || entry.viaShareCode() {
			continue
		}
		// A session kept for signaling recovery is still a live P2P connection.
		for _, current := range entry.sessions {
			s.endSession(current, id, end(current.id))
		}
		for otherID, other := range s.devices {
			if p := other.peer; p != nil && p.resume != nil && p.resume.other(otherID) == id {
				s.recordSessionEnd(id, otherID, end(p.resume.SessionID))
			}
		}
		if p := entry.peer; p != nil {
			if p.resume != nil {
				s.recordSessionEnd(id, p.resume.other(id), end(p.resume.SessionID))
				p.resume = nil
			}
			// Ignore what it sends until the close completes.
			p.signedOut = true
			go p.conn.Close(invalidDeviceCredential, "device credential revoked")
		}
	}
	s.notifyAdmin()
}
