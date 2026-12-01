package main

import (
	"time"
)

// Which device and session coturn relayed for (DKS-514). Each session's two devices get TURN
// credentials named after the session's start and their own installation ID (turn.go), so a usage
// line's username names the device, and the session of that device that started then. Only lines of
// coturn sessions that signed in with that username count for a device (authenticateUsage): anyone can
// send coturn a username. Other lines, and lines whose username names no device the Go service knows,
// are 未归属; lines of a known device whose session it no longer has (more than maxRecentSessions ago,
// or before a restart) count for the device only.

// relayCredentialSlack allows for a session restored after a restart, whose start the Go service only
// estimates from what the devices report (session_recovery.go). Sessions of one device start further
// apart than this.
const relayCredentialSlack = 30 * time.Second

// relayMatch is where a usage line belongs.
type relayMatch struct {
	device deviceID
	name   string
	active *session
	ended  int // index in recentSessions, or -1
}

// attributeRelayUsage adds each usage line to the session it belongs to and returns what to add to the
// ledger. The sessions shown change, so open consoles are told.
func (s *signaling) attributeRelayUsage(usages []relayUsage) []relayCharge {
	if len(usages) == 0 {
		return nil
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	charges := make([]relayCharge, 0, len(usages))
	changed := false
	for _, usage := range usages {
		charge := relayCharge{at: usage.at, bytes: usage.bytes}
		if expires, installationID, ok := parseTURNUsername(usage.username); ok && usage.authenticated {
			match := s.findRelayMatch(expires, installationID)
			if usage.peer && s.relayedBetweenRelays(match) {
				// Both ends relay through this coturn: the peer side goes from one relay port to the
				// other on this machine and never crosses its network interface.
				continue
			}
			charge.device, charge.name = match.device, match.name
			switch {
			case match.active != nil:
				match.active.relayBytes += usage.bytes
				changed = true
			case match.ended >= 0:
				s.recentSessions[match.ended].RelayBytes += usage.bytes
				changed = true
			}
		}
		charges = append(charges, charge)
	}
	if changed {
		s.notifyAdmin()
	}
	return charges
}

// findRelayMatch finds the device a TURN username names, and its session whose credentials expire at
// expires: a current one, else one under 最近会话. The caller holds s.mu.
func (s *signaling) findRelayMatch(expires int64, installationID string) relayMatch {
	match := relayMatch{ended: -1}
	best := int64(relayCredentialSlack / time.Second)
	closer := func(issued time.Time) bool {
		if issued.IsZero() {
			return false
		}
		distance := issued.Add(turnCredentialLifetime).Unix() - expires
		if distance < 0 {
			distance = -distance
		}
		if distance > best {
			return false
		}
		best = distance - 1 // a later candidate must be strictly closer
		return true
	}
	for _, role := range []deviceRole{roleHost, roleController} {
		id := deviceID{role: role, installationID: installationID}
		entry := s.devices[id]
		if entry == nil {
			continue
		}
		if match.device.role == "" {
			match.device, match.name = id, entry.name
		}
		for _, current := range entry.sessions {
			if closer(current.startedAt) {
				match.device, match.name, match.active = id, entry.name, current
			}
		}
	}
	if match.active != nil {
		return match
	}
	for i, ended := range s.recentSessions {
		var id deviceID
		switch installationID {
		case ended.host.installationID:
			id = ended.host
		case ended.controller.installationID:
			id = ended.controller
		default:
			continue
		}
		if closer(ended.credentialsIssued) {
			match.device, match.ended = id, i
			if entry := s.devices[id]; entry != nil {
				match.name = entry.name
			} else if id.role == roleHost {
				match.name = ended.HostName
			} else {
				match.name = ended.ControllerName
			}
		}
	}
	return match
}

// relayedBetweenRelays reports whether the session's controller last reported a path from one relay
// candidate to another (DKS-512). The caller holds s.mu.
func (s *signaling) relayedBetweenRelays(match relayMatch) bool {
	var quality *sessionQuality
	switch {
	case match.active != nil:
		quality = match.active.quality
	case match.ended >= 0:
		quality = s.recentSessions[match.ended].Quality
	}
	return quality != nil && quality.last.LocalCandidateType == "relay" && quality.last.RemoteCandidateType == "relay"
}
