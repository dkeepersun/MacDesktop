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
	Recent []consoleEndedSession
	// RelayedSessions is consoleOverview.RelayedSessions.
	RelayedSessions *int
	Revision        string
}

type adminSession struct {
	ControllerName string
	HostName       string
	ViaShareCode   bool
	// StartedAt is zero when a restarted Go service restored the session without its duration.
	StartedAt      time.Time
	ElapsedSeconds *int64
	// Quality is the controller's report of the last 30 seconds (DKS-512); nil shows 「—（无数据）」.
	Quality *consoleQuality
	// RelayTraffic is what coturn relayed for the session so far (DKS-514), or 「—」.
	RelayTraffic string
}

func (s *signaling) adminSnapshot() adminPage {
	s.mu.Lock()
	defer s.mu.Unlock()

	page := adminPage{Revision: s.revision}
	now := time.Now()
	reportedAt := s.statsClock()
	relayed, reportedPaths := 0, 0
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
				RelayTraffic: s.relayTrafficText(current.relayBytes),
			}
			if !current.shownStart.IsZero() {
				elapsed := int64(now.Sub(current.shownStart) / time.Second)
				item.ElapsedSeconds = &elapsed
			}
			if current.quality.fresh(reportedAt) {
				item.Quality = current.quality.shown(reportedAt)
				switch current.quality.last.Path {
				case "relay":
					relayed++
					reportedPaths++
				case "direct":
					reportedPaths++
				}
			}
			page.Sessions = append(page.Sessions, item)
		}
	}
	if len(page.Sessions) == 0 || reportedPaths > 0 {
		page.RelayedSessions = &relayed
	}
	for _, ended := range slices.Backward(s.recentSessions) {
		row := consoleEndedSession{endedSession: ended, ReasonText: endReasonText(ended.Reason), Duration: ended.duration(),
			RelayTraffic: s.relayTrafficText(ended.RelayBytes)}
		if ended.Quality != nil {
			row.LastQuality = ended.Quality.shown(reportedAt)
		}
		page.Recent = append(page.Recent, row)
	}
	return page
}

// consoleEndedSession is a row of 最近会话.
type consoleEndedSession struct {
	endedSession
	ReasonText string
	Duration   string
	// LastQuality is the controller's last report, however old; nil without reports.
	LastQuality  *consoleQuality
	RelayTraffic string
}

// relayTrafficText is a session's 中继流量: 「—」 for none, and while coturn's log files are not read.
func (s *signaling) relayTrafficText(bytes uint64) string {
	if s.relayTraffic == nil || bytes == 0 {
		return "—"
	}
	return bytesText(bytes)
}

func (ended endedSession) duration() string {
	if ended.StartedAt.IsZero() {
		return "—"
	}
	return durationText(ended.EndedAt.Sub(ended.StartedAt))
}

// notifyAdminOfAlert reloads open consoles when an address reaches the failed sign-in alert.
func (s *signaling) notifyAdminOfAlert() {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.notifyAdmin()
}

// notifyAdmin wakes waiting streams after a state change. The caller holds s.mu.
func (s *signaling) notifyAdmin() {
	s.revision = rand.Text()
	close(s.changed)
	s.changed = make(chan struct{})
}
