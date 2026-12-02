package main

import (
	"net/http/httptest"
	"testing"
)

func TestRelayFailureReasonsReachThePeer(t *testing.T) {
	for _, reason := range []disconnectReason{reasonRelayNotConfigured, reasonRelayUnreachable} {
		for _, sender := range []deviceRole{roleHost, roleController} {
			t.Run(string(sender)+"/"+string(reason), func(t *testing.T) {
				server := httptest.NewServer(newSignalingHandler())
				t.Cleanup(server.Close)
				host, controller := dialPeer(t, server), dialPeer(t, server)
				registerPeer(t, controller, typeRegisterController, "controller-1", "MacBook")
				receive[deviceList](t, controller)
				registerPeer(t, host, typeRegisterHost, "host-1", "Mac mini")
				receive[deviceList](t, controller)
				id := startSession(t, host, controller)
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

func TestRelayFailureReportedOnRegistrationIsForwarded(t *testing.T) {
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
		"protocolVersion": 2, "sessionResume": map[string]any{},
	})
	receive[deviceList](t, controller)

	host = dialPeer(t, server)
	send(t, host, map[string]any{
		"type": typeRegisterHost, "name": "Mac mini", "installationId": "host-1", "deviceCredential": testCredential(roleHost, "host-1"), "protocolVersion": 2,
		"sessionResume": map[string]any{"sessionId": id, "peerInstallationId": "controller-1", "endReason": reasonRelayUnreachable},
	})
	expect(t, controller, sessionEnded{envelope: envelope{Type: typeSessionEnded}, SessionID: id, Reason: reasonRelayUnreachable})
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
			retryEnded := sessionEnded{envelope: envelope{Type: typeSessionEnded}, SessionID: retryID, Reason: reason}
			send(t, controller, retryEnded)
			expect(t, host, retryEnded)

			ended := sessionEnded{envelope: envelope{Type: typeSessionEnded}, SessionID: id, Reason: reasonSharedDisplayChanged}
			send(t, host, ended)
			expect(t, controller, ended)
		})
	}
}
