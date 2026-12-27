package main

import (
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"slices"
	"time"
)

const hostTimeoutReceiptsFilename = "host-timeouts.json"

var errSaveHostTimeoutReceipt = errors.New("could not save host timeout receipt")

// A receipt records the Go service's acceptance before the host can receive a pong.
// It is retained independently of the device registry so older Go services can still read that registry.
type hostTimeoutReceipt struct {
	SessionID                string    `json:"sessionId"`
	HostInstallationID       string    `json:"hostInstallationId"`
	ControllerInstallationID string    `json:"controllerInstallationId"`
	EndedAt                  time.Time `json:"endedAt"`
}

func (s *signaling) hostTimeoutReceiptsPath() string {
	return filepath.Join(filepath.Dir(s.registryPath), hostTimeoutReceiptsFilename)
}

func (s *signaling) loadHostTimeoutReceipts() error {
	path := s.hostTimeoutReceiptsPath()
	data, err := os.ReadFile(path)
	if errors.Is(err, os.ErrNotExist) {
		return nil
	}
	if err != nil {
		return fmt.Errorf("read host timeout receipts: %w", err)
	}
	var receipts []hostTimeoutReceipt
	if err := json.Unmarshal(data, &receipts); err != nil {
		return fmt.Errorf("decode host timeout receipts: %w", err)
	}
	if len(receipts) > maxRecentSessions {
		return errors.New("too many host timeout receipts")
	}
	s.hostTimeoutReceipts = receipts
	for _, receipt := range receipts {
		host := deviceID{role: roleHost, installationID: receipt.HostInstallationID}
		controller := deviceID{role: roleController, installationID: receipt.ControllerInstallationID}
		if receipt.EndedAt.IsZero() || !s.validResumeID(receipt.SessionID, host, controller) {
			continue
		}
		// The accepted receipt is enough to show the timeout even if the Go service stopped
		// before it could enqueue the event. Audit records are append-only.
		ended := s.hostTimeoutHistory(host, controller, receipt.SessionID, receipt.EndedAt)
		s.recentSessions = append(s.recentSessions, ended)
		for _, id := range [...]deviceID{host, controller} {
			device := s.devices[id]
			if device.lastDisconnect == nil || device.lastDisconnect.at.Before(receipt.EndedAt) {
				device.lastDisconnect = &deviceDisconnect{reason: ended.Reason, at: receipt.EndedAt}
			}
		}
	}
	slices.SortFunc(s.recentSessions, func(a, b endedSession) int { return a.EndedAt.Compare(b.EndedAt) })
	return nil
}

// rememberHostTimeoutReceipt returns whether this was already accepted. The caller holds s.mu
// and has verified the session through the routing table or its durable registration binding.
func (s *signaling) rememberHostTimeoutReceipt(host, controller deviceID, sessionID string, endedAt time.Time) (bool, error) {
	if s.registryPath == "" || !s.validResumeID(sessionID, host, controller) {
		return false, nil
	}
	for _, receipt := range s.hostTimeoutReceipts {
		if receipt.SessionID == sessionID && receipt.HostInstallationID == host.installationID &&
			receipt.ControllerInstallationID == controller.installationID {
			return true, nil
		}
	}
	next := append(slices.Clone(s.hostTimeoutReceipts), hostTimeoutReceipt{
		SessionID: sessionID, HostInstallationID: host.installationID,
		ControllerInstallationID: controller.installationID, EndedAt: endedAt.UTC(),
	})
	if len(next) > maxRecentSessions {
		next = next[1:]
	}
	data, err := json.Marshal(next)
	if err != nil {
		return false, err
	}
	if err := writeFileAtomically(s.hostTimeoutReceiptsPath(), data); err != nil {
		return false, fmt.Errorf("%w: %w", errSaveHostTimeoutReceipt, err)
	}
	s.hostTimeoutReceipts = next
	return false, nil
}

func (s *signaling) replayHostTimeouts(p *peer, onlyHost string, notices []sessionEnded) []sessionEnded {
	if p.id.role != roleController {
		return notices
	}
	if onlyHost != "" {
		host := deviceID{role: roleHost, installationID: onlyHost}
		if s.mayShareSession(host, p.id) {
			message := s.devices[host].endReports[p.id]
			if message.Reason == reasonHostGoServiceTimeout &&
				(s.registryPath == "" || s.validResumeID(message.SessionID, host, p.id)) {
				notices = append(notices, p.prepareSessionEnd(host, message))
			}
		}
	}
	seen := make(map[string]bool)
	for _, notice := range notices {
		seen[notice.SessionID] = true
	}
	for _, receipt := range slices.Backward(s.hostTimeoutReceipts) {
		if receipt.ControllerInstallationID != p.id.installationID ||
			(onlyHost != "" && receipt.HostInstallationID != onlyHost) || seen[receipt.SessionID] {
			continue
		}
		host := deviceID{role: roleHost, installationID: receipt.HostInstallationID}
		if !s.mayShareSession(host, p.id) || !s.validResumeID(receipt.SessionID, host, p.id) {
			continue
		}
		seen[receipt.SessionID] = true
		notices = append(notices, p.prepareSessionEnd(host, sessionEnded{
			envelope: envelope{Type: typeSessionEnded}, SessionID: receipt.SessionID, Reason: reasonHostGoServiceTimeout,
		}))
	}
	return notices
}
