package main

import (
	"context"
	"fmt"
	"net/http/httptest"
	"regexp"
	"runtime"
	"strings"
	"testing"
	"time"

	"github.com/coder/websocket"
)

func registerResumable(t *testing.T, socket *websocket.Conn, kind messageType, id, name, sessionID, peerID string) {
	t.Helper()
	resume := map[string]string{}
	if sessionID != "" {
		resume["sessionId"] = sessionID
		resume["peerInstallationId"] = peerID
	}
	send(t, socket, map[string]any{
		"type": kind, "name": name, "installationId": id, "sessionResume": resume,
		"deviceCredential": testCredential(registrationRole(kind), id),
	})
}

func startResumableSession(t *testing.T, server *httptest.Server, hostDevice, controllerDevice device) (*websocket.Conn, *websocket.Conn, string) {
	t.Helper()
	host, controller, id := startAnsweredResumableSession(t, server, hostDevice, controllerDevice)
	send(t, controller, inputChannelReady{envelope: envelope{Type: typeInputChannelReady}, SessionID: id})
	requestSession(t, controller)
	expect(t, controller, sessionRejected{envelope: envelope{Type: typeSessionRejected}, Reason: reasonHostBusy})
	return host, controller, id
}

func startAnsweredResumableSession(t *testing.T, server *httptest.Server, hostDevice, controllerDevice device) (*websocket.Conn, *websocket.Conn, string) {
	t.Helper()
	host, controller := dialPeer(t, server), dialPeer(t, server)
	registerResumable(t, controller, typeRegisterController, controllerDevice.InstallationID, controllerDevice.Name, "", "")
	expectDeviceList(t, controller, controllerDevice)
	registerResumable(t, host, typeRegisterHost, hostDevice.InstallationID, hostDevice.Name, "", "")
	expectDeviceList(t, controller, controllerDevice, hostDevice)
	id := startSession(t, host, controller)
	answer := sessionDescription{envelope: envelope{Type: typeAnswer}, SessionID: id, SDP: "answer"}
	send(t, controller, answer)
	expect(t, host, answer)
	return host, controller, id
}

func TestBothOfflineSessionMovesToRecentAndRecordsItsEnd(t *testing.T) {
	const timeout = 500 * time.Millisecond
	c := newConfiguredConsoleTest(t, func(s *signaling, _ *accountStore) {
		s.offlineSessionTimeout = timeout
	})
	owner := c.signInAdmin()
	host, controller, _ := startResumableSession(t, c.server,
		device{Role: roleHost, InstallationID: "host-1", Name: "Mac mini", Online: true},
		device{Role: roleController, InstallationID: "controller-1", Name: "MacBook", Online: true})
	updates := openAdminUpdates(t, c.server)
	revision := readAdminRevision(t, updates)
	events := streamEvents(t, c, owner, "log&type=session.ended", nil)

	host.CloseNow()
	revision, page := expectAdminUpdate(t, c.server, updates, revision)
	if row := consoleDeviceRow(t, page, "Mac mini"); !strings.Contains(row, ">离线</td>") {
		t.Fatalf("host did not go offline: %s", row)
	}
	// The host can be offline for the entire grace period while the controller is still online.
	time.Sleep(timeout)
	if rows := adminSessionRows(t, readAdminPage(t, c.server)); len(rows) != 1 {
		t.Fatalf("session ended while only the host was offline: %v", rows)
	}

	beforeOffline := time.Now()
	controller.CloseNow()
	revision, page = expectAdminUpdate(t, c.server, updates, revision)
	afterOffline := time.Now()
	if strings.Count(page, `class="status offline"`) != 2 || len(adminSessionRows(t, page)) != 1 {
		t.Fatal("both endpoints should be offline with one current session during the grace period")
	}
	_, page = expectAdminUpdate(t, c.server, updates, revision)
	if !strings.Contains(consoleSection(t, page, "sessions"), "当前没有会话。") {
		t.Fatal("the expired session is still current")
	}
	recent := consoleSection(t, page, "recent-sessions")
	ended := nextStreamed(t, events)
	if ended.Time.Before(beforeOffline.Add(timeout)) || ended.Time.After(afterOffline.Add(timeout)) {
		t.Errorf("event time %s is outside the deadline window from the second disconnect", ended.Time)
	}
	if ended.Reason != "网络中断" || !strings.Contains(ended.Detail, "时长 不到 1 分钟") {
		t.Errorf("unexpected session end event: %+v", ended)
	}
	if !strings.Contains(recent, "<td>MacBook</td>") || !strings.Contains(recent, "<td>Mac mini</td>") ||
		!strings.Contains(recent, `datetime="`+ended.Time.Format("2006-01-02T15:04:05.000Z07:00")+`" data-ended`) ||
		!strings.Contains(recent, "<td>网络中断</td>") || !strings.Contains(recent, "<td>不到 1 分钟</td>") {
		t.Errorf("recent session does not match its end event: %s", recent)
	}
}

