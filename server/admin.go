package main

import (
	"crypto/rand"
	"slices"
	"time"
)

// adminPage is what the admin console shows of signaling: the current sessions, and the revision
// its update stream compares.
type adminPage struct {
	Sessions []adminSession
	// Recent is 最近会话, the latest first.
	Recent   []consoleEndedSession
	Revision string
}

type adminSession struct {
	ControllerName string
	HostName       string
	ViaShareCode   bool
	// StartedAt is zero when a restarted Go service restored the session without its duration.
	StartedAt      time.Time
	ElapsedSeconds *int64
}

func (s *signaling) adminSnapshot() adminPage {
	s.mu.Lock()
	defer s.mu.Unlock()

	page := adminPage{Revision: s.revision}
	now := time.Now()
	for _, host := range s.deviceList() {
		if host.Role != roleHost {
			continue
		}
		hostID := deviceID{role: host.Role, installationID: host.InstallationID}
		for _, current := range s.devices[hostID].sessions {
			controller := s.devices[current.controller]
			item := adminSession{
				ControllerName: s.controllerName(current.controller, hostID), HostName: host.Name, StartedAt: current.shownStart,
				ViaShareCode: controller != nil && controller.accountID != s.devices[hostID].accountID,
			}
			if !current.shownStart.IsZero() {
				elapsed := int64(now.Sub(current.shownStart) / time.Second)
				item.ElapsedSeconds = &elapsed
			}
			page.Sessions = append(page.Sessions, item)
		}
	}
	for _, ended := range slices.Backward(s.recentSessions) {
		page.Recent = append(page.Recent, consoleEndedSession{
			endedSession: ended, ReasonText: endReasonText(ended.Reason), Duration: ended.duration(),
		})
	}
	return page
}

// consoleEndedSession is a row of 最近会话.
type consoleEndedSession struct {
	endedSession
	ReasonText string
	Duration   string
}

func (ended endedSession) duration() string {
	if ended.StartedAt.IsZero() {
		return "—"
	}
	return durationText(ended.EndedAt.Sub(ended.StartedAt))
}

// notifyAdmin wakes waiting streams after a state change. The caller holds s.mu.
func (s *signaling) notifyAdmin() {
	s.revision = rand.Text()
	close(s.changed)
	s.changed = make(chan struct{})
}
