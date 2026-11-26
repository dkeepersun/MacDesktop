package main

import (
	"context"
	"crypto/rand"
	"net/http"
	"slices"
	"sort"
	"strings"
	"sync"
	"time"

	"github.com/coder/websocket"
	"github.com/coder/websocket/wsjson"
)

const maxOfflineDevices = 64

type deviceID struct {
	role           deviceRole
	installationID string
}

type registeredDevice struct {
	name string
	peer *peer
}

type peer struct {
	id       deviceID
	sessions map[string]*session
	outbox   chan any
	cancel   context.CancelFunc
}

type session struct {
	id         string
	host       *peer
	controller *peer
	startedAt  time.Time
}

func (s *session) other(p *peer) *peer {
	if p == s.host {
		return s.controller
	}
	return s.host
}

type signaling struct {
	mu             sync.Mutex
	devices        map[deviceID]*registeredDevice
	offlineDevices []deviceID // oldest disconnect first
	revision       string
	changed        chan struct{}
}

func newSignalingHandler() http.Handler {
	s := &signaling{
		devices:  make(map[deviceID]*registeredDevice),
		revision: rand.Text(),
		changed:  make(chan struct{}),
	}
	mux := http.NewServeMux()
	mux.HandleFunc("GET /ws", s.connect)
	mux.HandleFunc("GET /{$}", s.serveAdmin)
	mux.HandleFunc("GET /events", s.serveAdminEvents)
	return mux
}

func (s *signaling) connect(w http.ResponseWriter, r *http.Request) {
	conn, err := websocket.Accept(w, r, nil)
	if err != nil {
		return
	}
	defer conn.CloseNow()
	conn.SetReadLimit(1 << 20)

	// The HTTP request has been hijacked. The reader and writer own this connection.
	ctx, cancel := context.WithCancel(context.Background())
	p := &peer{
		sessions: make(map[string]*session),
		outbox:   make(chan any, 32),
		cancel:   cancel,
	}
	writerDone := make(chan struct{})
	go func() {
		defer close(writerDone)
		defer cancel()
		for {
			select {
			case <-ctx.Done():
				return
			case message := <-p.outbox:
				writeCtx, stop := context.WithTimeout(ctx, 5*time.Second)
				err := wsjson.Write(writeCtx, conn, message)
				stop()
				if err != nil {
					return
				}
			}
		}
	}()
	defer func() {
		cancel()
		s.disconnect(p)
		<-writerDone
	}()

	for {
		frameType, data, err := conn.Read(ctx)
		if err != nil {
			return
		}
		message, err := decodeMessage(data)
		if frameType != websocket.MessageText || err != nil || !s.handle(p, message) {
			conn.Close(websocket.StatusPolicyViolation, "invalid signaling message")
			return
		}
	}
}

func (s *signaling) handle(p *peer, message any) bool {
	s.mu.Lock()
	defer s.mu.Unlock()

	if p.id.role == "" {
		registration, ok := message.(*registration)
		return ok && s.register(p, registration)
	}

	switch message := message.(type) {
	case *sessionRequest:
		if p.id.role != roleController || message.HostInstallationID == "" {
			return false
		}
		s.startSession(p, message.HostInstallationID)
	case *sessionDescription:
		if (message.Type == typeOffer && p.id.role != roleHost) ||
			(message.Type == typeAnswer && p.id.role != roleController) {
			return false
		}
		message.Authorization = nil
		p.relay(message.SessionID, message)
	case *iceCandidate:
		message.Authorization = nil
		p.relay(message.SessionID, message)
	case *sessionEnded:
		switch message.Reason {
		case reasonPeerEnded:
		case reasonSharedDisplayChanged, reasonHostScreenRecordingMissing, reasonHostAccessibilityMissing, reasonHostPermissionsMissing:
			if p.id.role != roleHost {
				return false
			}
		default:
			return false
		}
		if current := p.sessions[message.SessionID]; current != nil {
			message.Authorization = nil
			current.end(p, *message)
			s.notifyAdmin()
		}
	default:
		return false
	}
	return true
}

