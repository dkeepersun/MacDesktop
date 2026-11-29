package main

import (
	"context"
	"encoding/json"
	"fmt"
	"math/rand/v2"
	"slices"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/coder/websocket"
)

// DKS-520: a session between a host and a controller of another account lasts only while the
// controller's current connection still sees the host (controllerSeesHost). These tests drive the
// WebSocket boundary and check the routing under s.mu.

// recordedPeer reads everything a test connection receives in the background, so a test can wait for
// one message among others and check what never arrived. A ping is a barrier: the Go service answers
// it only after it has handled every message sent before it on the same connection.
type recordedPeer struct {
	t        *testing.T
	conn     *websocket.Conn
	mu       sync.Mutex
	received [][]byte
	closed   bool
	changed  chan struct{}
}

func record(t *testing.T, conn *websocket.Conn) *recordedPeer {
	p := &recordedPeer{t: t, conn: conn, changed: make(chan struct{})}
	go func() {
		for {
			_, data, err := conn.Read(context.Background())
			p.mu.Lock()
			if err != nil {
				p.closed = true
			} else {
				p.received = append(p.received, data)
			}
			close(p.changed)
			p.changed = make(chan struct{})
			p.mu.Unlock()
			if err != nil {
				return
			}
		}
	}()
	return p
}

func (p *recordedPeer) send(message any) {
	p.t.Helper()
	send(p.t, p.conn, message)
}

func (p *recordedPeer) barrier() {
	p.t.Helper()
	ctx, cancel := context.WithTimeout(p.t.Context(), 5*time.Second)
	defer cancel()
	if err := p.conn.Ping(ctx); err != nil {
		p.t.Fatalf("barrier: %v", err)
	}
}

// mark is the index of the next message, for waiting only for what arrives after it.
func (p *recordedPeer) mark() int {
	p.mu.Lock()
	defer p.mu.Unlock()
	return len(p.received)
}

func messageKind(data []byte) messageType {
	var header envelope
	_ = json.Unmarshal(data, &header)
	return header.Type
}

func messageSession(data []byte) string {
	var fields struct {
		SessionID string `json:"sessionId"`
	}
	_ = json.Unmarshal(data, &fields)
	return fields.SessionID
}

// await returns the first message from index from on of one of kinds for sessionID ("" for any).
func (p *recordedPeer) await(from int, sessionID string, within time.Duration, kinds ...messageType) ([]byte, bool) {
	deadline := time.After(within)
	for {
		p.mu.Lock()
		for _, data := range p.received[min(from, len(p.received)):] {
			if slices.Contains(kinds, messageKind(data)) && (sessionID == "" || messageSession(data) == sessionID) {
				p.mu.Unlock()
				return data, true
			}
		}
		closed, changed := p.closed, p.changed
		p.mu.Unlock()
		if closed {
			return nil, false
		}
		select {
		case <-changed:
		case <-deadline:
			return nil, false
		}
	}
}

func (p *recordedPeer) expect(from int, sessionID string, kinds ...messageType) []byte {
	p.t.Helper()
	data, ok := p.await(from, sessionID, 5*time.Second, kinds...)
	if !ok {
		p.t.Fatalf("no %v for session %q; received %s", kinds, sessionID, p.dump())
	}
	return data
}

// got reports whether any message of kind for sessionID arrived.
func (p *recordedPeer) got(kind messageType, sessionID string) bool {
	p.mu.Lock()
	defer p.mu.Unlock()
	return slices.ContainsFunc(p.received, func(data []byte) bool {
		return messageKind(data) == kind && messageSession(data) == sessionID
	})
}

func (p *recordedPeer) dump() string {
	p.mu.Lock()
	defer p.mu.Unlock()
	var lines []string
	for _, data := range p.received {
		lines = append(lines, string(data))
	}
	return strings.Join(lines, "\n")
}

// activeSessions are the sessions the host was told started and not yet that they ended: the ones it
// would still carry on peer to peer.
func (p *recordedPeer) activeSessions() []string {
	p.mu.Lock()
	defer p.mu.Unlock()
	var active []string
	for _, data := range p.received {
		switch messageKind(data) {
		case typeSessionStarted:
			active = append(active, messageSession(data))
		case typeSessionEnded:
			active = slices.DeleteFunc(active, func(id string) bool { return id == messageSession(data) })
		}
	}
	return active
}

