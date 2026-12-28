package main

import (
	"crypto/hmac"
	"crypto/sha256"
	"encoding/base64"
	"strings"
	"time"
)

// Bind IDs to the two durable registrations, so removing either device
// invalidates its old sessions even if it re-registers after a restart.
func (s *signaling) resumeIDTag(id string, host, controller deviceID) string {
	hostEntry, controllerEntry := s.devices[host], s.devices[controller]
	if hostEntry == nil || controllerEntry == nil || hostEntry.resumeKey == "" || controllerEntry.resumeKey == "" {
		return ""
	}
	mac := hmac.New(sha256.New, []byte(hostEntry.resumeKey))
	mac.Write([]byte(controllerEntry.resumeKey + ":" + id))
	return base64.RawURLEncoding.EncodeToString(mac.Sum(nil))
}

func (s *signaling) validResumeID(id string, first, second deviceID) bool {
	nonce, tag, ok := strings.Cut(id, ".")
	if !ok || nonce == "" || tag == "" {
		return false
	}
	host, controller := first, second
	if host.role != roleHost {
		host, controller = second, first
	}
	return hmac.Equal([]byte(tag), []byte(s.resumeIDTag(nonce, host, controller)))
}

func validEndReason(role deviceRole, reason disconnectReason) bool {
	switch reason {
	case reasonPeerEnded, reasonNetworkInterrupted, reasonRelayNotConfigured, reasonRelayUnreachable:
		return true
	case reasonSharedDisplayChanged, reasonHostDisconnected, reasonHostEndedSession, reasonHostUpdating,
		reasonNetworkPathChanged, reasonHostScreenRecordingMissing, reasonHostAccessibilityMissing,
		reasonHostPermissionsMissing:
		return role == roleHost
	default:
		return false
	}
}

func (resume *sessionResume) valid(role deviceRole) bool {
	if resume.SessionID == "" || resume.PeerInstallationID == "" {
		return resume.SessionID == "" && resume.PeerInstallationID == "" &&
			resume.EndReason == nil && resume.ElapsedSeconds == nil
	}
	if resume.EndReason != nil {
		return resume.ElapsedSeconds == nil && validEndReason(role, *resume.EndReason)
	}
	const maxElapsedSeconds = (1<<63 - 1) / int64(time.Second)
	return resume.ElapsedSeconds == nil || (0 <= *resume.ElapsedSeconds && *resume.ElapsedSeconds <= maxElapsedSeconds)
}

func (resume *sessionResume) other(id deviceID) deviceID {
	role := roleHost
	if id.role == roleHost {
		role = roleController
	}
	return deviceID{role: role, installationID: resume.PeerInstallationID}
}

func (p *peer) claims(sessionID string, other deviceID) bool {
	return p.resume != nil && p.resume.SessionID == sessionID && p.resume.other(p.id) == other
}

func (resume *sessionResume) startedAt(reportedAt time.Time) time.Time {
	if resume.ElapsedSeconds == nil {
		return time.Time{}
	}
	return reportedAt.Add(-time.Duration(*resume.ElapsedSeconds) * time.Second)
}

func interruptedSession(id string) sessionEnded {
	return sessionEnded{
		envelope: envelope{Type: typeSessionEnded}, SessionID: id, Reason: reasonNetworkInterrupted,
	}
}

