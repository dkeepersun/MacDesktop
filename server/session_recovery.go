package main

import "time"

func (p *peer) resumePeer() deviceID {
	role := roleHost
	if p.id.role == roleHost {
		role = roleController
	}
	return deviceID{role: role, installationID: p.resume.PeerInstallationID}
}

func (p *peer) claims(sessionID string, other deviceID) bool {
	return p.resume != nil && p.resume.SessionID == sessionID && p.resumePeer() == other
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
	otherID := p.resumePeer()
	ownEntry := s.devices[p.id]
	if ended := ownEntry.lastEnd; ended != nil && ended.SessionID == id {
		p.resume = nil
		p.send(*ended)
		return
	}
	other := s.devices[otherID]
	if other == nil || other.peer == nil {
		return
	}
	p.resume = nil
	if ended := other.lastEnd; ended != nil && ended.SessionID == id {
		p.send(*ended)
		return
	}

	hostID, controllerID := p.id, otherID
	if hostID.role != roleHost {
		hostID, controllerID = otherID, p.id
	}
	if !other.peer.claims(id, p.id) || len(s.devices[hostID].sessions) != 0 {
		p.send(interruptedSession(id))
		return
	}
	other.peer.resume = nil
	s.addSession(&session{
		id: id, host: hostID, controller: controllerID, startedAt: time.Now(),
		resumable: true, answered: true,
	})
}

func (s *signaling) addSession(current *session) {
	s.devices[current.host].sessions[current.id] = current
	s.devices[current.controller].sessions[current.id] = current
}

func (s *signaling) removeSession(current *session) {
	delete(s.devices[current.host].sessions, current.id)
	delete(s.devices[current.controller].sessions, current.id)
}

func (s *signaling) relay(current *session, sender deviceID, message any) {
	if counterpart := s.devices[current.other(sender)].peer; counterpart != nil {
		counterpart.send(message)
	}
}

func (s *signaling) endSession(current *session, sender deviceID, message sessionEnded) {
	s.removeSession(current)
	if current.resumable {
		s.devices[current.host].lastEnd = &message
		s.devices[current.controller].lastEnd = &message
	}
	if counterpart := s.devices[current.other(sender)].peer; counterpart != nil {
		if message.Reason == reasonNetworkPathChanged && !counterpart.supportsResume {
			message.Reason = reasonNetworkInterrupted
		}
		counterpart.send(message)
	}
}
