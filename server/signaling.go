package main

import (
	"context"
	"crypto/rand"
	"errors"
	"log"
	"net/http"
	"slices"
	"sort"
	"strings"
	"sync"
	"sync/atomic"
	"time"
	"unicode"
	"unicode/utf8"

	"github.com/coder/websocket"
	"github.com/coder/websocket/wsjson"
	"golang.org/x/text/unicode/norm"
)

const maxOfflineDevices = 64

type deviceID struct {
	role           deviceRole
	installationID string
}

type registeredDevice struct {
	name            string
	accountID       string
	accountEmail    string // for the event log; empty until the device registers after a restart
	protocolVersion int
	appVersion      string
	lastSeen        time.Time
	resumeKey       string
	connectionOrder uint64
	peer            *peer
	sessions        map[string]*session
	// What an online host last reported about itself (DKS-276). reportsState stays false until the
	// host first reports; until then its entry in device lists keeps only the online state.
	status          []string
	reportsState    bool
	endReports      map[deviceID]sessionEnded
	removedPeerEnds map[deviceID]sessionEnded
	// The host's last interrupted session, which an automatic reconnect from the same controller continues.
	lastSession *interruptedSessionStart
	// What the admin console shows about the device's connection (DKS-511). They live in memory only,
	// so a restarted Go service shows — until the device registers again.
	osVersion      string
	source         sourceEndpoint // where it last connected from
	lastDisconnect *deviceDisconnect
	// The hosts of other accounts a signed-in controller may see and control with their share codes
	// (DKS-508), by host installation ID, with the ID of the code that granted each. They last while
	// the controller is connected: it sends its codes again after it registers.
	sharedHosts map[string]string
	// An online host's latest screen thumbnail (DKS-515), in memory only, when the last one was kept, and whether
	// the host lets share code users see it.
	thumbnail               *hostThumbnailNotice
	thumbnailAt             time.Time
	thumbnailShareCodeUsers bool
}

// sharesHost reports whether a controller holds a share code grant for the host.
func (d *registeredDevice) sharesHost(hostInstallationID string) bool {
	_, ok := d.sharedHosts[hostInstallationID]
	return ok
}

// maxShareControllersPerHost bounds the controllers of other accounts one host's share code admits at
// a time (DKS-488).
const maxShareControllersPerHost = 4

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
	// invalidDeviceCredential tells the app to sign in again: the credential is unknown, revoked,
	// or issued to another installation.
	invalidDeviceCredential websocket.StatusCode = 4007
)

// Reasons in shareCodeRejected and shareCodeRevoked (DKS-508). Controllers show them as they are.
const (
	shareCodeRejectedReason  = "分享码无效或已更换"
	shareCodeAttemptsReason  = "分享码输错次数太多，请 15 分钟后再试"
	shareCodeReplacedReason  = "主机已更换分享码"
	shareHostRemovedReason   = "主机已被管理员移除"
	shareUserDeletedReason   = "主机的使用者已被删除"
	shareHostSignedInReason  = "主机已重新登录，分享码已失效"
	shareHostSignedOutReason = "主机已退出登录，分享码已失效"
	shareHostFullReason      = "用分享码连接这台主机的控制端太多，请稍后再试"
)

// otherUserName stands for whoever uses a shared host, in the device lists of the controllers that
// borrow it: they do not learn each other's names or emails.
const otherUserName = "另一位使用者"

// signInRequiredReason closes a registration without a device credential (D-10). It goes with
// upgradeRequired; the Apps read 需要登录 from it and show the sign-in.
const signInRequiredReason = "需要登录账号：请升级到最新版本并登录"

// deviceAccounts is the part of the account store signaling needs.
type deviceAccounts interface {
	authenticate(credential string) (authenticatedDevice, bool)
}

