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
	accountID       string // empty for devices that registered with the access key
	protocolVersion int
	appVersion      string
	lastSeen        time.Time
	resumeKey       string
	connectionOrder uint64
	peer            *peer
	sessions        map[string]*session
	// What an online host last reported about itself (DKS-276). reportsState stays false for hosts
	// that predate it, whose entries in device lists keep only the online state.
	status          []string
	reportsState    bool
	endReports      map[deviceID]sessionEnded
	removedPeerEnds map[deviceID]sessionEnded
	// The host's last interrupted session, which an automatic reconnect from the same controller continues.
	lastSession *interruptedSessionStart
}

type interruptedSessionStart struct {
	controller deviceID
	shownStart time.Time
	endedAt    time.Time
}

// A controller retries for 60 seconds after an interruption; allow for the time its requests take.
const reconnectKeepsStartFor = 90 * time.Second

var errInvalidSignalingMessage = errors.New("invalid signaling message")
var errSignalingStopped = errors.New("signaling stopped")
var errStaleRegistration = errors.New("newer connection already registered")

const (
	replacedInstallation websocket.StatusCode = 4001
	accessDenied         websocket.StatusCode = 4003
	// invalidDeviceCredential tells the app to sign in again: the credential is unknown, revoked,
	// or issued to another installation.
	invalidDeviceCredential websocket.StatusCode = 4007
)

// deviceAccounts is the part of the account store signaling needs.
type deviceAccounts interface {
	authenticate(credential string) (authenticatedDevice, bool)
	hasCredential(role deviceRole, installationID string) bool
}

// registrationRejected closes a registration that does not authenticate.
type registrationRejected struct {
	status websocket.StatusCode
	reason string
}

func (r *registrationRejected) Error() string { return r.reason }

var (
	errAccessDenied             = &registrationRejected{accessDenied, "access denied"}
	errDeviceCredentialRejected = &registrationRejected{invalidDeviceCredential, "device credential rejected"}
)

type peer struct {
	conn            *websocket.Conn
	connectionOrder uint64
	id              deviceID
	accountID       string
	signedOut       bool // its credential was revoked; the connection is closing
	supportsResume  bool
	protocolVersion int
	resume          *sessionResume
	outbox          chan any
	cancel          context.CancelFunc
}