// A fresh Go service can restore routing only when both registered devices
// independently identify the same session and each other.
func (s *signaling) reconcileSessionResume(p *peer) {
	if p.resume == nil {
		return
	}
	id := p.resume.SessionID
	otherID := p.resume.other(p.id)
	startedAt := p.resume.startedAt(s.devices[p.id].lastSeen)
	other := s.devices[otherID]
	if other == nil || other.peer == nil {
		return
	}
	p.resume = nil
	if !s.mayShareSession(otherID, p.id) {
		// Sessions only run within one account, or with a host a share code grants; any other claim
		// is never resumed.
		p.send(interruptedSession(id))
		return
	}
	hostID, controllerID := p.id, otherID
	if hostID.role != roleHost {
		hostID, controllerID = otherID, p.id
	}
	if !other.peer.claims(id, p.id) || len(s.devices[hostID].sessions) != 0 {
		// Keep the pair so a more specific reason can follow the interrupted claim.
		s.recordSessionEnd(otherID, p.id, interruptedSession(id))
		return
	}
	// Allow for the registration delay between the two reports and use the later estimate.
	if estimate := other.peer.resume.startedAt(other.lastSeen); estimate.After(startedAt) {
		startedAt = estimate
	}
	other.peer.resume = nil
	s.addSession(&session{
		id: id, host: hostID, controller: controllerID, startedAt: startedAt, shownStart: startedAt,
		resumable: true, inputReady: true,
	})
}

func (s *signaling) addSession(current *session) {
	s.devices[current.host].sessions[current.id] = current
	s.devices[current.controller].sessions[current.id] = current
}

func (s *signaling) removeSession(current *session) {
	current.cancelOfflineExpiry()
	host := s.devices[current.host]
	if host != nil {
		delete(host.sessions, current.id)
	}
	if controller := s.devices[current.controller]; controller != nil {
		delete(controller.sessions, current.id)
	}
	if host != nil && host.peer != nil && host.reportsState {
		// inUseBy comes from the session routing, so the account's cards drop it without waiting for
		// the host's next report (DKS-276).
		s.broadcastDevices(host.accountID)
	}
}

type offlineSessionExpiry struct {
	deadline time.Time
	timer    *time.Timer
}

func (current *session) cancelOfflineExpiry() {
	if expiry := current.offlineExpiry; expiry != nil {
		expiry.timer.Stop()
		current.offlineExpiry = nil
	}
}

func (s *signaling) scheduleOfflineSessionExpiry(current *session, disconnectedAt time.Time) {
	expiry := &offlineSessionExpiry{deadline: disconnectedAt.Add(s.offlineSessionTimeout)}
	current.offlineExpiry = expiry
	expiry.timer = time.AfterFunc(time.Until(expiry.deadline), func() {
		s.mu.Lock()
		defer s.mu.Unlock()
		if !s.stopping && current.offlineExpiry == expiry {
			s.expireOfflineSession(current)
		}
	})
}

func (s *signaling) expireOfflineSession(current *session) {
	s.rememberEndedSession(current, reasonNetworkInterrupted, current.offlineExpiry.deadline)
	s.removeSession(current)
	// Either endpoint could return first with an active claim for this session.
	ended := interruptedSession(current.id)
	s.recordSessionEnd(current.host, current.controller, ended)
	s.recordSessionEnd(current.controller, current.host, ended)
	s.notifyAdmin()
}

func (s *signaling) confirmInputReady(current *session) {
	if !current.inputReady {
		current.inputReady = true
		current.inputCheck = nil
		s.clearPreviousEnds(current)
	}
}

func (s *signaling) receiveInputReadiness(current *session, sender deviceID, open *bool) {
	answeringCheck := current.inputCheck != nil && *current.inputCheck == sender
	if open != nil && !*open {
		if answeringCheck {
			s.endSession(current, current.other(sender), interruptedSession(current.id))
			s.notifyAdmin()
		}
		return
	}
	if sender.role == roleController || answeringCheck {
		s.confirmInputReady(current)
	}
}

func (s *signaling) keepSessionAfterDisconnect(current *session, disconnected deviceID, disconnectedAt time.Time) bool {
	if !current.inputReady && !current.answered {
		return false
	}
	other := current.other(disconnected)
	counterpart := s.devices[other].peer
	if counterpart == nil {
		s.scheduleOfflineSessionExpiry(current, disconnectedAt)
	} else if !current.inputReady {
		// The channel can open before confirmation reaches Go. Let the surviving
		// socket report its state or disconnect through the normal heartbeat.
		current.inputCheck = &other
		counterpart.send(inputChannelProbe{envelope: envelope{Type: typeInputChannelProbe}, SessionID: current.id})
	}
	return true
}