// sharedSessionViolations lists the sessions in the routing that break the DKS-520 invariant: a
// session between a host and a controller of another account needs the controller online, on the
// connection whose grants make controllerSeesHost true. The caller holds s.mu.
func sharedSessionViolations(s *signaling) []string {
	var found []string
	for id, entry := range s.devices {
		for sessionID, current := range entry.sessions {
			host, controller := s.devices[current.host], s.devices[current.controller]
			switch {
			case host == nil || controller == nil:
				found = append(found, fmt.Sprintf("%s routes session %s to a device that is gone", id.installationID, sessionID))
			case host.accountID != controller.accountID && controller.peer == nil:
				found = append(found, fmt.Sprintf("%s routes shared session %s of an offline controller", id.installationID, sessionID))
			case host.accountID != controller.accountID && !s.controllerSeesHost(controller, current.host):
				found = append(found, fmt.Sprintf("%s routes shared session %s whose controller no longer sees %s",
					id.installationID, sessionID, current.host.installationID))
			}
		}
	}
	return found
}

func lockedViolations(s *signaling) []string {
	s.mu.Lock()
	defer s.mu.Unlock()
	return sharedSessionViolations(s)
}

func waitUntil(t *testing.T, s *signaling, within time.Duration, done func() bool) bool {
	t.Helper()
	deadline := time.Now().Add(within)
	for {
		s.mu.Lock()
		ok := done()
		s.mu.Unlock()
		if ok {
			return true
		}
		if time.Now().After(deadline) {
			return false
		}
		time.Sleep(5 * time.Millisecond)
	}
}

var hostOneID = deviceID{role: roleHost, installationID: "host-1"}
var guestOneID = deviceID{role: roleController, installationID: "guest-1"}

// routed reports whether host-1's routing still holds the session. The caller holds s.mu.
func routed(s *signaling, sessionID string) bool {
	host := s.devices[hostOneID]
	return host != nil && host.sessions[sessionID] != nil
}

// resumableHost registers host-1 again as a host that resumes sessions, which keeps a session in the
// routing across a signaling replacement.
func (s *shareTest) resumableHost() *websocket.Conn {
	s.t.Helper()
	s.host.Close(websocket.StatusNormalClosure, "")
	host := dialPeer(s.t, s.server)
	send(s.t, host, map[string]any{
		"type": typeRegisterHost, "installationId": "host-1", "name": "Mac mini",
		"deviceCredential": s.hostCredential, "supportsShareCodes": true, "sessionResume": map[string]any{},
	})
	receiveType[shareCodeState](s.t, host, typeShareCodeState)
	return host
}

func guestRegistration(credential string, resume map[string]any) map[string]any {
	return map[string]any{
		"type": typeRegisterController, "installationId": "guest-1", "name": "Guest MacBook",
		"deviceCredential": credential, "sessionResume": resume,
	}
}

func claim(sessionID string) map[string]any {
	return map[string]any{"sessionId": sessionID, "peerInstallationId": "host-1"}
}

func inputOpen(sessionID string) inputChannelReady {
	open := true
	return inputChannelReady{envelope: envelope{Type: typeInputChannelReady}, SessionID: sessionID, Open: &open}
}

func iceFor(sessionID string) iceCandidate {
	return iceCandidate{envelope: envelope{Type: typeICECandidate}, SessionID: sessionID,
		Candidate: candidate{Candidate: "candidate:1 1 UDP 2122260223 192.0.2.1 55000 typ host"}}
}

func descriptionFor(kind messageType, sessionID string) sessionDescription {
	return sessionDescription{envelope: envelope{Type: kind}, SessionID: sessionID, SDP: "v=0"}
}