func TestEitherEndpointCanResumeBeforeBothOfflineTimeout(t *testing.T) {
	const timeout = 500 * time.Millisecond
	hostDevice := device{Role: roleHost, InstallationID: "host-1", Name: "Mac mini", Online: true}
	controllerDevice := device{Role: roleController, InstallationID: "controller-1", Name: "MacBook", Online: true}
	for _, returning := range []device{hostDevice, controllerDevice} {
		t.Run(string(returning.Role), func(t *testing.T) {
			s := newTestSignaling(turnConfig{})
			s.offlineSessionTimeout = timeout
			server := serveConsole(t, s)
			host, controller, id := startResumableSession(t, server, hostDevice, controllerDevice)
			rows := adminSessionRows(t, readAdminPage(t, server))
			if len(rows) != 1 {
				t.Fatalf("want one established session, got %v", rows)
			}
			started := rows[0].startedAt
			updates := openAdminUpdates(t, server)
			revision := readAdminRevision(t, updates)
			host.CloseNow()
			revision, _ = expectAdminUpdate(t, server, updates, revision)
			controller.CloseNow()
			revision, _ = expectAdminUpdate(t, server, updates, revision)

			kind, other := typeRegisterHost, controllerDevice
			if returning.Role == roleController {
				kind, other = typeRegisterController, hostDevice
			}
			peer := dialPeer(t, server)
			registerResumable(t, peer, kind, returning.InstallationID, returning.Name, id, other.InstallationID)
			_, page := expectAdminUpdate(t, server, updates, revision)
			if row := consoleDeviceRow(t, page, returning.Name); !strings.Contains(row, ">在线</td>") {
				t.Fatalf("returning endpoint did not register: %s", row)
			}
			time.Sleep(timeout)
			page = readAdminPage(t, server)
			rows = adminSessionRows(t, page)
			if len(rows) != 1 || !rows[0].startedAt.Equal(started) {
				t.Fatalf("the resumed session should still be current with start %s, got %v", started, rows)
			}
			if !strings.Contains(consoleSection(t, page, "recent-sessions"), "还没有结束的会话。") {
				t.Error("the resumed session was recorded as ended")
			}
		})
	}
}

func TestExpiredOfflineSessionRejectsLateClaimsFromBothEndpoints(t *testing.T) {
	s := newTestSignaling(turnConfig{})
	s.offlineSessionTimeout = 20 * time.Millisecond
	server := serveConsole(t, s)
	hostDevice := device{Role: roleHost, InstallationID: "host-1", Name: "Mac mini", Online: true}
	controllerDevice := device{Role: roleController, InstallationID: "controller-1", Name: "MacBook", Online: true}
	host, controller, id := startAnsweredResumableSession(t, server, hostDevice, controllerDevice)
	host.CloseNow()
	controller.CloseNow()
	waitForAdminPage(t, server, `data-ended>`)

	ended := sessionEnded{envelope: envelope{Type: typeSessionEnded}, SessionID: id, Reason: reasonNetworkInterrupted}
	controller = dialPeer(t, server)
	registerResumable(t, controller, typeRegisterController, controllerDevice.InstallationID, controllerDevice.Name,
		id, hostDevice.InstallationID)
	expect(t, controller, ended)
	offlineHost := hostDevice
	offlineHost.Online = false
	expectDeviceList(t, controller, controllerDevice, offlineHost)

	host = dialPeer(t, server)
	registerResumable(t, host, typeRegisterHost, hostDevice.InstallationID, hostDevice.Name, id, controllerDevice.InstallationID)
	expect(t, host, ended)
	expectDeviceList(t, controller, controllerDevice, hostDevice)
	page := readAdminPage(t, server)
	if rows := adminSessionRows(t, page); len(rows) != 0 {
		t.Errorf("matching late claims restored the expired session: %v", rows)
	}
	if recent := consoleSection(t, page, "recent-sessions"); strings.Count(recent, `data-ended>`) != 1 {
		t.Errorf("late claims changed the ended-session history: %s", recent)
	}
	if newID := startSession(t, host, controller); newID == id {
		t.Error("a new session reused the expired ID")
	}
}