// shareCodeStore is the part of the account store share codes need (share_codes.go).
type shareCodeStore interface {
	createShareCode(hostInstallationID, credentialDigest string) (code, codeID string, err error)
	shareCodeID(hostInstallationID, credentialDigest string) string
	hostShareCodeID(hostInstallationID string) string
	admitShareCode(code string, limits ...string) (shareAdmission, error)
	deleteShareCode(hostInstallationID, credentialDigest string) error
	accountEmail(accountID string) string
}

// registrationRejected closes a registration that does not authenticate.
type registrationRejected struct {
	status websocket.StatusCode
	reason string
}

func (r *registrationRejected) Error() string { return r.reason }

var (
	errSignInRequired           = &registrationRejected{upgradeRequired, signInRequiredReason}
	errDeviceCredentialRejected = &registrationRejected{invalidDeviceCredential, "device credential rejected"}
)

type peer struct {
	conn            *websocket.Conn
	connectionOrder uint64
	id              deviceID
	accountID       string
	accountEmail    string
	address         string // clientAddress, which wrong share codes count against
	source          sourceEndpoint
	// A host's credential digest, which its share code belongs to.
	credentialDigest string
	signedOut        bool // its credential was revoked; the connection is closing
	supportsResume   bool
	resume           *sessionResume
	outbox           chan any
	cancel           context.CancelFunc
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
	// What the controller reports about the session's path and quality (DKS-512); nil until then.
	quality *sessionQuality
	// relayBytes is what coturn relayed for the session's TURN credentials so far (DKS-514).
	relayBytes uint64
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
	accounts          deviceAccounts
	shareCodes        shareCodeStore // nil: share codes are refused
	minimumVersion    versionRequirement
	connectionOrder   atomic.Uint64
	mu                sync.Mutex
	devices           map[deviceID]*registeredDevice
	registryPath      string
	offlineDevices    []deviceID // oldest disconnect first
	stopping          bool
	recentSessions    []endedSession // oldest first, at most maxRecentSessions
	// statsClock times session quality reports (DKS-512): their rate limit and how long they show.
	statsClock func() time.Time
	// events is the event log (DKS-513); nil records nothing.
	events *eventLog
	// thumbnailClock times the hosts' screen thumbnails (DKS-515) for their rate limit.
	thumbnailClock func() time.Time
	// relayTraffic is the relay traffic ledger (DKS-514); nil when coturn's log file is not read.
	relayTraffic *relayTraffic
	revision     string
	changed      chan struct{}
}

func newSignaling(turn turnConfig) *signaling {
	return &signaling{
		turn:              turn,
		heartbeatInterval: 15 * time.Second,
		pongTimeout:       10 * time.Second,
		devices:           make(map[deviceID]*registeredDevice),
		statsClock:        time.Now,
		thumbnailClock:    time.Now,
		revision:          rand.Text(),
		changed:           make(chan struct{}),
	}
}

func (s *signaling) handler() http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("GET /ws", s.connect)
	return mux
}

func registrationRole(kind messageType) deviceRole {
	if kind == typeRegisterHost {
		return roleHost
	}
	return roleController
}

