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
	"sync/atomic"
	"time"
	"unicode/utf8"

	"github.com/coder/websocket"
	"github.com/coder/websocket/wsjson"
)

const maxOfflineDevices = 64

type deviceID struct {
	role           deviceRole
	installationID string
}

type registeredDevice struct {
	name            string
	protocolVersion int
	appVersion      string
	lastSeen        time.Time
	resumeKey       string
	connectionOrder uint64
	peer            *peer
	sessions        map[string]*session
	endReports      map[deviceID]sessionEnded
	removedPeerEnds map[deviceID]sessionEnded
}

var errInvalidSignalingMessage = errors.New("invalid signaling message")
var errSignalingStopped = errors.New("signaling stopped")
var errStaleRegistration = errors.New("newer connection already registered")

const (
	replacedInstallation websocket.StatusCode = 4001
	accessDenied         websocket.StatusCode = 4003
)

type peer struct {
	conn            *websocket.Conn
	connectionOrder uint64
	id              deviceID
	supportsResume  bool
	resume          *sessionResume
	outbox          chan any
	cancel          context.CancelFunc
}

type session struct {
	id         string
	host       deviceID
	controller deviceID
	startedAt  time.Time
	resumable  bool
	answered   bool
	inputReady bool
	inputCheck *deviceID
}

func (s *session) other(id deviceID) deviceID {
	if id == s.host {
		return s.controller
	}
	return s.host
}