func TestBothOfflineBeforeInputConfirmationKeepsSessionForResume(t *testing.T) {
	server := serveConsole(t, newTestSignaling(turnConfig{}))
	hostDevice := device{Role: roleHost, InstallationID: "host-1", Name: "Mac mini", Online: true}
	controllerDevice := device{Role: roleController, InstallationID: "controller-1", Name: "MacBook", Online: true}
	host, controller, id := startAnsweredResumableSession(t, server, hostDevice, controllerDevice)
	rows := adminSessionRows(t, readAdminPage(t, server))
	if len(rows) != 1 {
		t.Fatalf("want one current session, got %v", rows)
	}
	started := rows[0].startedAt
	updates := openAdminUpdates(t, server)
	revision := readAdminRevision(t, updates)

	controller.CloseNow()
	expect(t, host, inputChannelProbe{envelope: envelope{Type: typeInputChannelProbe}, SessionID: id})
	revision, _ = expectAdminUpdate(t, server, updates, revision)
	host.CloseNow()
	revision, page := expectAdminUpdate(t, server, updates, revision)
	if rows := adminSessionRows(t, page); len(rows) != 1 {
		t.Fatalf("the answered session should remain current while both endpoints are offline, got %v", rows)
	}

	// The host could use the input channel before either readiness message reached Go.
	host = dialPeer(t, server)
	registerResumable(t, host, typeRegisterHost, hostDevice.InstallationID, hostDevice.Name, id, controllerDevice.InstallationID)
	_, page = expectAdminUpdate(t, server, updates, revision)
	rows = adminSessionRows(t, page)
	if len(rows) != 1 || !rows[0].startedAt.Equal(started) {
		t.Fatalf("the returning host should keep the original session starting %s, got %v", started, rows)
	}
}

func TestSignalingRecoveryKeepsEstablishedSession(t *testing.T) {
	for _, restart := range []bool{false, true} {
		name := "socket loss"
		if restart {
			name = "service restart"
		}
		t.Run(name, func(t *testing.T) {
			dir := t.TempDir()
			boot := func() (*signaling, *httptest.Server) {
				service := newTestSignaling(turnConfig{})
				if restart {
					if err := service.loadDeviceRegistry(dir); err != nil {
						t.Fatal(err)
					}
				}
				server := serveConsole(t, service)
				t.Cleanup(func() {
					server.Close()
				})
				return service, server
			}
			service, server := boot()
			hostDevice := device{Role: roleHost, InstallationID: "host-1", Name: "Mac mini", Online: true}
			controllerDevice := device{Role: roleController, InstallationID: "controller-1", Name: "MacBook", Online: true}
			host, controller, id := startResumableSession(t, server, hostDevice, controllerDevice)
			offline := hostDevice
			offline.Online = false
			if restart {
				if err := service.saveDeviceRegistryOnShutdown(); err != nil {
					t.Fatal(err)
				}
			}
			host.CloseNow()
			if restart {
				controller.CloseNow()
				server.Close()
				service, server = boot()
				controller = dialPeer(t, server)
				send(t, controller, map[string]any{
					"type": typeRegisterController, "name": "MacBook", "installationId": "controller-1", "deviceCredential": testCredential(roleController, "controller-1"),
					"sessionResume": map[string]any{"sessionId": id, "peerInstallationId": "host-1", "elapsedSeconds": 120},
				})
			}
			expectDeviceList(t, controller, controllerDevice, offline)
			host = dialPeer(t, server)
			send(t, host, map[string]any{
				"type": typeRegisterHost, "name": "Mac mini", "installationId": "host-1", "deviceCredential": testCredential(roleHost, "host-1"),
				"sessionResume": map[string]any{"sessionId": id, "peerInstallationId": "controller-1", "elapsedSeconds": 120},
			})
			expectDeviceList(t, controller, controllerDevice, hostDevice)
			page := readAdminPage(t, server)
			expectAdminRow(t, page, hostDevice.Name, "主机", "在线")
			expectAdminRow(t, page, controllerDevice.Name, "控制端", "在线")
			if restart && !regexp.MustCompile(`data-elapsed="12[0-5]"`).MatchString(page) {
				t.Fatal("admin console lost the session's elapsed time on restart")
			}

			requestSession(t, controller)
			expect(t, controller, sessionRejected{envelope: envelope{Type: typeSessionRejected}, Reason: reasonHostBusy})
			ended := sessionEnded{envelope: envelope{Type: typeSessionEnded}, SessionID: id, Reason: reasonPeerEnded}
			send(t, controller, ended)
			expect(t, host, ended)
			newID := startSession(t, host, controller)
			if newID == id {
				t.Fatal("ended session ID was reused")
			}
			if err := service.saveDeviceRegistryOnShutdown(); err != nil {
				t.Fatal(err)
			}
		})
	}
}

