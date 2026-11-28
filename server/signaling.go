package main

import (
	"context"
	"crypto/rand"
	"crypto/sha256"
	"crypto/subtle"
	"errors"
	"log"
	"net/http"
	"slices"
	"sort"
	"strings"
	"sync"
	"time"
	"unicode/utf8"

	"github.com/coder/websocket"
	"github.com/coder/websocket/wsjson"
)

const maxOfflineDevices = 64

// Include time for signaling loss detection before the controller's 60-second retry window.
const reconnectHistoryLifetime = 2 * time.Minute

type deviceID struct {
	role           deviceRole
	installationID string
}

type registeredDevice struct {
	name              string
	lastSeen          time.Time
	peer              *peer
	registrationOrder *registrationOrder
}

var errInvalidSignalingMessage = errors.New("invalid signaling message")
var errSignalingStopped = errors.New("signaling stopped")
var errOlderRegistration = errors.New("newer registration already accepted")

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
	intent     sessionIntent
}

type sessionIntent struct {
	host, controller deviceID
	id               string
}

type retiredSession struct {
	host   *peer
	intent sessionIntent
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
	retiredSessions   map[string]retiredSession
	endedIntents      map[sessionIntent]disconnectReason
	registryPath      string
	offlineDevices    []deviceID // oldest disconnect first
	stopping          bool
	revision          string
	changed           chan struct{}
}

func newSignalingHandler(accessKey string) http.Handler {
	return newSignalingHandlerWithTURN(turnConfig{}, accessKey)
}

func newSignalingHandlerWithHeartbeat(interval, timeout time.Duration) http.Handler {
	s := newSignaling(turnConfig{}, "")
	s.heartbeatInterval = interval
	s.pongTimeout = timeout
	return s.handler()
}

func newSignalingHandlerWithTURN(turn turnConfig, accessKey string) http.Handler {
	return newSignaling(turn, accessKey).handler()
}

func newSignaling(turn turnConfig, accessKey string) *signaling {
	s := &signaling{
		turn:              turn,
		heartbeatInterval: 15 * time.Second,
		pongTimeout:       10 * time.Second,
		devices:           make(map[deviceID]*registeredDevice),
		retiredSessions:   make(map[string]retiredSession),
		endedIntents:      make(map[sessionIntent]disconnectReason),
		revision:          rand.Text(),
		changed:           make(chan struct{}),
	}
	if accessKey != "" {
		digest := sha256.Sum256([]byte(accessKey))
		s.accessKeyDigest = &digest
	}
	return s
}

func (s *signaling) handler() http.Handler {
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
		if frameType == websocket.MessageText && utf8.Valid(data) {
			message, _ = decodeMessage(data)
		}
		if registration, ok := message.(*registration); ok && !s.acceptsAccessKey(registration.AccessKey) {
			log.Printf("signaling registration denied from %s", r.RemoteAddr)
			conn.Close(accessDenied, "access denied")
			return
		}
		if err := s.handle(p, message); err != nil {
			switch err {
			case errSignalingStopped:
			case errOlderRegistration:
				conn.Close(replacedInstallation, err.Error())
			case errInvalidSignalingMessage:
				conn.Close(websocket.StatusPolicyViolation, err.Error())
			default:
				log.Printf("save device registration: %v", err)
				conn.Close(websocket.StatusInternalError, "could not save device registration")
			}
			return
		}
	}
}

func (s *signaling) handle(p *peer, message any) error {
	s.mu.Lock()
	defer s.mu.Unlock()

	if s.stopping {
		return errSignalingStopped
	}
	if p.id.role == "" {
		registration, ok := message.(*registration)
		if !ok {
			return errInvalidSignalingMessage
		}
		return s.register(p, registration)
	}

	if current := s.devices[p.id]; current == nil || current.peer != p {
		// The replacement owns the registration. Only its close handshake should retire this socket.
		return nil
	}
	switch message := message.(type) {
	case *sessionRequest:
		if p.id.role != roleController || message.HostInstallationID == "" || len(message.SessionIntentID) > 64 {
			return errInvalidSignalingMessage
		}
		s.startSession(p, message)
	case *sessionDescription:
		if (message.Type == typeOffer && p.id.role != roleHost) ||
			(message.Type == typeAnswer && p.id.role != roleController) {
			return errInvalidSignalingMessage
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
				return errInvalidSignalingMessage
			}
		default:
			return errInvalidSignalingMessage
		}
		if current := p.sessions[message.SessionID]; current != nil {
			if message.Reason != reasonNetworkInterrupted {
				s.endIntent(current.intent, message.Reason)
			}
			s.endSession(current, p, message.Reason)
			s.notifyAdmin()
		} else if p.id.role == roleHost && message.Reason != reasonNetworkInterrupted {
			s.endRetiredHostSession(p, message.SessionID, message.Reason)
		}
	default:
		return errInvalidSignalingMessage
	}
	return nil
}

func validateDeviceRegistrationFields(name, installationID string) error {
	if strings.TrimSpace(name) == "" {
		return errors.New(`field "name": must not be blank`)
	}
	if strings.TrimSpace(installationID) == "" {
		return errors.New(`field "installationId": must not be blank`)
	}
	return nil
}

