package main

import (
	"context"
	"crypto/rand"
	"crypto/sha256"
	"crypto/subtle"
	"log"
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

const (
	replacedInstallation websocket.StatusCode = 4001
	accessDenied         websocket.StatusCode = 4003
)

type peer struct {
	conn     *websocket.Conn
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
	turn              turnConfig
	heartbeatInterval time.Duration
	pongTimeout       time.Duration
	accessKeyDigest   *[sha256.Size]byte
	mu                sync.Mutex
	devices           map[deviceID]*registeredDevice
	offlineDevices    []deviceID // oldest disconnect first
	revision          string
	changed           chan struct{}
}

func newSignalingHandler(accessKey string) http.Handler {
	return newSignalingHandlerWithTURN(turnConfig{}, accessKey)
}

func newSignalingHandlerWithHeartbeat(interval, timeout time.Duration) http.Handler {
	return makeSignalingHandler(turnConfig{}, "", interval, timeout)
}

func newSignalingHandlerWithTURN(turn turnConfig, accessKey string) http.Handler {
	return makeSignalingHandler(turn, accessKey, 15*time.Second, 10*time.Second)
}

func makeSignalingHandler(turn turnConfig, accessKey string, interval, timeout time.Duration) http.Handler {
	s := &signaling{
		turn:              turn,
		heartbeatInterval: interval,
		pongTimeout:       timeout,
		devices:           make(map[deviceID]*registeredDevice),
		revision:          rand.Text(),
		changed:           make(chan struct{}),
	}
	if accessKey != "" {
		digest := sha256.Sum256([]byte(accessKey))
		s.accessKeyDigest = &digest
	}
	mux := http.NewServeMux()
	mux.HandleFunc("GET /ws", s.connect)
	mux.HandleFunc("GET /{$}", s.requireAdminAccessKey(s.serveAdmin))
	mux.HandleFunc("GET /events", s.requireAdminAccessKey(s.serveAdminEvents))
	return mux
}

func (s *signaling) acceptsAccessKey(key string) bool {
	if s.accessKeyDigest == nil {
		return true
	}
	digest := sha256.Sum256([]byte(key))
	return subtle.ConstantTimeCompare(digest[:], s.accessKeyDigest[:]) == 1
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
		conn:     conn,
		sessions: make(map[string]*session),
		outbox:   make(chan any, 32),
		cancel:   cancel,
	}
	writerDone := make(chan struct{})
	go func() {
		defer close(writerDone)
		defer cancel()
		ticker := time.NewTicker(s.heartbeatInterval)
		defer ticker.Stop()
		for {
			select {
			case <-ctx.Done():
				return
			case <-ticker.C:
				pingCtx, stop := context.WithTimeout(ctx, s.pongTimeout)
				err := conn.Ping(pingCtx)
				stop()
				if err != nil {
					return
				}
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
	networkInterrupted := false
	defer func() {
		cancel()
		s.disconnect(p, networkInterrupted)
		<-writerDone
	}()

	for {
		frameType, data, err := conn.Read(ctx)
		if err != nil {
			switch websocket.CloseStatus(err) {
			case websocket.StatusNormalClosure, websocket.StatusGoingAway, websocket.StatusNoStatusRcvd:
			default:
				networkInterrupted = true
			}
			return
		}
		var message any
		if frameType == websocket.MessageText {
			message, _ = decodeMessage(data)
		}
		if registration, ok := message.(*registration); ok && !s.acceptsAccessKey(registration.AccessKey) {
			log.Printf("signaling registration denied from %s", r.RemoteAddr)
			conn.Close(accessDenied, "access denied")
			return
		}
		if !s.handle(p, message) {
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

	if current := s.devices[p.id]; current == nil || current.peer != p {
		// The replacement owns the registration. Only its close handshake should retire this socket.
		return true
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
		case reasonPeerEnded, reasonNetworkInterrupted:
		case reasonSharedDisplayChanged, reasonHostDisconnected, reasonHostScreenRecordingMissing, reasonHostAccessibilityMissing, reasonHostPermissionsMissing:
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
		if old := previous.peer; old != nil {
			for _, current := range old.sessions {
				current.end(old, sessionEnded{envelope: envelope{Type: typeSessionEnded}, SessionID: current.id, Reason: reasonNetworkInterrupted})
			}
			go old.conn.Close(replacedInstallation, "installation reconnected")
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
		ControllerName: s.devices[controller.id].name,
		envelope:       envelope{Type: typeSessionStarted},
		SessionID:      current.id,
	}
	started.ICEServers = s.turn.iceServers(host.id.installationID, current.startedAt)
	host.send(started)
	started.ICEServers = s.turn.iceServers(controller.id.installationID, current.startedAt)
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

func (s *signaling) disconnect(p *peer, interrupted bool) {
	s.mu.Lock()
	defer s.mu.Unlock()

	if p.id.role == "" || s.devices[p.id] == nil || s.devices[p.id].peer != p {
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
	if interrupted {
		reason = reasonNetworkInterrupted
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