func TestUnconfirmedSessionStillEndsOnSocketLoss(t *testing.T) {
	for _, answered := range []bool{false, true} {
		name := "before answer"
		if answered {
			name = "after answer"
		}
		t.Run(name, func(t *testing.T) { testUnconfirmedSessionSocketLoss(t, answered) })
	}
}

func testUnconfirmedSessionSocketLoss(t *testing.T, answered bool) {
	t.Helper()
	server := httptest.NewServer(newSignalingHandler())
	t.Cleanup(server.Close)
	host, controller := dialPeer(t, server), dialPeer(t, server)
	registerResumable(t, controller, typeRegisterController, "controller-1", "MacBook", "", "")
	receive[deviceList](t, controller)
	registerResumable(t, host, typeRegisterHost, "host-1", "Mac mini", "", "")
	receive[deviceList](t, controller)
	id := startSession(t, host, controller)
	if answered {
		answer := sessionDescription{envelope: envelope{Type: typeAnswer}, SessionID: id, SDP: "answer"}
		send(t, controller, answer)
		expect(t, host, answer)
	}
	controller.CloseNow()
	if answered {
		expect(t, host, inputChannelProbe{envelope: envelope{Type: typeInputChannelProbe}, SessionID: id})
		closed := false
		send(t, host, inputChannelReady{envelope: envelope{Type: typeInputChannelReady}, SessionID: id, Open: &closed})
	}
	expect(t, host, interruptedSession(id))
	controller = dialPeer(t, server)
	registerResumable(t, controller, typeRegisterController, "controller-1", "MacBook", "", "")
	receive[deviceList](t, controller)
	startSession(t, host, controller)
}

func TestOpenInputSurvivesLossBeforeTheControllerConfirmation(t *testing.T) {
	server := httptest.NewServer(newSignalingHandler())
	t.Cleanup(server.Close)
	host, controller := dialPeer(t, server), dialPeer(t, server)
	registerResumable(t, controller, typeRegisterController, "controller-1", "MacBook", "", "")
	receive[deviceList](t, controller)
	registerResumable(t, host, typeRegisterHost, "host-1", "Mac mini", "", "")
	receive[deviceList](t, controller)
	id := startSession(t, host, controller)
	answer := sessionDescription{envelope: envelope{Type: typeAnswer}, SessionID: id, SDP: "answer"}
	send(t, controller, answer)
	expect(t, host, answer)
	controller.CloseNow()

	expect(t, host, map[string]any{"type": "inputChannelProbe", "sessionId": id})
	// The surviving socket may stall while the P2P input remains usable.
	time.Sleep(1100 * time.Millisecond)
	send(t, host, map[string]any{"type": "inputChannelReady", "sessionId": id})
	controller = dialPeer(t, server)
	registerResumable(t, controller, typeRegisterController, "controller-1", "MacBook", id, "host-1")
	receive[deviceList](t, controller)
	requestSession(t, controller)
	expect(t, controller, sessionRejected{envelope: envelope{Type: typeSessionRejected}, Reason: reasonHostBusy})
	ended := sessionEnded{envelope: envelope{Type: typeSessionEnded}, SessionID: id, Reason: reasonPeerEnded}
	send(t, controller, ended)
	expect(t, host, ended)
}