func (s *signaling) register(p *peer, message *registration) error {
	if err := validateDeviceRegistrationFields(message.Name, message.InstallationID); err != nil {
		return errInvalidSignalingMessage
	}
	role := roleHost
	if message.Type == typeRegisterController {
		role = roleController
	}
	id := deviceID{role: role, installationID: message.InstallationID}
	previous := s.devices[id]
	order := message.RegistrationOrder
	if order != nil {
		if role != roleController || order.InstanceID == "" || len(order.InstanceID) > 64 || order.Sequence == 0 {
			return errInvalidSignalingMessage
		}
		if previous != nil && previous.registrationOrder != nil {
			newest := previous.registrationOrder
			if newest.InstanceID == order.InstanceID && newest.Sequence >= order.Sequence {
				return errOlderRegistration
			}
		}
	}
	s.devices[id] = &registeredDevice{
		name: message.Name, lastSeen: time.Now().UTC(), peer: p, registrationOrder: order,
	}
	if err := s.saveDeviceRegistry(); err != nil {
		if previous == nil {
			delete(s.devices, id)
		} else {
			s.devices[id] = previous
		}
		return err
	}
	if previous != nil {
		if old := previous.peer; old != nil {
			for _, current := range old.sessions {
				s.endSession(current, old, reasonNetworkInterrupted)
			}
			go old.conn.Close(replacedInstallation, "installation reconnected")
		}
		s.offlineDevices = slices.DeleteFunc(s.offlineDevices, func(offlineID deviceID) bool {
			return offlineID == id
		})
	}
	p.id = id
	s.broadcastDevices()
	s.notifyAdmin()
	return nil
}

func (s *signaling) startSession(controller *peer, request *sessionRequest) {
	hostID := deviceID{role: roleHost, installationID: request.HostInstallationID}
	intent := sessionIntent{host: hostID, controller: controller.id, id: request.SessionIntentID}
	device := s.devices[hostID]
	rejected := sessionRejected{envelope: envelope{Type: typeSessionRejected}}
	if reason, ended := s.endedIntents[intent]; ended {
		// In a request rejection, hostDisconnected means the host is temporarily offline.
		if reason == reasonHostDisconnected {
			reason = reasonPeerEnded
		}
		rejected.Reason = reason
		controller.send(rejected)
		return
	}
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

	current := &session{id: rand.Text(), host: host, controller: controller, startedAt: time.Now(), intent: intent}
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

func (s *signaling) endSession(current *session, sender *peer, reason disconnectReason) {
	delete(current.host.sessions, current.id)
	delete(current.controller.sessions, current.id)
	if current.intent.id != "" && s.endedIntents[current.intent] == "" {
		id := current.id
		s.retiredSessions[id] = retiredSession{host: current.host, intent: current.intent}
		time.AfterFunc(reconnectHistoryLifetime, func() {
			s.mu.Lock()
			defer s.mu.Unlock()
			delete(s.retiredSessions, id)
		})
	}
	current.other(sender).send(sessionEnd(current.id, reason))
}

func (s *signaling) endIntent(intent sessionIntent, reason disconnectReason) {
	if intent.id == "" || s.endedIntents[intent] != "" {
		return
	}
	s.endedIntents[intent] = reason
	time.AfterFunc(reconnectHistoryLifetime, func() {
		s.mu.Lock()
		defer s.mu.Unlock()
		delete(s.endedIntents, intent)
	})
}

func (s *signaling) endRetiredHostSession(host *peer, id string, reason disconnectReason) {
	retired, ok := s.retiredSessions[id]
	if !ok || retired.host != host {
		return
	}
	if _, ended := s.endedIntents[retired.intent]; ended {
		return
	}
	s.endIntent(retired.intent, reason)
	if registered := s.devices[retired.intent.host]; registered != nil && registered.peer != nil {
		activeHost := registered.peer
		for _, current := range activeHost.sessions {
			if current.intent == retired.intent {
				s.endSession(current, activeHost, reason)
				activeHost.send(sessionEnd(current.id, reason))
				s.notifyAdmin()
				return
			}
		}
	}
	if controller := s.devices[retired.intent.controller]; controller != nil && controller.peer != nil {
		controller.peer.send(sessionEnd(id, reason))
	}
}

func sessionEnd(id string, reason disconnectReason) sessionEnded {
	return sessionEnded{envelope: envelope{Type: typeSessionEnded}, SessionID: id, Reason: reason}
}

func (s *signaling) disconnect(p *peer, interrupted bool) {
	s.mu.Lock()
	defer s.mu.Unlock()

	if s.stopping || p.id.role == "" {
		return
	}
	if !interrupted && p.id.role == roleHost {
		// The old host may finish its close handshake after the replacement registers.
		defer func() {
			for id, retired := range s.retiredSessions {
				if retired.host == p {
					s.endRetiredHostSession(p, id, reasonHostDisconnected)
				}
			}
		}()
	}
	entry := s.devices[p.id]
	if entry == nil || entry.peer != p {
		return
	}
	entry.peer = nil
	entry.lastSeen = time.Now().UTC()
	s.offlineDevices = append(s.offlineDevices, p.id)
	if excess := len(s.offlineDevices) - maxOfflineDevices; excess > 0 {
		for _, id := range s.offlineDevices[:excess] {
			delete(s.devices, id)
		}
		s.offlineDevices = slices.Delete(s.offlineDevices, 0, excess)
	}
	reason := reasonHostDisconnected
	if p.id.role == roleController {
		reason = reasonControllerDisconnected
	}
	if interrupted {
		reason = reasonNetworkInterrupted
	}
	for _, current := range p.sessions {
		if reason == reasonHostDisconnected {
			s.endIntent(current.intent, reason)
		}
		s.endSession(current, p, reason)
	}
	if err := s.saveDeviceRegistry(); err != nil {
		log.Printf("save last seen time on disconnect: %v", err)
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
