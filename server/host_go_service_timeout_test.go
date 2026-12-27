package main

import (
	"context"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/coder/websocket"
)

const hostTimeoutReason = "hostGoServiceTimeout"
const hostTimeoutLabel = "主机连续 10 分钟连不上 Go 服务"

func TestHostGoServiceTimeoutIsShownAfterRegistration(t *testing.T) {
	for _, outage := range []string{"retained session", "controller ended first", "Go service restarted"} {
		t.Run(outage, func(t *testing.T) {
			dir := t.TempDir()
			service := newTestSignaling(turnConfig{})
			if err := service.loadDeviceRegistry(dir); err != nil {
				t.Fatal(err)
			}
			console := serveConsole(t, service)
			hostDevice := device{Role: roleHost, InstallationID: "host-1", Name: "Mac mini", Online: true}
			controllerDevice := device{Role: roleController, InstallationID: "controller-1", Name: "MacBook", Online: true}
			host, controller, id := startResumableSession(t, console, hostDevice, controllerDevice)
			allOffline := func(devices []registeredDeviceSnapshot) bool {
				return !slices.ContainsFunc(devices, func(d registeredDeviceSnapshot) bool { return d.Online })
			}
			defer func() {
				host.CloseNow()
				controller.CloseNow()
				waitForDevices(t, service, allOffline)
			}()
			host.CloseNow()
			offlineHost := hostDevice
			offlineHost.Online = false
			expectDeviceList(t, controller, controllerDevice, offlineHost)

			switch outage {
			case "controller ended first":
				send(t, controller, sessionEnded{envelope: envelope{Type: typeSessionEnded}, SessionID: id, Reason: reasonPeerEnded})
				requestSession(t, controller)
				expect(t, controller, sessionRejected{envelope: envelope{Type: typeSessionRejected}, Reason: reasonHostDisconnected})
			case "Go service restarted":
				controller.CloseNow()
				waitForDevices(t, service, allOffline)
				console.Close()
				service = newTestSignaling(turnConfig{})
				if err := service.loadDeviceRegistry(dir); err != nil {
					t.Fatal(err)
				}
				console = serveConsole(t, service)
				controller = dialPeer(t, console)
				registerResumable(t, controller, typeRegisterController, controllerDevice.InstallationID, controllerDevice.Name, "", "")
				expectDeviceList(t, controller, controllerDevice, offlineHost)
			}

			host = dialPeer(t, console)
			send(t, host, registration{
				envelope: envelope{Type: typeRegisterHost}, Name: hostDevice.Name, InstallationID: hostDevice.InstallationID,
				DeviceCredential: testCredential(roleHost, hostDevice.InstallationID),
				SessionResume: &sessionResume{SessionID: id, PeerInstallationID: controllerDevice.InstallationID,
					EndReason: new(disconnectReason(hostTimeoutReason))},
			})
			want := sessionEnded{envelope: envelope{Type: typeSessionEnded}, SessionID: id, Reason: hostTimeoutReason}
			if got := receiveSkippingDeviceLists[sessionEnded](t, controller); got != want {
				t.Fatalf("controller received %#v; want %#v", got, want)
			}
			recent := consoleSection(t, readAdminPage(t, console), "recent-sessions")
			if count := strings.Count(recent, hostTimeoutLabel); count != 1 {
				t.Fatalf("recent sessions have %d rows with the timeout reason; want one: %s", count, recent)
			}
		})
	}
}

func TestControllerCannotReportHostGoServiceTimeout(t *testing.T) {
	console := serveConsole(t, newTestSignaling(turnConfig{}))
	host, controller := connectTestDevices(t, console.URL)
	id := startSession(t, host, controller)
	send(t, controller, sessionEnded{envelope: envelope{Type: typeSessionEnded}, SessionID: id, Reason: hostTimeoutReason})
	ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
	defer cancel()
	if _, _, err := controller.Read(ctx); websocket.CloseStatus(err) != websocket.StatusPolicyViolation {
		t.Fatalf("controller close = %v; want policy violation", err)
	}
}