func (s *signaling) register(p *peer, message *registration) bool {
	if strings.TrimSpace(message.Name) == "" || strings.TrimSpace(message.InstallationID) == "" {
		return false
	}
	role := roleHost
	if message.Type == typeRegisterController {
		role = roleController
	}
	id := deviceID{role: role, installationID: message.InstallationID}
	if previous := s.devices[id]; previous != nil {
		if previous.peer != nil {
			return false
		}
		s.offlineDevices = slices.DeleteFunc(s.offlineDevices, func(offlineID deviceID) bool {
			return offlineID == id
		})
	}
	p.id = id
	s.devices[id] = &registeredDevice{name: message.Name, peer: p}
	s.broadcastDevices()
	s.notifyAdmin()
	return true
}

func (s *signaling) startSession(controller *peer, hostInstallationID string) {
	device := s.devices[deviceID{role: roleHost, installationID: hostInstallationID}]
	rejected := sessionRejected{envelope: envelope{Type: typeSessionRejected}}
	if device == nil || device.peer == nil {
		rejected.Reason = reasonHostDisconnected
		controller.send(rejected)
		return
	}
	host := device.peer
	if len(host.sessions) > 0 {
		rejected.Reason = reasonHostBusy
		controller.send(rejected)
		return
	}

	current := &session{id: rand.Text(), host: host, controller: controller, startedAt: time.Now()}
	host.sessions[current.id] = current
	controller.sessions[current.id] = current
	started := sessionStarted{
		envelope:   envelope{Type: typeSessionStarted},
		SessionID:  current.id,
		ICEServers: []iceServer{},
	}
	host.send(started)
	controller.send(started)
	s.notifyAdmin()
}

func (p *peer) relay(sessionID string, message any) {
	if current := p.sessions[sessionID]; current != nil {
		current.other(p).send(message)
	}
}

func (s *session) end(sender *peer, message sessionEnded) {
	delete(s.host.sessions, s.id)
	delete(s.controller.sessions, s.id)
	s.other(sender).send(message)
}

func (s *signaling) disconnect(p *peer) {
	s.mu.Lock()
	defer s.mu.Unlock()

	if p.id.role == "" {
		return
	}
	s.devices[p.id].peer = nil
	s.offlineDevices = append(s.offlineDevices, p.id)
	if len(s.offlineDevices) > maxOfflineDevices {
		delete(s.devices, s.offlineDevices[0])
		s.offlineDevices = slices.Delete(s.offlineDevices, 0, 1)
	}
	reason := reasonHostDisconnected
	if p.id.role == roleController {
		reason = reasonControllerDisconnected
	}
	for _, current := range p.sessions {
		current.end(p, sessionEnded{
			envelope:  envelope{Type: typeSessionEnded},
			SessionID: current.id,
			Reason:    reason,
		})
	}
	s.broadcastDevices()
	s.notifyAdmin()
}

func (s *signaling) broadcastDevices() {
	list := deviceList{
		envelope: envelope{Type: typeDeviceList},
		Devices:  s.deviceList(),
	}
	for id, entry := range s.devices {
		if id.role == roleController && entry.peer != nil {
			entry.peer.send(list)
		}
	}
}

// deviceList returns a sorted snapshot. The caller holds s.mu.
func (s *signaling) deviceList() []device {
	devices := make([]device, 0, len(s.devices))
	for id, entry := range s.devices {
		devices = append(devices, device{
			Role:           id.role,
			Name:           entry.name,
			InstallationID: id.installationID,
			Online:         entry.peer != nil,
		})
	}
	sort.Slice(devices, func(i, j int) bool {
		left, right := devices[i], devices[j]
		if left.Role != right.Role {
			return left.Role < right.Role
		}
		return left.InstallationID < right.InstallationID
	})
	return devices
}

func (p *peer) send(message any) {
	select {
	case p.outbox <- message:
	default:
		// Disconnect a stalled peer instead of blocking all signaling.
		p.cancel()
	}
}
