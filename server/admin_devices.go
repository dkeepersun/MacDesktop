package main

import (
	"errors"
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
	OSVersion       string
	Source          sourceEndpoint
	// What an online host last reported (DKS-276), labeled for the console.
	HostStatus     []consoleHostStatus
	LastDisconnect *consoleDisconnect
}

// consoleDisconnect is a device's last disconnect as the console shows it.
type consoleDisconnect struct {
	Text string
	At   time.Time
}

// deviceName is the name a registered device registered with, or "".
func (s *signaling) deviceName(id deviceID) string {
	s.mu.Lock()
	defer s.mu.Unlock()
	if entry := s.devices[id]; entry != nil {
		return entry.name
	}
	return ""
}

func (s *signaling) registeredDevices() []registeredDeviceSnapshot {
	s.mu.Lock()
	defer s.mu.Unlock()
	devices := make([]registeredDeviceSnapshot, 0, len(s.devices))
	for id, entry := range s.devices {
		snapshot := registeredDeviceSnapshot{
			Role: id.role, InstallationID: id.installationID, Name: entry.name, AppVersion: entry.appVersion,
			ProtocolVersion: entry.protocolVersion, Online: entry.peer != nil, LastSeen: entry.lastSeen,
			OSVersion: entry.osVersion, Source: entry.source,
		}
		if snapshot.Online && entry.reportsState {
			var inUseBy string
			if controller := s.sessionController(entry); controller != nil {
				inUseBy = controller.Name
			}
			snapshot.HostStatus = hostStatusShown(entry.status, inUseBy)
		}
		if last := entry.lastDisconnect; last != nil {
			snapshot.LastDisconnect = &consoleDisconnect{Text: endReasonText(last.reason), At: last.at}
		}
		devices = append(devices, snapshot)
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
	hadShareCode := id.role == roleHost && s.hostShareCode(id.installationID)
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
	if id.role == roleHost {
		// Its share code went with its credential.
		if hadShareCode {
			s.recordShareCodeRevoked(id, entry, shareHostRemovedReason)
		}
		s.revokeShareGrants(id.installationID, "", shareHostRemovedReason)
	}
	if entry.peer != nil {
		s.recordDevice(eventDeviceOffline, id, entry, entry.peer.source.IP, resultOK, offlineRemoved)
	}
	s.teardownDevice(id, entry, deviceRemoved, "device removed by the admin")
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
	// The console lists a removed device nowhere, its ended sessions included.
	s.recentSessions = slices.DeleteFunc(s.recentSessions, func(ended endedSession) bool {
		return ended.host == id || ended.controller == id
	})
	if p := entry.peer; p != nil {
		// The connection's own disconnect finds the device gone and leaves the registry alone.
		p.closeAfterQueued(status, reason)
	}
}

// revokeShareGrants takes the host away from the controllers whose share code grant is not for
// currentCodeID ("" for any): their sessions with it end, and each is told why with
// shareCodeRevoked and gets its new device list (DKS-508). The controllers stay connected. Any other
// session of the host whose controller no longer sees it ends too, however it lost the grant
// (DKS-520). The caller holds s.mu.
func (s *signaling) revokeShareGrants(hostInstallationID, currentCodeID, reason string) {
	for id, entry := range s.devices {
		codeID, ok := entry.sharedHosts[hostInstallationID]
		if !ok || codeID == currentCodeID {
			continue
		}
		s.endSharedSessions(id, entry, hostInstallationID)
		delete(entry.sharedHosts, hostInstallationID)
		if p := entry.peer; p != nil {
			p.send(shareCodeRevoked{
				envelope: envelope{Type: typeShareCodeRevoked}, HostInstallationID: hostInstallationID, Reason: reason,
			})
			s.sendDeviceList(id, entry)
		}
	}
	if host := s.devices[deviceID{role: roleHost, installationID: hostInstallationID}]; host != nil {
		s.endDisallowedSessions(host)
	}
	s.notifyAdmin()
}

// sessionAllowed reports whether a session's two ends may still be in it: devices of one account, or a
// host and a controller of another account that sees it on its current connection
// (controllerSeesHost). Every session in the routing keeps to this (DKS-520). The caller holds s.mu.
func (s *signaling) sessionAllowed(current *session) bool {
	return s.mayShareSession(current.host, current.controller)
}

// endDisallowedSession ends a session that sessionAllowed refuses and tells both ends directly: the
// recorded end that endSession keeps for recovery would be dropped, since the two may no longer share
// a session. The caller holds s.mu.
func (s *signaling) endDisallowedSession(current *session) {
	s.rememberEndedSession(current, reasonControllerDisconnected)
	s.removeSession(current)
	if host := s.devices[current.host]; host != nil {
		host.lastSession = nil
		if p := host.peer; p != nil {
			p.deliverSessionEnd(current.controller, sessionEnded{
				envelope: envelope{Type: typeSessionEnded}, SessionID: current.id, Reason: reasonControllerDisconnected,
			})
		}
	}
	if controller := s.devices[current.controller]; controller != nil && controller.peer != nil {
		controller.peer.deliverSessionEnd(current.host, sessionEnded{
			envelope: envelope{Type: typeSessionEnded}, SessionID: current.id, Reason: reasonHostDisconnected,
		})
	}
	s.notifyAdmin()
}

// endDisallowedSessions ends the host's sessions that sessionAllowed refuses. The caller holds s.mu.
func (s *signaling) endDisallowedSessions(host *registeredDevice) {
	for _, current := range host.sessions {
		if !s.sessionAllowed(current) {
			s.endDisallowedSession(current)
		}
	}
}

// endSharedSessions ends a controller's sessions with the hosts of other accounts, or only with
// hostInstallationID when it is not "": the host is told the controller left, the controller that the
// host did. Call it while the grant still stands, so the ends are recorded. The caller holds s.mu.
func (s *signaling) endSharedSessions(id deviceID, entry *registeredDevice, hostInstallationID string) {
	for _, current := range entry.sessions {
		host := s.devices[current.host]
		if host == nil || host.accountID == entry.accountID ||
			(hostInstallationID != "" && current.host.installationID != hostInstallationID) {
			continue
		}
		s.endSession(current, id, sessionEnded{
			envelope: envelope{Type: typeSessionEnded}, SessionID: current.id, Reason: reasonControllerDisconnected,
		})
		if p := entry.peer; p != nil {
			p.deliverSessionEnd(current.host, sessionEnded{
				envelope: envelope{Type: typeSessionEnded}, SessionID: current.id, Reason: reasonHostDisconnected,
			})
		}
	}
}

// useShareCode grants a signed-in controller the host of a share code (DKS-508): the host appears in
// its device list, marked shared, and it may start sessions with it. Wrong codes count against the
// account and the address like failed sign-ins. The answer is shareCodeAccepted, or shareCodeRejected
// with the prompt, marked temporary when the code itself may still work, so the controller keeps it
// (DKS-520); the connection stays either way. The caller holds s.mu.
func (s *signaling) useShareCode(p *peer, entry *registeredDevice, code string) {
	var admitted shareAdmission
	reject := func(reason string, temporary bool) {
		var host *shareAdmission
		if admitted.HostInstallationID != "" {
			host = &admitted
		}
		s.recordShareCodeUse(p, entry, host, resultRejected, reason)
		p.send(shareCodeRejected{
			envelope: envelope{Type: typeShareCodeRejected}, Code: code, Reason: reason, Temporary: temporary,
		})
	}
	if s.shareCodes == nil {
		reject(shareCodeRejectedReason, false)
		return
	}
	admitted, err := s.shareCodes.admitShareCode(code, p.address, "account:"+p.accountID+"|"+p.address)
	switch {
	case errors.Is(err, errTooManyShareCodeAttempts):
		reject(shareCodeAttemptsReason, true)
		return
	case err != nil:
		reject(shareCodeRejectedReason, false)
		return
	}
	if admitted.AccountID != entry.accountID && !entry.sharesHost(admitted.HostInstallationID) {
		borrowers := 0
		for _, other := range s.devices {
			if other.peer != nil && other.sharesHost(admitted.HostInstallationID) {
				borrowers++
			}
		}
		if borrowers >= maxShareControllersPerHost {
			reject(shareHostFullReason, true)
			return
		}
	}
	if admitted.AccountID != entry.accountID {
		if entry.sharedHosts == nil {
			entry.sharedHosts = make(map[string]string)
		}
		entry.sharedHosts[admitted.HostInstallationID] = admitted.CodeID
	}
	// A code for a host of its own account grants nothing new; the answer still names the host.
	reason := ""
	if admitted.AccountID == entry.accountID {
		reason = shareCodeOwnAccount
	}
	s.recordShareCodeUse(p, entry, &admitted, resultOK, reason)
	p.send(shareCodeAccepted{
		envelope: envelope{Type: typeShareCodeAccepted}, Code: code, HostInstallationID: admitted.HostInstallationID,
	})
	if timeouts := s.replayHostTimeouts(p, admitted.HostInstallationID, nil); len(timeouts) != 0 {
		p.send(timeouts)
	}
	s.sendDeviceList(p.id, entry)
	s.sendThumbnails(entry, admitted.HostInstallationID)
}

// removeSharedHost gives up a controller's grant for a shared host, at the user's request. The caller
// holds s.mu.
func (s *signaling) removeSharedHost(id deviceID, entry *registeredDevice, hostInstallationID string) {
	if !entry.sharesHost(hostInstallationID) {
		return
	}
	s.endSharedSessions(id, entry, hostInstallationID)
	delete(entry.sharedHosts, hostInstallationID)
	s.sendDeviceList(id, entry)
	s.notifyAdmin()
}

// replaceShareCode gives a host a new share code and takes it away from the controllers admitted with
// the old one (revokeShareGrants); they stay connected. When the code cannot be created, the host is
// told its current one instead, marked failed. The caller holds s.mu.
func (s *signaling) replaceShareCode(p *peer) {
	if s.shareCodes == nil || p.credentialDigest == "" {
		log.Printf("ignored a share code request from host %s: share codes are not available", p.id.installationID)
		return
	}
	kind := eventShareCodeCreated
	if s.shareCodes.shareCodeID(p.id.installationID, p.credentialDigest) != "" {
		kind = eventShareCodeReplaced
	}
	code, codeID, err := s.shareCodes.createShareCode(p.id.installationID, p.credentialDigest)
	if err != nil {
		s.events.record(s.shareEvent(kind, p, resultFailed, shareCodeNotSaved))
		log.Printf("create share code for host %s: %v", p.id.installationID, err)
		p.send(shareCodeState{
			envelope: envelope{Type: typeShareCodeState},
			CodeID:   s.shareCodes.shareCodeID(p.id.installationID, p.credentialDigest), Failed: true,
		})
		return
	}
	s.events.record(s.shareEvent(kind, p, resultOK, ""))
	p.send(shareCode{envelope: envelope{Type: typeShareCode}, Code: code, CodeID: codeID})
	s.revokeShareGrants(p.id.installationID, codeID, shareCodeReplacedReason)
}

// deleteShareCode deletes a host's share code as the host signs out (the deleteShareCode message), and
// takes the host away from the controllers admitted with it (revokeShareGrants). The caller holds s.mu.
func (s *signaling) deleteShareCode(p *peer) {
	if s.shareCodes == nil || p.credentialDigest == "" {
		return
	}
	hadShareCode := s.shareCodes.shareCodeID(p.id.installationID, p.credentialDigest) != ""
	if err := s.shareCodes.deleteShareCode(p.id.installationID, p.credentialDigest); err != nil {
		// The code stays in the file, but works again only if this host registers with the
		// credential it gave up by signing out.
		log.Printf("delete share code for host %s: %v", p.id.installationID, err)
		s.events.record(s.shareEvent(eventShareCodeRevoked, p, resultFailed, shareCodeNotSaved))
	} else if hadShareCode {
		s.events.record(s.shareEvent(eventShareCodeRevoked, p, resultOK, shareHostSignedOutReason))
	}
	s.revokeShareGrants(p.id.installationID, "", shareHostSignedOutReason)
}

// reportShareCode tells a host that just registered which share code is current, and takes the host
// away from the controllers of a code that no longer works with its credential: it signed in again
// (revokeShareGrants). Every host with a credential is told (DKS-593). The caller holds s.mu.
func (s *signaling) reportShareCode(p *peer) {
	if s.shareCodes == nil || p.credentialDigest == "" {
		return
	}
	codeID := s.shareCodes.shareCodeID(p.id.installationID, p.credentialDigest)
	s.revokeShareGrants(p.id.installationID, codeID, shareHostSignedInReason)
	p.send(shareCodeState{envelope: envelope{Type: typeShareCodeState}, CodeID: codeID})
}

// dropAccount removes every device of a deleted user like dropDevice, with revoke deleting the
// account and its credentials. When saving the registry or revoke fails, nothing changes.
func (s *signaling) dropAccount(accountID string, revoke func() error) error {
	if accountID == "" {
		return errUnknownAccount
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
	withShareCodes := make(map[deviceID]bool)
	for id := range removed {
		withShareCodes[id] = id.role == roleHost && s.hostShareCode(id.installationID)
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
	// controllers of other accounts that borrow one of its hosts lose it first.
	restore()
	for id, entry := range removed {
		if id.role == roleHost {
			if withShareCodes[id] {
				s.recordShareCodeRevoked(id, entry, shareUserDeletedReason)
			}
			s.revokeShareGrants(id.installationID, "", shareUserDeletedReason)
		}
	}
	for id, entry := range removed {
		if entry.peer != nil {
			s.recordDevice(eventDeviceOffline, id, entry, entry.peer.source.IP, resultOK, offlineUserDeleted)
		}
		s.teardownDevice(id, entry, deviceRemoved, "device removed by the admin")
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
		// Only this account's controllers: one of another account that borrows a host of this one with
		// its share code signed in with its own account's credential, which still works.
		if id.role != roleController || entry.accountID != accountID {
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
