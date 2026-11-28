package main

import (
	"net/http/httptest"
	"testing"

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

func TestSignalingRecoveryKeepsEstablishedSession(t *testing.T) {
	for _, restart := range []bool{false, true} {
		name := "socket loss"
		if restart {
			name = "service restart"
		}
		t.Run(name, func(t *testing.T) {
			server := httptest.NewServer(newSignalingHandler(""))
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

			hostDevice := device{Role: roleHost, InstallationID: "host-1", Name: "Mac mini", Online: true}
			controllerDevice := device{Role: roleController, InstallationID: "controller-1", Name: "MacBook", Online: true}
			host.CloseNow()
			if restart {
				controller.CloseNow()
				server = httptest.NewServer(newSignalingHandler(""))
				t.Cleanup(server.Close)
				controller = dialPeer(t, server)
				registerResumable(t, controller, typeRegisterController, "controller-1", "MacBook", id, "host-1")
				expectDeviceList(t, controller, controllerDevice)
			} else {
				offline := hostDevice
				offline.Online = false
				expectDeviceList(t, controller, controllerDevice, offline)
			}
			host = dialPeer(t, server)
			registerResumable(t, host, typeRegisterHost, "host-1", "Mac mini", id, "controller-1")
			expectDeviceList(t, controller, controllerDevice, hostDevice)
			page := readAdminPage(t, server)
			expectAdminRow(t, page, hostDevice.Name, "主机", "在线")
			expectAdminRow(t, page, controllerDevice.Name, "控制端", "在线")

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
	host, controller := dialPeer(t, server), dialPeer(t, server)
	hostDevice := device{Role: roleHost, InstallationID: "host-1", Name: "Mac mini", Online: true}
	controllerDevice := device{Role: roleController, InstallationID: "controller-1", Name: "MacBook", Online: true}
	registerResumable(t, controller, typeRegisterController, "controller-1", "MacBook", "", "")
	expectDeviceList(t, controller, controllerDevice)
	registerResumable(t, host, typeRegisterHost, "host-1", "Mac mini", "", "")
	expectDeviceList(t, controller, controllerDevice, hostDevice)
	id := startSession(t, host, controller)
	answer := sessionDescription{envelope: envelope{Type: typeAnswer}, SessionID: id, SDP: "answer"}
	send(t, controller, answer)
	expect(t, host, answer)
	host.CloseNow()
	offline := hostDevice
	offline.Online = false
	expectDeviceList(t, controller, controllerDevice, offline)

	ended := sessionEnded{envelope: envelope{Type: typeSessionEnded}, SessionID: id, Reason: reasonPeerEnded}
	send(t, controller, ended)
	requestSession(t, controller)
	expect(t, controller, sessionRejected{envelope: envelope{Type: typeSessionRejected}, Reason: reasonHostDisconnected})

	host = dialPeer(t, server)
	registerResumable(t, host, typeRegisterHost, "host-1", "Mac mini", id, "controller-1")
	expect(t, host, ended)
	expectDeviceList(t, controller, controllerDevice, hostDevice)
	startSession(t, host, controller)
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