type session struct {
	id         string
	host       deviceID
	controller deviceID
	startedAt  time.Time
	// shownStart is the start the admin console shows. An automatic reconnect keeps the interrupted
	// session's (DKS-276); startedAt still dates the TURN credentials.
	shownStart time.Time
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
	accounts          deviceAccounts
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

func registrationRole(kind messageType) deviceRole {
	if kind == typeRegisterHost {
		return roleHost
	}
	return roleController
}

// authorizeRegistration checks a registration's device credential, or the access key when it has
// none (both are accepted until D-10). It returns the account the device belongs to, empty for the
// access key. The caller holds s.mu, so a credential revoked after this check is still found by
// the revocation's sign-out.
func (s *signaling) authorizeRegistration(message *registration) (string, error) {
	role := registrationRole(message.Type)
	if message.DeviceCredential == "" {
		if !s.acceptsAccessKey(message.AccessKey) {
			return "", errAccessDenied
		}
		// An installation that signed in to an account registers only with its credential, so the
		// access key cannot take it over. The owner removes the device to free its installation ID.
		id := deviceID{role: role, installationID: message.InstallationID}
		if entry := s.devices[id]; entry != nil && entry.accountID != "" {
			return "", errDeviceCredentialRejected
		}
		if s.accounts != nil {
			if s.accounts.hasCredential(role, message.InstallationID) {
				return "", errDeviceCredentialRejected
			}
		}
		return "", nil
	}
	if s.accounts == nil {
		return "", errDeviceCredentialRejected
	}
	signedIn, ok := s.accounts.authenticate(message.DeviceCredential)
	// A credential copied to another installation or role does not register there.
	if !ok || signedIn.Device.Role != role || signedIn.Device.InstallationID != message.InstallationID {
		return "", errDeviceCredentialRejected
	}
	return signedIn.Account.ID, nil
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
		// The version check comes first so an outdated app is told to upgrade, not to sign in again.
		if err := s.handle(p, message); err != nil {
			var rejected *registrationRejected
			if errors.As(err, &rejected) {
				log.Printf("signaling registration from %s rejected: %s", r.RemoteAddr, rejected.reason)
				conn.Close(rejected.status, rejected.reason)
				return
			}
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
		accountID, err := s.authorizeRegistration(registration)
		if err != nil {
			return err
		}
		p.accountID = accountID
		return s.register(p, registration)
	}

	entry := s.devices[p.id]
	if entry == nil || entry.peer != p || p.signedOut {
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
	case *hostState:
		if p.id.role != roleHost {
			return errInvalidSignalingMessage
		}
		status, dropped := message.normalizedStatus()
		if dropped > 0 {
			log.Printf("dropped %d host status codes from %s", dropped, p.id.installationID)
		}
		if !entry.reportsState || !slices.Equal(status, entry.status) {
			entry.status, entry.reportsState = status, true
			s.broadcastDevices(entry.accountID)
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
		} else if !message.Reason.interrupted() {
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
		name: message.Name, accountID: p.accountID,
		protocolVersion: message.ProtocolVersion, appVersion: message.AppVersion,
		lastSeen: time.Now().UTC(), peer: p,
		connectionOrder: p.connectionOrder, sessions: make(map[string]*session),
	}
	// An installation that signed in to another account keeps nothing from the old one.
	sameAccount := previous == nil || previous.accountID == entry.accountID
	if previous != nil {
		if previous.sessions != nil {
			entry.sessions = previous.sessions
		}
		if sameAccount {
			entry.endReports = previous.endReports
			entry.resumeKey = previous.resumeKey
			entry.lastSession = previous.lastSession
		}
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
	p.protocolVersion = message.ProtocolVersion
	if resume != nil && resume.SessionID != "" && resume.EndReason == nil {
		p.resume = resume
	}
	for _, current := range entry.sessions {
		if sameAccount && resume != nil && resume.SessionID == current.id && resume.other(id) == current.other(id) {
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
		if sameAccount {
			entry.removedPeerEnds = previous.removedPeerEnds
		}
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
		if message, ok := device.endReports[id]; ok && device.accountID == entry.accountID {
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
	if previous != nil && !sameAccount {
		s.broadcastDevices(entry.accountID, previous.accountID)
	} else {
		s.broadcastDevices(entry.accountID)
	}
	s.notifyAdmin()
	return nil
}

func (s *signaling) startSession(controller *peer, hostInstallationID string, reconnecting bool) {
	device := s.devices[deviceID{role: roleHost, installationID: hostInstallationID}]
	rejected := sessionRejected{envelope: envelope{Type: typeSessionRejected}}
	// Another account's host is reported like an unknown one, so a controller cannot probe for it.
	if device == nil || device.peer == nil || device.accountID != s.devices[controller.id].accountID {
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
	current.shownStart = current.startedAt
	if last := device.lastSession; reconnecting && last != nil && last.controller == controller.id &&
		current.startedAt.Sub(last.endedAt) <= reconnectKeepsStartFor {
		current.shownStart = last.shownStart
	}
	device.lastSession = nil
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
		ProtocolVersion:          serviceProtocolVersion,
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
	changed := []string{entry.accountID}
	if excess := len(s.offlineDevices) - maxOfflineDevices; excess > 0 {
		for _, id := range s.offlineDevices[:excess] {
			changed = append(changed, s.devices[id].accountID)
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
	slices.Sort(changed)
	s.broadcastDevices(slices.Compact(changed)...)
	s.notifyAdmin()
}

// broadcastDevices sends the device list to the online controllers of the accounts whose devices
// changed. Other accounts get nothing, so they cannot tell when another account's devices come and go.
func (s *signaling) broadcastDevices(accounts ...string) {
	lists := make(map[string]deviceList, len(accounts))
	for _, accountID := range accounts {
		lists[accountID] = deviceList{envelope: envelope{Type: typeDeviceList}, Devices: s.accountDeviceList(accountID)}
	}
	for id, entry := range s.devices {
		if list, ok := lists[entry.accountID]; ok && id.role == roleController && entry.peer != nil {
			entry.peer.send(list)
		}
	}
}

// deviceList returns a sorted snapshot of every device. The caller holds s.mu.
func (s *signaling) deviceList() []device {
	return s.filteredDeviceList(func(*registeredDevice) bool { return true })
}

// accountDeviceList returns the devices a controller of an account sees: the account's own, or
// those that registered with the access key when the account is empty. The caller holds s.mu.
func (s *signaling) accountDeviceList(accountID string) []device {
	return s.filteredDeviceList(func(entry *registeredDevice) bool { return entry.accountID == accountID })
}

func (s *signaling) filteredDeviceList(include func(*registeredDevice) bool) []device {
	devices := make([]device, 0, len(s.devices))
	for id, entry := range s.devices {
		if !include(entry) {
			continue
		}
		listed := device{
			Role:           id.role,
			Name:           entry.name,
			InstallationID: id.installationID,
			Online:         entry.peer != nil,
		}
		if listed.Online && entry.reportsState {
			listed.Status = slices.Clone(entry.status)
			if slices.Contains(entry.status, hostStatusInSession) {
				listed.InUseBy = s.sessionController(entry)
			}
		}
		devices = append(devices, listed)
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

func (s *signaling) sessionController(host *registeredDevice) *deviceRef {
	var controller *deviceRef
	for _, current := range host.sessions {
		// A host has one session at a time; pick the same one every time if routing briefly holds two.
		if entry := s.devices[current.controller]; entry != nil &&
			(controller == nil || current.controller.installationID < controller.InstallationID) {
			controller = &deviceRef{Name: entry.name, InstallationID: current.controller.installationID}
		}
	}
	return controller
}

func (p *peer) send(message any) {
	select {
	case p.outbox <- message:
	default:
		// Disconnect a stalled peer instead of blocking all signaling.
		p.cancel()
	}
}