func TestDelayedRegistrationCannotReplaceRecoveredSignaling(t *testing.T) {
	server := httptest.NewServer(newSignalingHandler())
	t.Cleanup(server.Close)
	hostDevice := device{Role: roleHost, InstallationID: "host-1", Name: "Mac mini", Online: true}
	controllerDevice := device{Role: roleController, InstallationID: "controller-1", Name: "MacBook", Online: true}
	host, original, id := startResumableSession(t, server, hostDevice, controllerDevice)
	original.CloseNow()

	delayed := dialPeer(t, server)
	current := dialPeer(t, server)
	registerResumable(t, current, typeRegisterController, "controller-1", "MacBook", id, "host-1")
	expectDeviceList(t, current, controllerDevice, hostDevice)
	registerResumable(t, delayed, typeRegisterController, "controller-1", "MacBook", id, "host-1")
	expectReplacementClose(t, delayed)

	// The current socket still owns the original session and can end it.
	ended := sessionEnded{envelope: envelope{Type: typeSessionEnded}, SessionID: id, Reason: reasonPeerEnded}
	send(t, current, ended)
	expect(t, host, ended)
	nextID := startSession(t, host, current)

	// A genuinely newer installation connection still replaces the current one.
	duplicate := dialPeer(t, server)
	registerResumable(t, duplicate, typeRegisterController, "controller-1", "MacBook", "", "")
	expectDeviceList(t, duplicate, controllerDevice, hostDevice)
	expectReplacementClose(t, current)
	expect(t, host, interruptedSession(nextID))
}

func TestRegistrationDeliversAllRetainedSessionEnds(t *testing.T) {
	defer runtime.GOMAXPROCS(runtime.GOMAXPROCS(1))
	server := httptest.NewServer(newSignalingHandler())
	t.Cleanup(server.Close)
	host := dialPeer(t, server)
	registerResumable(t, host, typeRegisterHost, "host-1", "Mac mini", "", "")
	want := make(map[string]bool)
	const count = 40
	for i := range count {
		id := fmt.Sprintf("session-%d", i)
		controller := dialPeer(t, server)
		installationID := fmt.Sprintf("controller-%d", i)
		send(t, controller, map[string]any{
			"type": typeRegisterController, "name": "MacBook", "installationId": installationID,
			"deviceCredential": testCredential(roleController, installationID),
			"sessionResume":    map[string]any{"sessionId": id, "peerInstallationId": "host-1", "endReason": reasonPeerEnded},
		})
		expect(t, host, sessionEnded{envelope: envelope{Type: typeSessionEnded}, SessionID: id, Reason: reasonPeerEnded})
		receive[deviceList](t, controller)
		controller.CloseNow()
		want[id] = true
	}
	host = dialPeer(t, server)
	registerResumable(t, host, typeRegisterHost, "host-1", "Mac mini", "", "")
	for range count {
		message := receive[sessionEnded](t, host)
		if !want[message.SessionID] || message.Reason != reasonPeerEnded {
			t.Fatalf("unexpected session end: %+v", message)
		}
		delete(want, message.SessionID)
	}
	controller := dialPeer(t, server)
	registerResumable(t, controller, typeRegisterController, "returning-controller", "MacBook", "", "")
	receive[deviceList](t, controller)
	startSession(t, host, controller)
}

func expectReplacementClose(t *testing.T, socket *websocket.Conn) {
	t.Helper()
	ctx, cancel := context.WithTimeout(t.Context(), time.Second)
	defer cancel()
	_, data, err := socket.Read(ctx)
	if code := websocket.CloseStatus(err); code != replacedInstallation {
		t.Fatalf("wanted close %d, got %d (%v; message %s)", replacedInstallation, code, err, data)
	}
}