// replacedSharedSession sets up the attack of DKS-520: guest-1 borrows host-1, whose sessions resume,
// and controls it with the input channel open. Then it registers again on a second connection while
// the first is still open, claims the session there, and does not send its share code again.
func replacedSharedSession(t *testing.T) (s *shareTest, host, guest *recordedPeer, sessionID string) {
	s = newShareTest(t)
	hostConnection := s.resumableHost()
	code := s.createCode(hostConnection)
	credential := s.signIn("guest@example.com", roleController, "guest-1", "Guest MacBook")
	first := dialPeer(t, s.server)
	send(t, first, guestRegistration(credential, map[string]any{}))
	expectDevicesContaining(t, first, guestSelf("guest-1"))
	if answer := s.useCode(first, code.Code); answer.Type != typeShareCodeAccepted {
		t.Fatalf("the share code: %q", answer.Type)
	}
	sessionID = s.startGuestSession(first, hostConnection)
	send(t, first, inputOpen(sessionID))
	send(t, hostConnection, inputOpen(sessionID))
	if !waitUntil(t, s.signaling, 5*time.Second, func() bool {
		current := s.signaling.devices[hostOneID].sessions[sessionID]
		return current != nil && current.inputReady
	}) {
		t.Fatal("the input channel was never confirmed")
	}

	host = record(t, hostConnection)
	guest = record(t, dialPeer(t, s.server))
	guest.send(guestRegistration(credential, claim(sessionID)))
	guest.expect(0, "", typeDeviceList)
	return s, host, guest, sessionID
}

// After the share is revoked in any of its four ways, the host learns within 3 seconds that the
// session ended, and nothing of it is relayed any more.
func TestASharedSessionClaimedByAReplacementConnectionEndsWithTheShare(t *testing.T) {
	for _, revocation := range []struct {
		name      string
		hostStays bool
		revoke    func(s *shareTest, host *recordedPeer)
	}{
		{"the host replaces its code", true, func(_ *shareTest, host *recordedPeer) {
			host.send(map[string]any{"type": typeCreateShareCode})
		}},
		{"the host signs out", true, func(_ *shareTest, host *recordedPeer) {
			host.send(map[string]any{"type": typeDeleteShareCode})
		}},
		{"the admin removes the host", false, func(s *shareTest, _ *recordedPeer) {
			if _, _, err := s.signaling.dropDevice(hostOneID,
				func() (bool, error) { return s.accounts.removeDevice(roleHost, "host-1") }); err != nil {
				s.t.Fatal(err)
			}
		}},
		{"the admin deletes the host's user", false, func(s *shareTest, _ *recordedPeer) {
			if err := s.signaling.dropAccount(s.ownerID, func() error { return s.accounts.deleteAccount(s.ownerID) }); err != nil {
				s.t.Fatal(err)
			}
		}},
	} {
		t.Run(revocation.name, func(t *testing.T) {
			s, host, guest, id := replacedSharedSession(t)
			revocation.revoke(s, host)
			if _, ok := host.await(0, id, 3*time.Second, typeSessionEnded); !ok {
				t.Fatalf("the host was never told session %s ended; received:\n%s", id, host.dump())
			}

			guest.send(descriptionFor(typeAnswer, id))
			guest.send(iceFor(id))
			guest.barrier()
			if revocation.hostStays {
				host.send(descriptionFor(typeOffer, id))
				host.send(iceFor(id))
				host.barrier()
			}
			time.Sleep(100 * time.Millisecond) // relayed messages go out through the writer
			if host.got(typeAnswer, id) || host.got(typeICECandidate, id) {
				t.Fatalf("the guest's negotiation reached the host:\n%s", host.dump())
			}
			if guest.got(typeOffer, id) || guest.got(typeICECandidate, id) {
				t.Fatalf("the host's negotiation reached the guest:\n%s", guest.dump())
			}
			s.signaling.mu.Lock()
			defer s.signaling.mu.Unlock()
			if routed(s.signaling, id) || s.signaling.devices[guestOneID].sessions[id] != nil {
				t.Fatalf("session %s is still routed", id)
			}
		})
	}
}

