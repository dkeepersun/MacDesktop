package main

import (
	"net/http/httptest"
	"strconv"
	"testing"

	"github.com/coder/websocket"
)

// registerVersioned registers like an App of the given protocol version (DKS-257, DKS-273).
func registerVersioned(t *testing.T, socket *websocket.Conn, kind messageType, id, name string, version int) {
	t.Helper()
	send(t, socket, registration{
		envelope: envelope{Type: kind}, Name: name, InstallationID: id, ProtocolVersion: version, AppVersion: "0.2",
		DeviceCredential: testCredential(registrationRole(kind), id),
	})
}

// startVersionedSession registers both devices with the given protocol versions and starts a session.
func startVersionedSession(t *testing.T, hostVersion, controllerVersion int) (*websocket.Conn, *websocket.Conn, string) {
	t.Helper()
	server := httptest.NewServer(newSignalingHandler())
	t.Cleanup(server.Close)
	host, controller := dialPeer(t, server), dialPeer(t, server)
	registerVersioned(t, controller, typeRegisterController, "controller-1", "MacBook", controllerVersion)
	receive[deviceList](t, controller)
	registerVersioned(t, host, typeRegisterHost, "host-1", "Mac mini", hostVersion)
	receive[deviceList](t, controller)
	return host, controller, startSession(t, host, controller)
}

func TestSessionStartAnnouncesTheServiceProtocolVersion(t *testing.T) {
	server := httptest.NewServer(newSignalingHandler())
	t.Cleanup(server.Close)
	host, controller := dialPeer(t, server), dialPeer(t, server)
	registerVersioned(t, controller, typeRegisterController, "controller-1", "MacBook", 1)
	receive[deviceList](t, controller)
	registerVersioned(t, host, typeRegisterHost, "host-1", "Mac mini", 1)
	receive[deviceList](t, controller)
	requestSession(t, controller)
	// Apps send the relay reasons only to a Go service that announces protocol 2 or later.
	for _, peer := range []*websocket.Conn{controller, host} {
		if started := receive[sessionStarted](t, peer); started.ProtocolVersion != 2 {
			t.Fatalf("session start protocol version = %d; want 2", started.ProtocolVersion)
		}
	}
}

func TestRelayFailureReasonsReachPeersThatKnowThem(t *testing.T) {
	for _, reason := range []disconnectReason{reasonRelayNotConfigured, reasonRelayUnreachable} {
		for _, sender := range []deviceRole{roleHost, roleController} {
			t.Run(string(sender)+"/"+string(reason), func(t *testing.T) {
				host, controller, id := startVersionedSession(t, 2, 2)
				from, to := host, controller
				if sender == roleController {
					from, to = controller, host
				}
				ended := sessionEnded{envelope: envelope{Type: typeSessionEnded}, SessionID: id, Reason: reason}
				send(t, from, ended)
				expect(t, to, ended)
				// The session is over: the host takes the next request.
				startSession(t, host, controller)
			})
		}
	}
}

func TestRelayFailureReasonsReachOlderPeersAsNetworkInterrupted(t *testing.T) {
	for _, version := range []int{0, 1} {
		for _, sender := range []deviceRole{roleHost, roleController} {
			t.Run(string(sender)+"/protocol "+strconv.Itoa(version), func(t *testing.T) {
				hostVersion, controllerVersion := 2, version
				if sender == roleController {
					hostVersion, controllerVersion = version, 2
				}
				host, controller, id := startVersionedSession(t, hostVersion, controllerVersion)
				from, to := host, controller
				if sender == roleController {
					from, to = controller, host
				}
				send(t, from, sessionEnded{envelope: envelope{Type: typeSessionEnded}, SessionID: id, Reason: reasonRelayUnreachable})
				// An App before protocol 2 would show 「其他原因」 or, before DKS-257, fail to decode it.
				expect(t, to, interruptedSession(id))
			})
		}
	}
}

func TestRelayFailureReportedOnRegistrationIsForwarded(t *testing.T) {
	for _, version := range []int{1, 2} {
		t.Run("controller protocol "+strconv.Itoa(version), func(t *testing.T) {
			server := httptest.NewServer(newSignalingHandler())
			t.Cleanup(server.Close)
			hostDevice := device{Role: roleHost, InstallationID: "host-1", Name: "Mac mini", Online: true}
			controllerDevice := device{Role: roleController, InstallationID: "controller-1", Name: "MacBook", Online: true}
			host, controller, id := startResumableSession(t, server, hostDevice, controllerDevice)
			host.CloseNow()
			offline := hostDevice
			offline.Online = false
			expectDeviceList(t, controller, controllerDevice, offline)
			controller.CloseNow()
			controller = dialPeer(t, server)
			send(t, controller, map[string]any{
				"type": typeRegisterController, "name": "MacBook", "installationId": "controller-1", "deviceCredential": testCredential(roleController, "controller-1"),
				"protocolVersion": version, "sessionResume": map[string]any{},
			})
			receive[deviceList](t, controller)

			host = dialPeer(t, server)
			send(t, host, map[string]any{
				"type": typeRegisterHost, "name": "Mac mini", "installationId": "host-1", "deviceCredential": testCredential(roleHost, "host-1"), "protocolVersion": 2,
				"sessionResume": map[string]any{"sessionId": id, "peerInstallationId": "controller-1", "endReason": reasonRelayUnreachable},
			})
			want := reasonRelayUnreachable
			if version < 2 {
				want = reasonNetworkInterrupted
			}
			expect(t, controller, sessionEnded{envelope: envelope{Type: typeSessionEnded}, SessionID: id, Reason: want})
		})
	}
}

// A retry that fails on the relay is as provisional as one that fails with
// networkInterrupted: the original explicit reason still reaches the controller.
func TestExplicitReasonFollowsARetryThatFailedOnTheRelay(t *testing.T) {
	for _, reason := range []disconnectReason{reasonNetworkInterrupted, reasonRelayUnreachable, reasonRelayNotConfigured} {
		t.Run(string(reason), func(t *testing.T) {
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
			send(t, controller, sessionEnded{envelope: envelope{Type: typeSessionEnded}, SessionID: retryID, Reason: reason})
			expect(t, host, interruptedSession(retryID))

			ended := sessionEnded{envelope: envelope{Type: typeSessionEnded}, SessionID: id, Reason: reasonSharedDisplayChanged}
			send(t, host, ended)
			expect(t, controller, ended)
		})
	}
}