func TestEndWhileSignalingDetachedIsDeliveredOnRegistration(t *testing.T) {
	server := httptest.NewServer(newSignalingHandler())
	t.Cleanup(server.Close)
	hostDevice := device{Role: roleHost, InstallationID: "host-1", Name: "Mac mini", Online: true}
	controllerDevice := device{Role: roleController, InstallationID: "controller-1", Name: "MacBook", Online: true}
	host, controller, id := startResumableSession(t, server, hostDevice, controllerDevice)
	host.CloseNow()
	offline := hostDevice
	offline.Online = false
	expectDeviceList(t, controller, controllerDevice, offline)

	ended := sessionEnded{envelope: envelope{Type: typeSessionEnded}, SessionID: id, Reason: reasonPeerEnded}
	send(t, controller, ended)
	requestSession(t, controller)
	expect(t, controller, sessionRejected{envelope: envelope{Type: typeSessionRejected}, Reason: reasonHostDisconnected})

	host = dialPeer(t, server)
	// The peer already closed the input channel while this WebSocket was down.
	registerResumable(t, host, typeRegisterHost, "host-1", "Mac mini", "", "")
	expect(t, host, ended)
	expectDeviceList(t, controller, controllerDevice, hostDevice)
	startSession(t, host, controller)
}

func TestExplicitEndCanFollowTheOtherPeersInterruption(t *testing.T) {
	server := httptest.NewServer(newSignalingHandler())
	t.Cleanup(server.Close)
	hostDevice := device{Role: roleHost, InstallationID: "host-1", Name: "Mac mini", Online: true}
	controllerDevice := device{Role: roleController, InstallationID: "controller-1", Name: "MacBook", Online: true}
	host, controller, id := startResumableSession(t, server, hostDevice, controllerDevice)

	interrupted := sessionEnded{envelope: envelope{Type: typeSessionEnded}, SessionID: id, Reason: reasonNetworkInterrupted}
	ended := sessionEnded{envelope: envelope{Type: typeSessionEnded}, SessionID: id, Reason: reasonPeerEnded}
	send(t, host, interrupted)
	expect(t, controller, interrupted)
	send(t, controller, ended)
	expect(t, host, ended)

	// A duplicate on the same socket must not add a second notification.
	send(t, controller, ended)
	nextID := startSession(t, host, controller)
	send(t, controller, ended)
	answer := sessionDescription{envelope: envelope{Type: typeAnswer}, SessionID: nextID, SDP: "next answer"}
	send(t, controller, answer)
	expect(t, host, answer)
}

func TestSharedDisplayChangeCanFollowTheControllersEmptyRegistration(t *testing.T) {
	server := httptest.NewServer(newSignalingHandler())
	t.Cleanup(server.Close)
	hostDevice := device{Role: roleHost, InstallationID: "host-1", Name: "Mac mini", Online: true}
	controllerDevice := device{Role: roleController, InstallationID: "controller-1", Name: "MacBook", Online: true}
	host, controller, id := startResumableSession(t, server, hostDevice, controllerDevice)
	controller.CloseNow()

	// WebRTC closes before the controller re-registers, so it no longer claims
	// an open channel. The host's explicit reason is still in flight.
	controller = dialPeer(t, server)
	registerResumable(t, controller, typeRegisterController, "controller-1", "MacBook", "", "")
	expect(t, host, interruptedSession(id))
	expectDeviceList(t, controller, controllerDevice, hostDevice)

	ended := sessionEnded{envelope: envelope{Type: typeSessionEnded}, SessionID: id, Reason: reasonSharedDisplayChanged}
	send(t, host, ended)
	expect(t, controller, ended)
	send(t, host, ended)
	nextID := startSession(t, host, controller)
	send(t, host, ended)
	offer := sessionDescription{envelope: envelope{Type: typeOffer}, SessionID: nextID, SDP: "next offer"}
	send(t, host, offer)
	expect(t, controller, offer)
}

func TestSharedDisplayChangeSurvivesEmptyRegistrationAfterServiceRestart(t *testing.T) {
	server := httptest.NewServer(newSignalingHandler())
	t.Cleanup(server.Close)
	host, controller := dialPeer(t, server), dialPeer(t, server)
	const id = "open-before-restart"
	registerResumable(t, host, typeRegisterHost, "host-1", "Mac mini", id, "controller-1")
	registerResumable(t, controller, typeRegisterController, "controller-1", "MacBook", "", "")
	for list := receive[deviceList](t, controller); len(list.Devices) != 2; list = receive[deviceList](t, controller) {
	}
	expect(t, host, interruptedSession(id))
	retryID := startSession(t, host, controller)
	send(t, controller, interruptedSession(retryID))
	expect(t, host, interruptedSession(retryID))

	ended := sessionEnded{envelope: envelope{Type: typeSessionEnded}, SessionID: id, Reason: reasonSharedDisplayChanged}
	send(t, host, ended)
	expect(t, controller, ended)
}

