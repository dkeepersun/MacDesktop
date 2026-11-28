package main

import (
	"net/http/httptest"
	"regexp"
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
	send(t, socket, map[string]any{"type": kind, "name": name, "installationId": id, "sessionResume": resume})
}

func startResumableSession(t *testing.T, server *httptest.Server, hostDevice, controllerDevice device) (*websocket.Conn, *websocket.Conn, string) {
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

func TestSignalingRecoveryKeepsEstablishedSession(t *testing.T) {
	for _, restart := range []bool{false, true} {
		name := "socket loss"
		if restart {
			name = "service restart"
		}
		t.Run(name, func(t *testing.T) {
			server := httptest.NewServer(newSignalingHandler(""))
			t.Cleanup(server.Close)
			hostDevice := device{Role: roleHost, InstallationID: "host-1", Name: "Mac mini", Online: true}
			controllerDevice := device{Role: roleController, InstallationID: "controller-1", Name: "MacBook", Online: true}
			host, controller, id := startResumableSession(t, server, hostDevice, controllerDevice)
			host.CloseNow()
			if restart {
				controller.CloseNow()
				server = httptest.NewServer(newSignalingHandler(""))
				t.Cleanup(server.Close)
				controller = dialPeer(t, server)
				send(t, controller, map[string]any{
					"type": typeRegisterController, "name": "MacBook", "installationId": "controller-1",
					"sessionResume": map[string]any{"sessionId": id, "peerInstallationId": "host-1", "elapsedSeconds": 120},
				})
				expectDeviceList(t, controller, controllerDevice)
			} else {
				offline := hostDevice
				offline.Online = false
				expectDeviceList(t, controller, controllerDevice, offline)
			}
			host = dialPeer(t, server)
			send(t, host, map[string]any{
				"type": typeRegisterHost, "name": "Mac mini", "installationId": "host-1",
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
		})
	}
}

func TestUnconfirmedSessionStillEndsOnSocketLoss(t *testing.T) {
	server := httptest.NewServer(newSignalingHandler(""))
	t.Cleanup(server.Close)
	host, controller := dialPeer(t, server), dialPeer(t, server)
	registerResumable(t, controller, typeRegisterController, "controller-1", "MacBook", "", "")
	receive[deviceList](t, controller)
	registerResumable(t, host, typeRegisterHost, "host-1", "Mac mini", "", "")
	receive[deviceList](t, controller)
	id := startSession(t, host, controller)
	host.CloseNow()
	expect(t, controller, sessionEnded{envelope: envelope{Type: typeSessionEnded}, SessionID: id, Reason: reasonNetworkInterrupted})
}

func TestEndWhileSignalingDetachedIsDeliveredOnRegistration(t *testing.T) {
	server := httptest.NewServer(newSignalingHandler(""))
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
	server := httptest.NewServer(newSignalingHandler(""))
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

func TestFreshServiceRejectsUncorroboratedSession(t *testing.T) {
	server := httptest.NewServer(newSignalingHandler(""))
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
			server := httptest.NewServer(newSignalingHandler(""))
			t.Cleanup(server.Close)
			hostDevice := device{Role: roleHost, InstallationID: "host-1", Name: "Mac mini", Online: true}
			controllerDevice := device{Role: roleController, InstallationID: "controller-1", Name: "MacBook", Online: true}
			host, controller, id := startResumableSession(t, server, hostDevice, controllerDevice)
			host.CloseNow()
			if restart {
				controller.CloseNow()
				server = httptest.NewServer(newSignalingHandler(""))
				t.Cleanup(server.Close)
			} else {
				offline := hostDevice
				offline.Online = false
				expectDeviceList(t, controller, controllerDevice, offline)
			}
			host = dialPeer(t, server)
			send(t, host, map[string]any{
				"type": typeRegisterHost, "name": "Mac mini", "installationId": "host-1",
				"sessionResume": map[string]any{"sessionId": id, "peerInstallationId": "controller-1", "endReason": reasonPeerEnded},
			})
			if restart {
				deadline := time.Now().Add(5 * time.Second)
				for !strings.Contains(readAdminPage(t, server), hostDevice.Name) {
					if time.Now().After(deadline) {
						t.Fatal("host did not finish re-registering")
					}
					time.Sleep(10 * time.Millisecond)
				}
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
	server := httptest.NewServer(newSignalingHandler(""))
	t.Cleanup(server.Close)
	host, original, replacement := dialPeer(t, server), dialPeer(t, server), dialPeer(t, server)
	registerResumable(t, replacement, typeRegisterController, "controller-2", "Second MacBook", "", "")
	receive[deviceList](t, replacement)
	send(t, host, map[string]any{
		"type": typeRegisterHost, "name": "Mac mini", "installationId": "host-1",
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