// A grant that went without its session, however that happened, is caught at the next chance: when
// the host's share is revoked, when either end relays something of the session, or when another
// controller asks for the host. Both ends are told, and what triggered it is not relayed.
func TestASharedSessionWhoseControllerLostTheHostEndsAtTheNextChance(t *testing.T) {
	for _, trigger := range []struct {
		name string
		act  func(s *shareTest, host, guest *recordedPeer, id string)
	}{
		{"the host replaces its code", func(_ *shareTest, host, _ *recordedPeer, _ string) {
			host.send(map[string]any{"type": typeCreateShareCode})
		}},
		{"the host signs out", func(_ *shareTest, host, _ *recordedPeer, _ string) {
			host.send(map[string]any{"type": typeDeleteShareCode})
		}},
		{"the guest sends a candidate", func(_ *shareTest, _, guest *recordedPeer, id string) { guest.send(iceFor(id)) }},
		{"the guest sends an answer", func(_ *shareTest, _, guest *recordedPeer, id string) {
			guest.send(descriptionFor(typeAnswer, id))
		}},
		{"the host sends an offer", func(_ *shareTest, host, _ *recordedPeer, id string) {
			host.send(descriptionFor(typeOffer, id))
		}},
		{"the host sends a candidate", func(_ *shareTest, host, _ *recordedPeer, id string) { host.send(iceFor(id)) }},
		{"the guest reports its input channel", func(_ *shareTest, _, guest *recordedPeer, id string) {
			guest.send(inputOpen(id))
		}},
		{"the owner's controller asks for the host", func(s *shareTest, _, _ *recordedPeer, _ string) {
			owner := s.connect(roleController, "controller-owner", "Owner MacBook",
				s.signIn("owner@example.com", roleController, "controller-owner", "Owner MacBook"))
			receiveType[deviceList](s.t, owner, typeDeviceList)
			requestSession(s.t, owner)
			receiveType[sessionStarted](s.t, owner, typeSessionStarted)
		}},
	} {
		t.Run(trigger.name, func(t *testing.T) {
			s := newShareTest(t)
			hostConnection := s.resumableHost()
			code := s.createCode(hostConnection)
			guestConnection := s.borrow("guest-1", code.Code)
			id := s.startGuestSession(guestConnection, hostConnection)
			send(t, guestConnection, inputOpen(id))
			if !waitUntil(t, s.signaling, 5*time.Second, func() bool {
				return s.signaling.devices[hostOneID].sessions[id].inputReady
			}) {
				t.Fatal("the input channel was never confirmed")
			}
			host, guest := record(t, hostConnection), record(t, guestConnection)
			s.signaling.mu.Lock()
			delete(s.signaling.devices[guestOneID].sharedHosts, "host-1")
			s.signaling.mu.Unlock()

			trigger.act(s, host, guest, id)
			if _, ok := host.await(0, id, 3*time.Second, typeSessionEnded); !ok {
				t.Fatalf("the host was never told session %s ended; received:\n%s", id, host.dump())
			}
			if _, ok := guest.await(0, id, 3*time.Second, typeSessionEnded); !ok {
				t.Fatalf("the guest was never told session %s ended; received:\n%s", id, guest.dump())
			}
			time.Sleep(100 * time.Millisecond)
			if host.got(typeAnswer, id) || host.got(typeICECandidate, id) || guest.got(typeOffer, id) || guest.got(typeICECandidate, id) {
				t.Fatalf("negotiation was relayed:\nhost:\n%s\nguest:\n%s", host.dump(), guest.dump())
			}
			if v := lockedViolations(s.signaling); len(v) != 0 {
				t.Fatal(v)
			}
		})
	}
}

// sharedSessionModel drives host-1 and guest-1 through re-registrations, resume claims, revocations
// and share codes, and checks the invariant after every step.
type sharedSessionModel struct {
	t          *testing.T
	s          *shareTest
	host       *recordedPeer
	guest      *recordedPeer // nil while guest-1 is offline
	credential string
	code       string // host-1's current share code, "" after it signed out
	session    string // the session guest-1 started last
}

func newSharedSessionModel(t *testing.T) *sharedSessionModel {
	s := newShareTest(t)
	s.host.Close(websocket.StatusNormalClosure, "")
	host := record(t, dialPeer(t, s.server))
	host.send(map[string]any{
		"type": typeRegisterHost, "installationId": "host-1", "name": "Mac mini",
		"deviceCredential": s.hostCredential, "supportsShareCodes": true, "sessionResume": map[string]any{},
	})
	host.expect(0, "", typeShareCodeState)
	m := &sharedSessionModel{t: t, s: s, host: host,
		credential: s.signIn("guest@example.com", roleController, "guest-1", "Guest MacBook")}
	m.step("replaceCode")
	return m
}

