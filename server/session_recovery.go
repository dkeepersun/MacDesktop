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
	case reasonPeerEnded, reasonNetworkInterrupted:
		return true
	case reasonSharedDisplayChanged, reasonHostDisconnected, reasonHostEndedSession, reasonNetworkPathChanged,
		reasonHostScreenRecordingMissing, reasonHostAccessibilityMissing, reasonHostPermissionsMissing:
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
		id: id, host: hostID, controller: controllerID, startedAt: startedAt,
		resumable: true, inputReady: true,
	})
}

func (s *signaling) addSession(current *session) {
	s.devices[current.host].sessions[current.id] = current
	s.devices[current.controller].sessions[current.id] = current
}

func (s *signaling) removeSession(current *session) {
	current.cancelInputCheck()
	delete(s.devices[current.host].sessions, current.id)
	delete(s.devices[current.controller].sessions, current.id)
}

type inputReadinessCheck struct {
	recipient deviceID
	timer     *time.Timer
}

func (current *session) cancelInputCheck() {
	if check := current.inputCheck; check != nil {
		check.timer.Stop()
		current.inputCheck = nil
	}
}

func (s *signaling) confirmInputReady(current *session) {
	if !current.inputReady {
		current.inputReady = true
		current.cancelInputCheck()
		s.clearPreviousEnds(current)
	}
}

func (s *signaling) receiveInputReadiness(current *session, sender deviceID, open *bool) {
	answeringCheck := current.inputCheck != nil && current.inputCheck.recipient == sender
	if open != nil && !*open {
		if answeringCheck {
			s.endUnconfirmedSession(current, sender)
		}
		return
	}
	if sender.role == roleController || answeringCheck {
		s.confirmInputReady(current)
	}
}

func (s *signaling) checkInputAfterDisconnect(current *session, disconnected deviceID) bool {
	if current.inputReady {
		return true
	}
	if !current.answered {
		return false
	}
	other := current.other(disconnected)
	counterpart := s.devices[other].peer
	if counterpart == nil {
		// Returning peers can reestablish routing with matching open-channel claims.
		s.removeSession(current)
		return true
	}
	// The local input channel can open before its confirmation reaches Go.
	// Ask the surviving socket before retiring the route, with a bounded wait.
	const inputCheckTimeout = time.Second
	check := &inputReadinessCheck{recipient: other}
	check.timer = time.AfterFunc(inputCheckTimeout, func() {
		s.mu.Lock()
		defer s.mu.Unlock()
		if !s.stopping && current.inputCheck == check {
			s.endUnconfirmedSession(current, other)
		}
	})
	current.inputCheck = check
	counterpart.send(inputChannelProbe{envelope: envelope{Type: typeInputChannelProbe}, SessionID: current.id})
	return true
}

func (s *signaling) endUnconfirmedSession(current *session, reporting deviceID) {
	s.endSession(current, current.other(reporting), interruptedSession(current.id))
	s.notifyAdmin()
}

// Keep provisional ends while retrying. The original reason can still stop
// the retry until the replacement input channel opens.
func (s *signaling) clearPreviousEnds(current *session) {
	host, controller := s.devices[current.host], s.devices[current.controller]
	if !current.resumable || current.inputReady || host.endReports[current.controller].Reason != reasonNetworkInterrupted {
		delete(host.endReports, current.controller)
	}
	if !current.resumable || current.inputReady || controller.endReports[current.host].Reason != reasonNetworkInterrupted {
		delete(controller.endReports, current.host)
	}
	delete(host.removedPeerEnds, current.controller)
	delete(controller.removedPeerEnds, current.host)
}

func (s *signaling) relay(current *session, sender deviceID, message any) {
	if counterpart := s.devices[current.other(sender)].peer; counterpart != nil {
		counterpart.send(message)
	}
}

func (s *signaling) endSession(current *session, sender deviceID, message sessionEnded) {
	s.removeSession(current)
	other := current.other(sender)
	if current.resumable {
		s.recordSessionEnd(sender, other, message)
	} else if counterpart := s.devices[other].peer; counterpart != nil {
		counterpart.deliverSessionEnd(sender, message)
	}
}

// Keep the latest end for the pair until they start a new session. Either
// endpoint may reconnect with no active claim after its input channel closes.
func (s *signaling) recordSessionEnd(sender, other deviceID, message sessionEnded) {
	entry := s.devices[sender]
	if entry.endReports == nil {
		entry.endReports = make(map[deviceID]sessionEnded)
	}
	entry.endReports[other] = message
	if counterpart := s.devices[other]; counterpart != nil && counterpart.peer != nil {
		counterpart.peer.deliverSessionEnd(sender, message)
	}
}

func (s *signaling) recordLateEnd(sender deviceID, message sessionEnded) {
	for otherID, other := range s.devices {
		previous, ok := other.endReports[sender]
		if !ok || previous.SessionID != message.SessionID || previous.Reason != reasonNetworkInterrupted {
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
