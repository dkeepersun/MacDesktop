package main

import (
	"context"
	"encoding/json"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/coder/websocket"
)

const hostTimeoutReason = "hostGoServiceTimeout"
const hostTimeoutLabel = "主机连续 10 分钟连不上 Go 服务"

func TestHostGoServiceTimeoutIsShownAfterRegistration(t *testing.T) {
	for _, outage := range []string{
		"retained session", "controller ended first", "clean signaling close", "Go service restarted", "receipt write failed",
	} {
		t.Run(outage, func(t *testing.T) {
			dir := t.TempDir()
			service := newTestSignaling(turnConfig{})
			service.events = startEventLog(dir, 100, time.Now)
			t.Cleanup(service.events.close)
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
			if outage == "clean signaling close" {
				if err := host.Close(websocket.StatusNormalClosure, ""); err != nil {
					t.Fatal(err)
				}
				expect(t, controller, sessionEnded{
					envelope: envelope{Type: typeSessionEnded}, SessionID: id, Reason: reasonHostDisconnected,
				})
			} else {
				host.CloseNow()
			}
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
				registerResumable(t, controller, typeRegisterController, controllerDevice.InstallationID,
					controllerDevice.Name, id, hostDevice.InstallationID)
				expectDeviceList(t, controller, controllerDevice, offlineHost)
			}

			report := registration{
				envelope: envelope{Type: typeRegisterHost}, Name: hostDevice.Name, InstallationID: hostDevice.InstallationID,
				DeviceCredential: testCredential(roleHost, hostDevice.InstallationID),
				SessionResume: &sessionResume{SessionID: id, PeerInstallationID: controllerDevice.InstallationID,
					EndReason: new(disconnectReason(hostTimeoutReason))},
			}
			if outage == "receipt write failed" {
				blocked := filepath.Join(dir, hostTimeoutReceiptsFilename)
				if err := os.Mkdir(blocked, 0o700); err != nil {
					t.Fatal(err)
				}
				failed := dialPeer(t, console)
				send(t, failed, report)
				expectCloseReason(t, failed, websocket.StatusInternalError, "could not save device registration")
				if err := os.Remove(blocked); err != nil {
					t.Fatal(err)
				}
			}
			host = dialPeer(t, console)
			send(t, host, report)
			want := sessionEnded{envelope: envelope{Type: typeSessionEnded}, SessionID: id, Reason: hostTimeoutReason}
			if got := receiveSkippingDeviceLists[sessionEnded](t, controller); got != want {
				t.Fatalf("controller received %#v; want %#v", got, want)
			}
			expect(t, host, want)
			page := readAdminPage(t, console)
			recent := consoleSection(t, page, "recent-sessions")
			if count := strings.Count(recent, hostTimeoutLabel); count != 1 {
				t.Fatalf("recent sessions have %d rows with the timeout reason; want one: %s", count, recent)
			}
			if count := strings.Count(page, hostTimeoutLabel); count != 3 {
				t.Fatalf("timeout reason appears %d times; want recent session and both device rows", count)
			}
			if outage == "Go service restarted" {
				// The next registration must replay the timeout even when the earlier connection
				// claimed the session was still open.
				controller.CloseNow()
				controller = dialPeer(t, console)
				registerResumable(t, controller, typeRegisterController, controllerDevice.InstallationID,
					controllerDevice.Name, "", "")
				if got := receiveSkippingDeviceLists[sessionEnded](t, controller); got != want {
					t.Fatalf("controller replay received %#v; want %#v", got, want)
				}
			}
			if outage == "controller ended first" {
				flushEvents(t, service.events)
				events := decodeEvents(t, eventLines(t, dir))
				if !slices.ContainsFunc(events, func(e event) bool {
					return string(e.Type) == "session.endReasonCorrected" && e.Reason == hostTimeoutLabel
				}) {
					t.Fatal("the audit log has no correction for the host timeout")
				}
			}
			if outage == "retained session" {
				// In the online-before-timeout race the host can reject a new automatic attempt.
				send(t, controller, sessionRequest{envelope: envelope{Type: typeSessionRequest},
					HostInstallationID: hostDevice.InstallationID, Reconnecting: true})
				replacement := receiveType[sessionStarted](t, controller, typeSessionStarted)
				receiveType[sessionStarted](t, host, typeSessionStarted)
				send(t, host, sessionEnded{envelope: envelope{Type: typeSessionEnded},
					SessionID: replacement.SessionID, Reason: reasonHostGoServiceTimeout})
				expect(t, controller, sessionEnded{envelope: envelope{Type: typeSessionEnded},
					SessionID: replacement.SessionID, Reason: reasonHostGoServiceTimeout})
				recent := consoleSection(t, readAdminPage(t, console), "recent-sessions")
				if count := strings.Count(recent, hostTimeoutLabel); count != 1 {
					t.Errorf("rejected replacement left %d timeout rows; want the original only", count)
				}
				host.CloseNow()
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
				expect(t, controller, want)
				recovered := consoleSection(t, readAdminPage(t, console), "recent-sessions")
				if count := strings.Count(recovered, hostTimeoutLabel); count != 1 {
					t.Fatalf("recent sessions after restart show %d timeouts; want one", count)
				}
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

func TestSharedControllerReceivesTimeoutAfterRestoringItsGrant(t *testing.T) {
	dir := t.TempDir()
	s := newConfiguredShareTest(t, func(service *signaling, _ *accountStore) {
		if err := service.loadDeviceRegistry(dir); err != nil {
			t.Fatal(err)
		}
	})
	host := s.resumableHost()
	code := s.createCode(host)
	credential := s.signIn("guest@example.com", roleController, "guest-1", "Guest MacBook")
	first := dialPeer(t, s.server)
	send(t, first, guestRegistration(credential, map[string]any{}))
	expectDevicesContaining(t, first, guestSelf("guest-1"))
	if response := s.useCode(first, code.Code); response.Type != typeShareCodeAccepted {
		t.Fatalf("share response = %q; want acceptance", response.Type)
	}
	id := s.startGuestSession(first, host)
	first.CloseNow()
	waitForDevices(t, s.signaling, func(devices []registeredDeviceSnapshot) bool {
		return slices.ContainsFunc(devices, func(d registeredDeviceSnapshot) bool {
			return d.InstallationID == "guest-1" && !d.Online
		})
	})
	reportingHost := record(t, host)
	reportingHost.send(sessionEnded{envelope: envelope{Type: typeSessionEnded}, SessionID: id, Reason: hostTimeoutReason})
	reportingHost.barrier()

	guest := record(t, dialPeer(t, s.server))
	defer func() {
		guest.conn.CloseNow()
		host.CloseNow()
		waitForDevices(t, s.signaling, func(devices []registeredDeviceSnapshot) bool {
			return !slices.ContainsFunc(devices, func(d registeredDeviceSnapshot) bool { return d.Online })
		})
	}()
	guest.send(guestRegistration(credential, map[string]any{}))
	guest.expect(0, "", typeDeviceList)
	if guest.got(typeSessionEnded, id) {
		t.Fatal("the timeout was disclosed before the controller restored its share grant")
	}
	guest.send(map[string]any{"type": typeUseShareCode, "code": code.Code})
	raw := guest.expect(0, id, typeSessionEnded)
	var report sessionEnded
	if err := json.Unmarshal(raw, &report); err != nil || report.Reason != reasonHostGoServiceTimeout {
		t.Fatalf("timeout after restoring the share grant: %s (%v)", raw, err)
	}
}