// sharedSessionSteps are the steps a random run picks from. Sending the code and starting a session
// come up more often, so that sessions often stand when the grant is replaced, revoked or given up.
var sharedSessionSteps = []string{
	"connect", "use", "use", "use", "start", "start", "start",
	"reregisterClaim", "reregisterOpen", "replaceCode", "deleteCode", "giveUp", "drop",
}

// step runs one step and reports whether it applied in the current state.
func (m *sharedSessionModel) step(name string) bool {
	t, host, guest := m.t, m.host, m.guest
	switch name {
	case "connect":
		if guest != nil {
			return false
		}
		m.register(map[string]any{})
	case "reregisterClaim", "reregisterOpen":
		// A new connection while the old one is still open, as after a network switch.
		if guest == nil {
			return false
		}
		resume := map[string]any{}
		if name == "reregisterClaim" && m.session != "" {
			resume = claim(m.session)
		}
		m.register(resume)
	case "use":
		if guest == nil || m.code == "" {
			return false
		}
		from := guest.mark()
		guest.send(map[string]any{"type": typeUseShareCode, "code": m.code})
		guest.expect(from, "", typeShareCodeAccepted, typeShareCodeRejected)
	case "start":
		if guest == nil {
			return false
		}
		from, hostFrom := guest.mark(), host.mark()
		guest.send(sessionRequest{envelope: envelope{Type: typeSessionRequest}, HostInstallationID: "host-1"})
		answer := guest.expect(from, "", typeSessionStarted, typeSessionRejected)
		if messageKind(answer) == typeSessionStarted {
			m.session = messageSession(answer)
			host.expect(hostFrom, m.session, typeSessionStarted)
			guest.send(inputOpen(m.session))
			host.send(inputOpen(m.session))
			guest.barrier()
			host.barrier()
		}
	case "replaceCode":
		from := host.mark()
		host.send(map[string]any{"type": typeCreateShareCode})
		var created shareCode
		if err := json.Unmarshal(host.expect(from, "", typeShareCode), &created); err != nil {
			t.Fatal(err)
		}
		m.code = created.Code
	case "deleteCode":
		if m.code == "" {
			return false
		}
		host.send(map[string]any{"type": typeDeleteShareCode})
		host.barrier()
		m.code = ""
	case "giveUp":
		if guest == nil {
			return false
		}
		guest.send(map[string]any{"type": typeRemoveSharedHost, "hostInstallationId": "host-1"})
		guest.barrier()
	case "drop":
		if guest == nil {
			return false
		}
		guest.conn.CloseNow()
		if !waitUntil(t, m.s.signaling, 5*time.Second, func() bool {
			entry := m.s.signaling.devices[guestOneID]
			return entry == nil || entry.peer == nil
		}) {
			t.Fatal("guest-1 never went offline")
		}
		m.guest = nil
	default:
		t.Fatalf("unknown step %q", name)
	}
	return true
}

func (m *sharedSessionModel) register(resume map[string]any) {
	guest := record(m.t, dialPeer(m.t, m.s.server))
	guest.send(guestRegistration(m.credential, resume))
	guest.expect(0, "", typeDeviceList)
	m.guest = guest
}

// check fails the test when the routing breaks the invariant, or when the host is left in a session
// with guest-1 that the Go service no longer routes and so could never end.
func (m *sharedSessionModel) check(after []string) {
	m.t.Helper()
	if v := lockedViolations(m.s.signaling); len(v) != 0 {
		m.t.Fatalf("after %v: %v", after, v)
	}
	var stranded []string
	if !waitUntil(m.t, m.s.signaling, 3*time.Second, func() bool {
		stranded = slices.DeleteFunc(m.host.activeSessions(), func(id string) bool { return routed(m.s.signaling, id) })
		return len(stranded) == 0
	}) {
		m.t.Fatalf("after %v: the host still runs sessions %v that the Go service no longer routes", after, stranded)
	}
}