// Keep provisional ends while retrying. The original reason can still stop
// the retry until the replacement input channel opens.
func (s *signaling) clearPreviousEnds(current *session) {
	host, controller := s.devices[current.host], s.devices[current.controller]
	if !current.resumable || current.inputReady || !host.endReports[current.controller].Reason.interrupted() {
		delete(host.endReports, current.controller)
	}
	if !current.resumable || current.inputReady || !controller.endReports[current.host].Reason.interrupted() {
		delete(controller.endReports, current.host)
	}
	delete(host.removedPeerEnds, current.controller)
	delete(controller.removedPeerEnds, current.host)
}

func (s *signaling) relay(current *session, sender deviceID, message any) {
	if !s.sessionAllowed(current) {
		s.endDisallowedSession(current)
		return
	}
	if counterpart := s.devices[current.other(sender)].peer; counterpart != nil {
		counterpart.send(message)
	}
}

func (s *signaling) endSession(current *session, sender deviceID, message sessionEnded) {
	now := time.Now()
	s.rememberEndedSession(current, message.Reason, now)
	s.removeSession(current)
	// The reasons the apps reconnect after; the host menu keeps counting for the same ones (DKS-276).
	if host := s.devices[current.host]; host != nil {
		host.lastSession = nil
		if message.Reason.interrupted() || message.Reason == reasonNetworkPathChanged ||
			message.Reason == reasonControllerDisconnected {
			host.lastSession = &interruptedSessionStart{
				controller: current.controller, shownStart: current.shownStart, endedAt: now,
			}
		}
	}
	other := current.other(sender)
	if current.resumable {
		previous := s.devices[sender].endReports[other]
		// An unopened retry may fail before the original explicit reason arrives.
		if current.inputReady || !message.Reason.interrupted() || !previous.Reason.interrupted() {
			s.recordSessionEnd(sender, other, message)
			return
		}
	}
	if counterpart := s.devices[other].peer; counterpart != nil {
		counterpart.deliverSessionEnd(sender, message)
	}
}

// Keep the latest end for the pair until they start a new session. Either
// endpoint may reconnect with no active claim after its input channel closes.
func (s *signaling) recordSessionEnd(sender, other deviceID, message sessionEnded) {
	entry := s.devices[sender]
	if counterpart := s.devices[other]; counterpart != nil && !s.mayShareSession(sender, other) {
		// Sessions only run within one account, or with a host a share code grants; a report naming
		// any other device is ignored.
		return
	}
	if entry.endReports == nil {
		entry.endReports = make(map[deviceID]sessionEnded)
	}
	entry.endReports[other] = message
	if counterpart := s.devices[other]; counterpart != nil && counterpart.peer != nil {
		counterpart.peer.deliverSessionEnd(sender, message)
	}
}

func (s *signaling) recordLateEnd(sender deviceID, message sessionEnded) {
	// A fresh service records an uncorroborated claim in the name of the peer
	// that registered without one, so that peer's explicit reason replaces it.
	for otherID, previous := range s.devices[sender].endReports {
		if previous.SessionID == message.SessionID && previous.Reason.interrupted() {
			s.recordSessionEnd(sender, otherID, message)
			return
		}
	}
	for otherID, other := range s.devices {
		previous, ok := other.endReports[sender]
		if !ok || previous.SessionID != message.SessionID || !previous.Reason.interrupted() {
			continue
		}
		// The interrupted route was removed, but the peer pair still identifies this end.
		delete(other.endReports, sender)
		s.recordSessionEnd(sender, otherID, message)
		return
	}
}

func (p *peer) deliverSessionEnd(sender deviceID, message sessionEnded) {
	p.send(p.prepareSessionEnd(sender, message))
}

func (p *peer) prepareSessionEnd(sender deviceID, message sessionEnded) sessionEnded {
	if p.claims(message.SessionID, sender) {
		p.resume = nil
	}
	if message.Reason == reasonNetworkPathChanged && !p.supportsResume {
		message.Reason = reasonNetworkInterrupted
	}
	return message
}