type signaling struct {
	turn              turnConfig
	heartbeatInterval time.Duration
	pongTimeout       time.Duration
	accessKeyDigest   *[sha256.Size]byte
	minimumVersion    versionRequirement
	connectionOrder   atomic.Uint64
	mu                sync.Mutex
	devices           map[deviceID]*registeredDevice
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
	// An earlier socket may deliver its registration after a replacement has arrived.
	order := s.connectionOrder.Add(1)
	conn, err := websocket.Accept(w, r, nil)
	if err != nil {
		return
	}
	defer conn.CloseNow()
	conn.SetReadLimit(1 << 20)

	// The HTTP request has been hijacked. The reader and writer own this connection.
	ctx, cancel := context.WithCancel(context.Background())
	p := &peer{
		conn:            conn,
		connectionOrder: order,
		outbox:          make(chan any, 32),
		cancel:          cancel,
	}
	writerDone := make(chan struct{})
	go func() {
		defer close(writerDone)
		defer cancel()
		ticker := time.NewTicker(s.heartbeatInterval)
		defer ticker.Stop()
		write := func(message any) error {
			writeCtx, stop := context.WithTimeout(ctx, 5*time.Second)
			defer stop()
			return wsjson.Write(writeCtx, conn, message)
		}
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
				if ends, ok := message.([]sessionEnded); ok {
					for _, ended := range ends {
						if write(ended) != nil {
							return
						}
					}
				} else if write(message) != nil {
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
		if registration, ok := message.(*registration); ok && s.minimumVersion.rejects(registration) {
			log.Printf("signaling registration from %s uses protocol %d; minimum is %d",
				r.RemoteAddr, registration.ProtocolVersion, s.minimumVersion.protocol)
			conn.Close(upgradeRequired, s.minimumVersion.closeReason())
			return
		}
		if registration, ok := message.(*registration); ok && !s.acceptsAccessKey(registration.AccessKey) {
			log.Printf("signaling registration denied from %s", r.RemoteAddr)
			conn.Close(accessDenied, "access denied")
			return
		}
		if err := s.handle(p, message); err != nil {
			switch err {
			case errSignalingStopped:
			case errStaleRegistration:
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

	entry := s.devices[p.id]
	if entry == nil || entry.peer != p {
		// The replacement owns the registration. Only its close handshake should retire this socket.
		return nil
	}
	switch message := message.(type) {
	case *sessionRequest:
		if p.id.role != roleController || message.HostInstallationID == "" {
			return errInvalidSignalingMessage
		}
		s.startSession(p, message.HostInstallationID, message.Reconnecting)
	case *sessionDescription:
		if (message.Type == typeOffer && p.id.role != roleHost) ||
			(message.Type == typeAnswer && p.id.role != roleController) {
			return errInvalidSignalingMessage
		}
		message.Authorization = nil
		if current := entry.sessions[message.SessionID]; current != nil {
			if message.Type == typeAnswer {
				current.answered = true
			}
			s.relay(current, p.id, message)
		}
	case *inputChannelReady:
		if message.SessionID == "" {
			return errInvalidSignalingMessage
		}
		if current := entry.sessions[message.SessionID]; current != nil && current.resumable {
			s.receiveInputReadiness(current, p.id, message.Open)
		}
	case *iceCandidate:
		message.Authorization = nil
		if current := entry.sessions[message.SessionID]; current != nil {
			s.relay(current, p.id, message)
		}
	case *unknownMessage:
		kind := string(message.Type)
		if len(kind) > 64 {
			kind = kind[:64] // A device controls the type, which can be up to the 1 MiB read limit.
		}
		log.Printf("ignored unknown signaling message type %q from %s %s", kind, p.id.role, p.id.installationID)
	case *sessionEnded:
		if !validEndReason(p.id.role, message.Reason) {
			return errInvalidSignalingMessage
		}
		message.Authorization = nil
		if current := entry.sessions[message.SessionID]; current != nil {
			s.endSession(current, p.id, *message)
			s.notifyAdmin()
		} else if p.resume != nil && p.resume.SessionID == message.SessionID {
			other := p.resume.other(p.id)
			p.resume = nil
			s.recordSessionEnd(p.id, other, *message)
		} else if message.Reason != reasonNetworkInterrupted {
			s.recordLateEnd(p.id, *message)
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
	if err := validateDeviceRegistrationFields(message.Name, message.InstallationID); err != nil ||
		!validRegistrationVersion(message) {
		return errInvalidSignalingMessage
	}
	if message.Type == typeRegisterControllerTest {
		if err := s.writeDeviceRegistry(false); err != nil {
			return err
		}
		// The first device list acknowledges registration.
		p.send(deviceList{envelope: envelope{Type: typeDeviceList}, Devices: []device{}})
		return nil
	}
	role := roleHost
	if message.Type == typeRegisterController {
		role = roleController
	}
	resume := message.SessionResume
	if resume != nil && !resume.valid(role) {
		return errInvalidSignalingMessage
	}
	id := deviceID{role: role, installationID: message.InstallationID}
	previous := s.devices[id]
	if previous != nil && previous.connectionOrder > p.connectionOrder {
		return errStaleRegistration
	}
	entry := &registeredDevice{
		name: message.Name, protocolVersion: message.ProtocolVersion, appVersion: message.AppVersion,
		lastSeen: time.Now().UTC(), peer: p,
		connectionOrder: p.connectionOrder, sessions: make(map[string]*session),
	}
	if previous != nil {
		if previous.sessions != nil {
			entry.sessions = previous.sessions
		}
		entry.endReports = previous.endReports
		entry.resumeKey = previous.resumeKey
	}
	if s.registryPath != "" && entry.resumeKey == "" {
		entry.resumeKey = rand.Text()
	}
	s.devices[id] = entry
	if err := s.writeDeviceRegistry(true); err != nil {
		if previous == nil {
			delete(s.devices, id)
		} else {
			s.devices[id] = previous
		}
		return err
	}
	p.id = id
	p.supportsResume = resume != nil
	if resume != nil && resume.SessionID != "" && resume.EndReason == nil {
		p.resume = resume
	}
	for _, current := range entry.sessions {
		if resume != nil && resume.SessionID == current.id && resume.other(id) == current.other(id) {
			if resume.EndReason != nil {
				s.removeSession(current)
				continue
			}
			if current.resumable && (current.inputReady || current.answered) {
				s.confirmInputReady(current)
				p.resume = nil
				continue
			}
		}
		s.endSession(current, id, interruptedSession(current.id))
	}
	var endNotices []sessionEnded
	if previous != nil {
		if old := previous.peer; old != nil {
			go old.conn.Close(replacedInstallation, "installation reconnected")
		}
		s.offlineDevices = slices.DeleteFunc(s.offlineDevices, func(offlineID deviceID) bool {
			return offlineID == id
		})
		entry.removedPeerEnds = previous.removedPeerEnds
		for senderID, message := range entry.removedPeerEnds {
			endNotices = append(endNotices, p.prepareSessionEnd(senderID, message))
		}
	}
	if resume != nil && resume.EndReason != nil {
		s.recordSessionEnd(id, resume.other(id), sessionEnded{
			envelope: envelope{Type: typeSessionEnded}, SessionID: resume.SessionID, Reason: *resume.EndReason,
		})
	}
	for senderID, device := range s.devices {
		if message, ok := device.endReports[id]; ok {
			endNotices = append(endNotices, p.prepareSessionEnd(senderID, message))
		}
	}
	if len(endNotices) != 0 {
		// Queue registration replay together, even when the writer is busy.
		p.send(endNotices)
	}
	if p.resume != nil && s.registryPath != "" && !s.validResumeID(p.resume.SessionID, id, p.resume.other(id)) {
		p.send(interruptedSession(p.resume.SessionID))
		p.resume = nil
	}
	s.reconcileSessionResume(p)
	for _, device := range s.devices {
		if waiting := device.peer; waiting != nil && waiting.resume != nil && waiting.resume.other(waiting.id) == id {
			s.reconcileSessionResume(waiting)
		}
	}
	s.broadcastDevices()
	s.notifyAdmin()
	return nil
}

func (s *signaling) startSession(controller *peer, hostInstallationID string, reconnecting bool) {
	device := s.devices[deviceID{role: roleHost, installationID: hostInstallationID}]
	rejected := sessionRejected{envelope: envelope{Type: typeSessionRejected}}
	if device == nil || device.peer == nil {
		rejected.Reason = reasonHostDisconnected
		controller.send(rejected)
		return
	}
	host := device.peer
	if len(device.sessions) > 0 || host.resume != nil {
		rejected.Reason = reasonHostBusy
		controller.send(rejected)
		return
	}

	current := &session{
		id: rand.Text(), host: host.id, controller: controller.id, startedAt: time.Now(),
		resumable: host.supportsResume && controller.supportsResume,
	}
	if current.resumable && s.registryPath != "" {
		current.id += "." + s.resumeIDTag(current.id, host.id, controller.id)
	}
	s.addSession(current)
	controllerDevice := s.devices[controller.id]
	s.clearPreviousEnds(current)
	started := sessionStarted{
		ControllerName:           controllerDevice.name,
		ControllerInstallationID: controller.id.installationID,
		Reconnecting:             reconnecting,
		ConfirmInputChannel:      current.resumable,
		envelope:                 envelope{Type: typeSessionStarted},
		SessionID:                current.id,
	}
	started.ICEServers = s.turn.iceServers(host.id.installationID, current.startedAt)
	host.send(started)
	started.ICEServers = s.turn.iceServers(controller.id.installationID, current.startedAt)
	controller.send(started)
	s.notifyAdmin()
}

func (s *signaling) disconnect(p *peer, interrupted bool) {
	s.mu.Lock()
	defer s.mu.Unlock()

	if s.stopping || p.id.role == "" || s.devices[p.id] == nil || s.devices[p.id].peer != p {
		return
	}
	entry := s.devices[p.id]
	entry.peer = nil
	entry.lastSeen = time.Now().UTC()
	s.offlineDevices = append(s.offlineDevices, p.id)
	reason := reasonHostDisconnected
	if p.id.role == roleController {
		reason = reasonControllerDisconnected
	}
	if interrupted {
		reason = reasonNetworkInterrupted
	}
	for _, current := range entry.sessions {
		if interrupted && current.resumable && s.checkInputAfterDisconnect(current, p.id) {
			continue
		}
		s.endSession(current, p.id, sessionEnded{
			envelope: envelope{Type: typeSessionEnded}, SessionID: current.id, Reason: reason,
		})
	}
	if excess := len(s.offlineDevices) - maxOfflineDevices; excess > 0 {
		for _, id := range s.offlineDevices[:excess] {
			for _, current := range s.devices[id].sessions {
				// Dropping offline routing state must not end a live P2P session.
				s.removeSession(current)
			}
			delete(s.devices, id)
			for _, device := range s.devices {
				delete(device.endReports, id)
			}
		}
		s.offlineDevices = slices.Delete(s.offlineDevices, 0, excess)
	}
	if err := s.writeDeviceRegistry(true); err != nil {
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