// watch checks the invariant under s.mu continuously while the steps run, and returns a function that
// stops watching and reports the first violation it saw.
func watch(t *testing.T, s *signaling) func() []string {
	stop := make(chan struct{})
	result := make(chan []string, 1)
	go func() {
		for {
			if v := lockedViolations(s); len(v) != 0 {
				result <- v
				return
			}
			select {
			case <-stop:
				result <- nil
				return
			case <-time.After(time.Millisecond):
			}
		}
	}()
	return func() []string {
		close(stop)
		return <-result
	}
}

func TestSharedSessionsKeepTheInvariantThroughReRegistrationsResumesAndRevocations(t *testing.T) {
	for _, steps := range [][]string{
		{"connect", "use", "start", "reregisterClaim"},
		{"connect", "use", "start", "reregisterOpen"},
		{"connect", "use", "start", "reregisterClaim", "replaceCode"},
		{"connect", "use", "start", "reregisterClaim", "deleteCode", "replaceCode", "use", "start"},
		{"connect", "use", "start", "reregisterClaim", "use", "start", "reregisterClaim", "giveUp"},
		{"connect", "use", "start", "giveUp", "use", "start", "drop", "connect", "use", "start", "reregisterOpen"},
		{"connect", "use", "start", "replaceCode", "use", "start", "reregisterClaim", "reregisterClaim", "drop"},
	} {
		t.Run(strings.Join(steps, ","), func(t *testing.T) {
			m := newSharedSessionModel(t)
			stop := watch(t, m.s.signaling)
			for i, name := range steps {
				if !m.step(name) {
					t.Fatalf("step %d %q does not apply", i, name)
				}
				m.check(steps[:i+1])
			}
			if v := stop(); v != nil {
				t.Fatalf("the routing broke the invariant meanwhile: %v", v)
			}
		})
	}
	for seed := range uint64(8) {
		t.Run(fmt.Sprintf("random seed %d", seed), func(t *testing.T) {
			m := newSharedSessionModel(t)
			stop := watch(t, m.s.signaling)
			random := rand.New(rand.NewPCG(seed, 520))
			var done []string
			for len(done) < 80 {
				name := sharedSessionSteps[random.IntN(len(sharedSessionSteps))]
				if m.step(name) {
					done = append(done, name)
					m.check(done)
				}
			}
			if v := stop(); v != nil {
				t.Fatalf("the routing broke the invariant meanwhile (steps %v): %v", done, v)
			}
		})
	}
}

// A temporary refusal (too many wrong codes, or too many controllers on the host) says so, so the
// controller keeps the code; a code that does not work says nothing more and is forgotten (DKS-520 N1).
func TestTemporaryShareCodeRejectionsSayTheyAreTemporary(t *testing.T) {
	s := newShareTest(t)
	code := s.createCode(s.host)
	rejection := func(guest *websocket.Conn, input string) map[string]any {
		t.Helper()
		send(t, guest, map[string]any{"type": typeUseShareCode, "code": input})
		for range 8 {
			var fields map[string]any
			if err := json.Unmarshal(receive[json.RawMessage](t, guest), &fields); err != nil {
				t.Fatal(err)
			}
			if fields["type"] == string(typeShareCodeRejected) {
				return fields
			}
		}
		t.Fatal("no shareCodeRejected")
		return nil
	}
	for i := range maxShareControllersPerHost {
		s.borrow(fmt.Sprintf("guest-%d", i), code.Code)
	}
	extra := s.connectGuest("guest-extra")
	if full := rejection(extra, code.Code); full["reason"] != shareHostFullReason || full["temporary"] != true {
		t.Fatalf("a full host: %v", full)
	}
	for range maxFailuresPerAccount {
		if wrong := rejection(extra, "ABCD-EFGH-JKMN"); wrong["reason"] != shareCodeRejectedReason || wrong["temporary"] != nil {
			t.Fatalf("a wrong code: %v", wrong)
		}
	}
	if attempts := rejection(extra, code.Code); attempts["reason"] != shareCodeAttemptsReason || attempts["temporary"] != true {
		t.Fatalf("too many wrong codes: %v", attempts)
	}
}