// authorizeRegistration checks a registration's device credential and records on p the account the
// device belongs to. Every device signs in (DKS-508): a registration without a credential is told
// to sign in. The caller holds s.mu, so a credential revoked after this check is still found by the
// revocation's sign-out.
func (s *signaling) authorizeRegistration(p *peer, message *registration) error {
	role := registrationRole(message.Type)
	if message.DeviceCredential == "" {
		return errSignInRequired
	}
	if s.accounts == nil {
		return errDeviceCredentialRejected
	}
	signedIn, ok := s.accounts.authenticate(message.DeviceCredential)
	// A credential copied to another installation or role does not register there.
	if !ok || signedIn.Device.Role != role || signedIn.Device.InstallationID != message.InstallationID {
		return errDeviceCredentialRejected
	}
	p.accountID = signedIn.Account.ID
	p.accountEmail = signedIn.Account.Email
	p.credentialDigest = digest(message.DeviceCredential)
	return nil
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
		address:         clientAddress(r),
		source:          sourceAddress(r),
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
				if request, ok := message.(closeRequest); ok {
					conn.Close(request.status, request.reason)
					return
				}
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
			// Neither the address (DKS-647) nor the installation ID, which is not checked yet and may be long.
			log.Printf("signaling registration of a %s uses protocol %d; minimum is %d",
				registrationRole(registration.Type), registration.ProtocolVersion, s.minimumVersion.protocol)
			conn.Close(upgradeRequired, s.minimumVersion.closeReason())
			return
		}
		// The version check comes first so an outdated app is told to upgrade, not to sign in again.
		if err := s.handle(p, message); err != nil {
			var rejected *registrationRejected
			if errors.As(err, &rejected) {
				// The event log records the device it claims to be and where it came from; the journal does not
				// (DKS-647).
				log.Printf("signaling registration rejected: %s", rejected.reason)
				if registration, ok := message.(*registration); ok {
					s.recordRejectedRegistration(p, registration, rejected)
				}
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
		if err := s.authorizeRegistration(p, registration); err != nil {
			return err
		}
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
		if current := entry.sessions[message.SessionID]; current != nil && !s.sessionAllowed(current) {
			s.endDisallowedSession(current)
		} else if current != nil && current.resumable {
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
			s.hostStateChanged(p.id, entry)
			s.broadcastDevices(entry.accountID)
		}
	case *createShareCode:
		if p.id.role != roleHost {
			return errInvalidSignalingMessage
		}
		s.replaceShareCode(p)
	case *deleteShareCode:
		if p.id.role != roleHost {
			return errInvalidSignalingMessage
		}
		s.deleteShareCode(p)
	case *useShareCode:
		if p.id.role != roleController {
			return errInvalidSignalingMessage
		}
		s.useShareCode(p, entry, message.Code)
	case *removeSharedHost:
		if p.id.role != roleController || message.HostInstallationID == "" {
			return errInvalidSignalingMessage
		}
		s.removeSharedHost(p.id, entry, message.HostInstallationID)
	case *sessionStats:
		// Only the session's own controller reports its quality. Anyone else's report, or one for a
		// session that already ended, is dropped without closing the connection.
		current := entry.sessions[message.SessionID]
		switch {
		case current == nil || current.controller != p.id:
		case !s.sessionAllowed(current):
			s.endDisallowedSession(current)
		default:
			s.receiveSessionStats(current, *message)
		}
	case *hostThumbnail:
		if p.id.role != roleHost {
			return errInvalidSignalingMessage
		}
		s.receiveHostThumbnail(p.id, entry, message)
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

func cleanRegisteredDeviceName(name string) string {
	const viramaCombiningClass = 9
	const mongolianVowelSeparator = '\u180e'
	var cleaned strings.Builder
	cleaned.Grow(min(len(name), maxDeviceNameLength))
	var beforePrevious, previous rune
	for name != "" {
		r, partBytes := nextDeviceNamePart(name)
		displayed := name[:partBytes]
		if printableRune(r) != r || (r == utf8.RuneError && partBytes == 1) {
			displayed = "?"
		}
		bytesNeeded := len(displayed)
		joiner := r == '\u200c' || r == '\u200d'
		if r == '\u200d' && unicode.IsLetter(beforePrevious) &&
			norm.NFC.PropertiesString(string(previous)).CCC() == viramaCombiningClass {
			// Indic half-forms and legacy chillu letters can use a joiner at the end of a word.
			displayed = name[:partBytes]
			bytesNeeded = partBytes
		} else if joiner || r == mongolianVowelSeparator {
			next, nextSize := nextDeviceNamePart(name[partBytes:])
			joinsText := joiner && canJoinDeviceNameRune(previous) && canJoinDeviceNameRune(next)
			shapesMongolian := r == mongolianVowelSeparator && unicode.IsLetter(next) && unicode.Is(unicode.Mongolian, next)
			if joinsText || shapesMongolian {
				displayed = name[:partBytes]
				// Leave room for the next character that the control shapes.
				bytesNeeded = partBytes + nextSize
			}
		}
		if cleaned.Len()+bytesNeeded > maxDeviceNameLength {
			break
		}
		cleaned.WriteString(displayed)
		name = name[partBytes:]
		beforePrevious, previous = previous, r
	}
	result := cleaned.String()
	if strings.TrimSpace(result) == "" {
		// Truncation can remove the only non-space characters. The registry requires a nonblank name.
		return "?"
	}
	return result
}

// Take a whole flag for the RGI tag sequences in Unicode Emoji, UTS #51 Annex C.
func nextDeviceNamePart(name string) (rune, int) {
	r, width := utf8.DecodeRuneInString(name)
	if r == '🏴' {
		const tagGB = "\U000e0067\U000e0062"
		const cancelTag = "\U000e007f"
		for _, tag := range [...]string{
			tagGB + "\U000e0065\U000e006e\U000e0067" + cancelTag, // England
			tagGB + "\U000e0073\U000e0063\U000e0074" + cancelTag, // Scotland
			tagGB + "\U000e0077\U000e006c\U000e0073" + cancelTag, // Wales
		} {
			if strings.HasPrefix(name[width:], tag) {
				return r, width + len(tag)
			}
		}
	}
	return r, width
}

func canJoinDeviceNameRune(r rune) bool {
	return r != utf8.RuneError && unicode.IsGraphic(r) && !unicode.IsSpace(r)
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
	if previous != nil && role == roleController {
		// Share code grants belong to the connection (DKS-508), and the new one starts without any. End
		// the sessions they allowed now, while they still stand so both ends are told, as disconnect
		// does: carried over, they would outlive the grant and no revocation could find them (DKS-520).
		s.endSharedSessions(id, previous, "")
	}
	entry := &registeredDevice{
		name: cleanRegisteredDeviceName(message.Name), accountID: p.accountID, accountEmail: p.accountEmail,
		protocolVersion: message.ProtocolVersion, appVersion: message.AppVersion,
		osVersion: shownOSVersion(message), source: p.source,
		lastSeen: time.Now().UTC(), peer: p,
		connectionOrder: p.connectionOrder, sessions: make(map[string]*session),
	}
	// An installation that signed in to another account keeps nothing from the old one.
	sameAccount := previous == nil || previous.accountID == entry.accountID
	if previous != nil {
		entry.lastDisconnect = previous.lastDisconnect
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
	if resume != nil && resume.SessionID != "" && resume.EndReason == nil {
		p.resume = resume
	}
	for _, current := range entry.sessions {
		if !s.sessionAllowed(current) {
			s.endDisallowedSession(current)
			continue
		}
		if sameAccount && resume != nil && resume.SessionID == current.id && resume.other(id) == current.other(id) {
			if resume.EndReason != nil {
				s.rememberEndedSession(current, *resume.EndReason)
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
			s.recordDevice(eventDeviceOffline, id, previous, old.source.IP, resultOK, offlineReplaced)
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
		if message, ok := device.endReports[id]; ok && s.mayShareSession(senderID, id) {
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
	if role == roleHost {
		s.reportShareCode(p)
	}
	if previous != nil && !sameAccount {
		s.broadcastDevices(entry.accountID, previous.accountID)
	} else {
		s.broadcastDevices(entry.accountID)
	}
	if role == roleController {
		s.sendThumbnails(entry, "")
	} else {
		// The new connection starts without a thumbnail; the old one's controllers drop it.
		s.clearHostThumbnail(id, previous)
	}
	s.recordDevice(eventDeviceOnline, id, entry, p.source.IP, resultOK, "")
	s.notifyAdmin()
	return nil
}

func (s *signaling) startSession(controller *peer, hostInstallationID string, reconnecting bool) {
	hostID := deviceID{role: roleHost, installationID: hostInstallationID}
	device := s.devices[hostID]
	rejected := sessionRejected{envelope: envelope{Type: typeSessionRejected}}
	// Another account's host, unless a share code grants it, is reported like an unknown one, so a
	// controller cannot probe for it.
	if device == nil || device.peer == nil || !s.mayShareSession(hostID, controller.id) {
		s.recordSessionRequest(controller, hostID, resultRejected, sessionRejectedHostOffline)
		rejected.Reason = reasonHostDisconnected
		controller.send(rejected)
		return
	}
	host := device.peer
	// A session whose controller no longer sees the host must not keep it busy.
	s.endDisallowedSessions(device)
	if len(device.sessions) > 0 || host.resume != nil {
		s.recordSessionRequest(controller, hostID, resultRejected, sessionRejectedHostBusy)
		rejected.Reason = reasonHostBusy
		controller.send(rejected)
		return
	}
	s.recordSessionRequest(controller, hostID, resultOK, "")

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
	s.clearPreviousEnds(current)
	started := sessionStarted{
		ControllerName:           s.controllerName(controller.id, host.id),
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
	s.recordSessionStart(current, reconnecting)
	s.notifyAdmin()
}

func (s *signaling) disconnect(p *peer, interrupted bool) {
	s.mu.Lock()
	defer s.mu.Unlock()

	if s.stopping || p.id.role == "" || s.devices[p.id] == nil || s.devices[p.id].peer != p {
		return
	}
	entry := s.devices[p.id]
	// Share code grants last only while the controller is connected. Its sessions with shared hosts end
	// now rather than wait for recovery: offline, it could be pushed out of the device table, and the
	// host replacing its code could then no longer find and end them (DKS-488 round 1).
	s.endSharedSessions(p.id, entry, "")
	entry.sharedHosts = nil
	entry.thumbnail = nil // the controllers' device lists show the host offline, which drops it there too
	entry.peer = nil
	entry.lastSeen = time.Now().UTC()
	s.offlineDevices = append(s.offlineDevices, p.id)
	reason := reasonHostDisconnected
	if p.id.role == roleController {
		reason = reasonControllerDisconnected
	}
	offline := offlineClosed
	if interrupted {
		reason = reasonNetworkInterrupted
		offline = offlineInterrupted
	}
	if p.signedOut {
		offline = offlineSignedOut
	}
	s.recordDevice(eventDeviceOffline, p.id, entry, p.source.IP, resultOK, offline)
	entry.lastDisconnect = &deviceDisconnect{reason: reason, at: entry.lastSeen}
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
// changed, and to the controllers that borrow one of their hosts with a share code. Other accounts get
// nothing, so they cannot tell when another account's devices come and go.
func (s *signaling) broadcastDevices(accounts ...string) {
	changed := make(map[string]bool, len(accounts))
	for _, accountID := range accounts {
		changed[accountID] = true
	}
	for id, entry := range s.devices {
		if id.role != roleController || entry.peer == nil {
			continue
		}
		affected := changed[entry.accountID]
		for hostInstallationID := range entry.sharedHosts {
			if host := s.devices[deviceID{role: roleHost, installationID: hostInstallationID}]; host != nil && changed[host.accountID] {
				affected = true
			}
		}
		if affected {
			s.sendDeviceList(id, entry)
		}
	}
}

// sendDeviceList sends a controller what it sees. The caller holds s.mu.
func (s *signaling) sendDeviceList(id deviceID, entry *registeredDevice) {
	entry.peer.send(deviceList{envelope: envelope{Type: typeDeviceList}, Devices: s.controllerDeviceList(id, entry)})
}

// controllerDeviceList is what a controller sees: its account's devices, then the hosts of other
// accounts its share codes grant, marked shared (DKS-508). A shared host names whoever uses it only as
// otherUserName, unless that is the viewer itself. The caller holds s.mu.
func (s *signaling) controllerDeviceList(id deviceID, entry *registeredDevice) []device {
	devices := s.accountDeviceList(entry.accountID)
	shared := s.filteredDeviceList(func(hostID deviceID, host *registeredDevice) bool {
		return hostID.role == roleHost && host.accountID != entry.accountID && s.controllerSeesHost(entry, hostID)
	})
	for i := range shared {
		shared[i].Shared = true
		if inUse := shared[i].InUseBy; inUse != nil && inUse.InstallationID != id.installationID {
			shared[i].InUseBy = &deviceRef{Name: otherUserName}
		}
	}
	return append(devices, shared...)
}

// deviceList returns a sorted snapshot of every device. The caller holds s.mu.
func (s *signaling) deviceList() []device {
	return s.filteredDeviceList(func(deviceID, *registeredDevice) bool { return true })
}

// accountDeviceList returns the devices of an account. The caller holds s.mu.
func (s *signaling) accountDeviceList(accountID string) []device {
	return s.filteredDeviceList(func(_ deviceID, entry *registeredDevice) bool { return entry.accountID == accountID })
}

// controllerSeesHost is the one place that decides which hosts a controller may see and control:
// the hosts of its own account, and the hosts of other accounts its share codes grant while it is
// connected (DKS-508). Device lists, session requests, resume claims and end reports go through it,
// and so does every session in the routing (sessionAllowed, DKS-520); anything new a controller learns
// about a host (thumbnails, overviews) should too. The caller holds s.mu.
func (s *signaling) controllerSeesHost(controller *registeredDevice, hostID deviceID) bool {
	host := s.devices[hostID]
	if controller == nil || host == nil || hostID.role != roleHost {
		return false
	}
	return host.accountID == controller.accountID || controller.sharesHost(hostID.installationID)
}

// mayShareSession reports whether two devices may be in a session together: devices of one
// account, or a controller and a host it sees (controllerSeesHost). The caller holds s.mu.
func (s *signaling) mayShareSession(a, b deviceID) bool {
	first, second := s.devices[a], s.devices[b]
	if first == nil || second == nil {
		return false
	}
	if first.accountID == second.accountID {
		return true
	}
	if a.role == roleController {
		a, b, second = b, a, first
	}
	return b.role == roleController && s.controllerSeesHost(second, a)
}

// controllerName is the controller's name as the host's menu, the host's account and the admin console
// see it: a controller of another account, there with a share code, also shows its user's email.
func (s *signaling) controllerName(controllerID, hostID deviceID) string {
	controller, host := s.devices[controllerID], s.devices[hostID]
	if controller == nil {
		return ""
	}
	if host == nil || host.accountID == controller.accountID || s.shareCodes == nil {
		return controller.name
	}
	return controller.name + "（" + s.shareCodes.accountEmail(controller.accountID) + "，通过分享码）"
}

func (s *signaling) filteredDeviceList(include func(deviceID, *registeredDevice) bool) []device {
	devices := make([]device, 0, len(s.devices))
	for id, entry := range s.devices {
		if !include(id, entry) {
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
			controller = &deviceRef{Name: s.controllerName(current.controller, current.host),
				InstallationID: current.controller.installationID}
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

// closeRequest, queued in a peer's outbox, closes the connection after the messages queued before it.
type closeRequest struct {
	status websocket.StatusCode
	reason string
}

// closeAfterQueued closes the connection with status once the messages already queued are written, so
// a removed device still learns its session ended (DKS-520). A full outbox closes it at once.
func (p *peer) closeAfterQueued(status websocket.StatusCode, reason string) {
	select {
	case p.outbox <- closeRequest{status: status, reason: reason}:
	default:
		go p.conn.Close(status, reason)
	}
}