func TestFreshServiceRejectsUncorroboratedSession(t *testing.T) {
	server := httptest.NewServer(newSignalingHandler())
	t.Cleanup(server.Close)
	host, controller := dialPeer(t, server), dialPeer(t, server)
	// The host claims an open channel. The controller has already lost that peer.
	registerResumable(t, host, typeRegisterHost, "host-1", "Mac mini", "old", "controller-1")
	registerResumable(t, controller, typeRegisterController, "controller-1", "MacBook", "", "")
	for list := receive[deviceList](t, controller); len(list.Devices) != 2; list = receive[deviceList](t, controller) {
	}
	expect(t, host, sessionEnded{
		envelope: envelope{Type: typeSessionEnded}, SessionID: "old", Reason: reasonNetworkInterrupted,
	})
	startSession(t, host, controller)
}

func TestHostCanEndSessionWhileItsOwnSignalingIsOffline(t *testing.T) {
	for _, restart := range []bool{false, true} {
		name := "host socket loss"
		if restart {
			name = "service restart"
		}
		t.Run(name, func(t *testing.T) {
			server := serveConsole(t, newTestSignaling(turnConfig{}))
			t.Cleanup(server.Close)
			hostDevice := device{Role: roleHost, InstallationID: "host-1", Name: "Mac mini", Online: true}
			controllerDevice := device{Role: roleController, InstallationID: "controller-1", Name: "MacBook", Online: true}
			host, controller, id := startResumableSession(t, server, hostDevice, controllerDevice)
			host.CloseNow()
			if restart {
				controller.CloseNow()
				server = serveConsole(t, newTestSignaling(turnConfig{}))
				t.Cleanup(server.Close)
			} else {
				offline := hostDevice
				offline.Online = false
				expectDeviceList(t, controller, controllerDevice, offline)
			}
			host = dialPeer(t, server)
			send(t, host, map[string]any{
				"type": typeRegisterHost, "name": "Mac mini", "installationId": "host-1", "deviceCredential": testCredential(roleHost, "host-1"),
				"sessionResume": map[string]any{"sessionId": id, "peerInstallationId": "controller-1", "endReason": reasonPeerEnded},
			})
			if restart {
				waitForAdminPage(t, server, hostDevice.Name)
				controller = dialPeer(t, server)
				// Media may already have failed while the Go service was down.
				registerResumable(t, controller, typeRegisterController, "controller-1", "MacBook", "", "")
			}
			expect(t, controller, sessionEnded{envelope: envelope{Type: typeSessionEnded}, SessionID: id, Reason: reasonPeerEnded})
			expectDeviceList(t, controller, controllerDevice, hostDevice)
			startSession(t, host, controller)
		})
	}
}

func TestLateEndReportSurvivesANewSessionWithAnotherController(t *testing.T) {
	server := httptest.NewServer(newSignalingHandler())
	t.Cleanup(server.Close)
	host, original, replacement := dialPeer(t, server), dialPeer(t, server), dialPeer(t, server)
	registerResumable(t, replacement, typeRegisterController, "controller-2", "Second MacBook", "", "")
	receive[deviceList](t, replacement)
	send(t, host, map[string]any{
		"type": typeRegisterHost, "name": "Mac mini", "installationId": "host-1", "deviceCredential": testCredential(roleHost, "host-1"),
		"sessionResume": map[string]any{"sessionId": "old", "peerInstallationId": "controller-1", "endReason": reasonPeerEnded},
	})
	receive[deviceList](t, replacement)
	startSession(t, host, replacement)

	registerResumable(t, original, typeRegisterController, "controller-1", "MacBook", "old", "host-1")
	expect(t, original, sessionEnded{envelope: envelope{Type: typeSessionEnded}, SessionID: "old", Reason: reasonPeerEnded})
	receive[deviceList](t, original)
	requestSession(t, original)
	expect(t, original, sessionRejected{envelope: envelope{Type: typeSessionRejected}, Reason: reasonHostBusy})
}

// After a restart the controller may claim the old session while the host,
// whose input already closed, re-registers with no claim. Go then records the
// provisional interruption in the host's own name, and the host's explicit
// reason must still replace it.
func TestSharedDisplayChangeFollowsTheHostsOwnInterruptionAfterServiceRestart(t *testing.T) {
	for _, test := range []struct {
		name      string
		hostFirst bool
		retrying  bool
	}{
		{name: "controller registers first"},
		{name: "host registers first", hostFirst: true},
		{name: "controller is retrying", retrying: true},
	} {
		t.Run(test.name, func(t *testing.T) {
			server := serveConsole(t, newTestSignaling(turnConfig{}))
			t.Cleanup(server.Close)
			hostDevice := device{Role: roleHost, InstallationID: "host-1", Name: "Mac mini", Online: true}
			controllerDevice := device{Role: roleController, InstallationID: "controller-1", Name: "MacBook", Online: true}
			host, controller := dialPeer(t, server), dialPeer(t, server)
			const id = "open-before-restart"
			if test.hostFirst {
				registerResumable(t, host, typeRegisterHost, "host-1", "Mac mini", "", "")
				waitForAdminPage(t, server, hostDevice.Name)
				registerResumable(t, controller, typeRegisterController, "controller-1", "MacBook", id, "host-1")
			} else {
				registerResumable(t, controller, typeRegisterController, "controller-1", "MacBook", id, "host-1")
				expectDeviceList(t, controller, controllerDevice)
				registerResumable(t, host, typeRegisterHost, "host-1", "Mac mini", "", "")
			}
			expect(t, controller, interruptedSession(id))
			expectDeviceList(t, controller, controllerDevice, hostDevice)
			nextID := ""
			if test.retrying {
				nextID = startSession(t, host, controller)
			}

			ended := sessionEnded{envelope: envelope{Type: typeSessionEnded}, SessionID: id, Reason: reasonSharedDisplayChanged}
			send(t, host, ended)
			expect(t, controller, ended)
			// A duplicate must not reach the controller a second time.
			send(t, host, ended)
			if !test.retrying {
				nextID = startSession(t, host, controller)
			}
			offer := sessionDescription{envelope: envelope{Type: typeOffer}, SessionID: nextID, SDP: "next offer"}
			send(t, host, offer)
			expect(t, controller, offer)
		})
	}
}

// Once the replacement's input channel opens, the original session's reason
// no longer applies, so Go stops forwarding it.
func TestLateEndOfTheOriginalSessionStopsAfterTheReplacementInputOpens(t *testing.T) {
	server := httptest.NewServer(newSignalingHandler())
	t.Cleanup(server.Close)
	hostDevice := device{Role: roleHost, InstallationID: "host-1", Name: "Mac mini", Online: true}
	controllerDevice := device{Role: roleController, InstallationID: "controller-1", Name: "MacBook", Online: true}
	host, controller := dialPeer(t, server), dialPeer(t, server)
	const id = "open-before-restart"
	registerResumable(t, controller, typeRegisterController, "controller-1", "MacBook", id, "host-1")
	expectDeviceList(t, controller, controllerDevice)
	registerResumable(t, host, typeRegisterHost, "host-1", "Mac mini", "", "")
	expect(t, controller, interruptedSession(id))
	expectDeviceList(t, controller, controllerDevice, hostDevice)
	replacementID := startSession(t, host, controller)
	send(t, controller, inputChannelReady{envelope: envelope{Type: typeInputChannelReady}, SessionID: replacementID})
	// The answer follows the confirmation on the same socket, so Go has handled both.
	answer := sessionDescription{envelope: envelope{Type: typeAnswer}, SessionID: replacementID, SDP: "replacement answer"}
	send(t, controller, answer)
	expect(t, host, answer)

	send(t, host, sessionEnded{envelope: envelope{Type: typeSessionEnded}, SessionID: id, Reason: reasonSharedDisplayChanged})
	offer := sessionDescription{envelope: envelope{Type: typeOffer}, SessionID: replacementID, SDP: "replacement offer"}
	send(t, host, offer)
	expect(t, controller, offer)
}

func waitForAdminPage(t *testing.T, server *httptest.Server, text string) {
	t.Helper()
	deadline := time.Now().Add(5 * time.Second)
	for !strings.Contains(readAdminPage(t, server), text) {
		if time.Now().After(deadline) {
			t.Fatalf("admin page never showed %q", text)
		}
		time.Sleep(10 * time.Millisecond)
	}
}
