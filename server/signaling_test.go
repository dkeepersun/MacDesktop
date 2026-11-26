package main

import (
	"context"
	"fmt"
	"net/http/httptest"
	"reflect"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/coder/websocket"
	"github.com/coder/websocket/wsjson"
)

func dialPeer(t *testing.T, server *httptest.Server) *websocket.Conn {
	t.Helper()
	ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
	defer cancel()
	address := "ws" + strings.TrimPrefix(server.URL, "http") + "/ws"
	connection, _, err := websocket.Dial(ctx, address, nil)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { connection.CloseNow() })
	return connection
}

func send(t *testing.T, connection *websocket.Conn, message any) {
	t.Helper()
	ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
	defer cancel()
	if err := wsjson.Write(ctx, connection, message); err != nil {
		t.Fatal(err)
	}
}

func receive[T any](t *testing.T, connection *websocket.Conn) T {
	t.Helper()
	ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
	defer cancel()
	var message T
	if err := wsjson.Read(ctx, connection, &message); err != nil {
		t.Fatal(err)
	}
	return message
}

func expect[T any](t *testing.T, connection *websocket.Conn, want T) {
	t.Helper()
	if got := receive[T](t, connection); !reflect.DeepEqual(got, want) {
		t.Fatalf("received %#v; want %#v", got, want)
	}
}

func registerPeer(t *testing.T, connection *websocket.Conn, kind messageType, id, name string) {
	t.Helper()
	send(t, connection, registration{envelope: envelope{Type: kind}, Name: name, InstallationID: id})
}

func expectDeviceList(t *testing.T, connection *websocket.Conn, devices ...device) {
	t.Helper()
	expect(t, connection, deviceList{envelope: envelope{Type: typeDeviceList}, Devices: devices})
}

func requestSession(t *testing.T, controller *websocket.Conn) {
	t.Helper()
	send(t, controller, sessionRequest{envelope: envelope{Type: typeSessionRequest}, HostInstallationID: "host-1"})
}

func startSession(t *testing.T, host, controller *websocket.Conn) string {
	t.Helper()
	requestSession(t, controller)
	started := receive[sessionStarted](t, controller)
	if started.Type != typeSessionStarted || started.SessionID == "" || started.ICEServers == nil || len(started.ICEServers) != 0 {
		t.Fatalf("invalid session start: %#v", started)
	}
	expect(t, host, started)
	return started.SessionID
}

func TestSignalingSession(t *testing.T) {
	server := httptest.NewServer(newSignalingHandler())
	t.Cleanup(server.Close)
	host := dialPeer(t, server)
	controller := dialPeer(t, server)

	controllerDevice := device{Role: roleController, InstallationID: "controller-1", Name: "MacBook", Online: true}
	hostDevice := device{Role: roleHost, InstallationID: "host-1", Name: "Mac mini", Online: true}
	registerPeer(t, controller, typeRegisterController, controllerDevice.InstallationID, controllerDevice.Name)
	expectDeviceList(t, controller, controllerDevice)
	registerPeer(t, host, typeRegisterHost, hostDevice.InstallationID, hostDevice.Name)
	expectDeviceList(t, controller, controllerDevice, hostDevice)

	id := startSession(t, host, controller)
	hostAuthorization := "host authorization"
	controllerAuthorization := "controller authorization"
	offer := sessionDescription{
		envelope: envelope{Type: typeOffer, Authorization: &hostAuthorization}, SessionID: id, SDP: "host offer\r\n",
	}
	send(t, host, offer)
	offer.Authorization = nil
	expect(t, controller, offer)

	answer := sessionDescription{
		envelope: envelope{Type: typeAnswer, Authorization: &controllerAuthorization}, SessionID: id, SDP: "controller answer\r\n",
	}
	send(t, controller, answer)
	answer.Authorization = nil
	expect(t, host, answer)

	index := 0
	mid := "video"
	fromHost := iceCandidate{
		envelope:  envelope{Type: typeICECandidate, Authorization: &hostAuthorization},
		SessionID: id,
		Candidate: candidate{Candidate: "host candidate", SDPMid: &mid, SDPMLineIndex: &index},
	}
	send(t, host, fromHost)
	fromHost.Authorization = nil
	expect(t, controller, fromHost)

	fromController := iceCandidate{
		envelope:  envelope{Type: typeICECandidate, Authorization: &controllerAuthorization},
		SessionID: id,
		Candidate: candidate{Candidate: "controller candidate"},
	}
	send(t, controller, fromController)
	fromController.Authorization = nil
	expect(t, host, fromController)

	ended := sessionEnded{
		envelope: envelope{Type: typeSessionEnded, Authorization: &hostAuthorization}, SessionID: id, Reason: reasonSharedDisplayChanged,
	}
	send(t, host, ended)
	ended.Authorization = nil
	expect(t, controller, ended)

	newID := startSession(t, host, controller)
	if newID == id {
		t.Fatal("a new session reused an ended session's ID")
	}
	ended.SessionID = newID
	ended.Reason = reasonPeerEnded
	send(t, host, ended)
	expect(t, controller, ended)

	newID = startSession(t, host, controller)
	send(t, host, offer) // A stale offer must not reach the new session.
	offer.SessionID = newID
	send(t, host, offer)
	expect(t, controller, offer)

	if err := controller.CloseNow(); err != nil {
		t.Fatal(err)
	}
	expect(t, host, sessionEnded{
		envelope: envelope{Type: typeSessionEnded}, SessionID: newID, Reason: reasonNetworkInterrupted,
	})
}

func TestHostReportsMissingPermissionsAndRemainsAvailable(t *testing.T) {
	server := httptest.NewServer(newSignalingHandler())
	t.Cleanup(server.Close)
	host, controller := dialPeer(t, server), dialPeer(t, server)
	registerPeer(t, controller, typeRegisterController, "controller-1", "MacBook")
	receive[deviceList](t, controller)
	registerPeer(t, host, typeRegisterHost, "host-1", "Mac mini")
	receive[deviceList](t, controller)
	for _, reason := range []disconnectReason{"hostScreenRecordingMissing", "hostAccessibilityMissing", "hostPermissionsMissing"} {
		id := startSession(t, host, controller)
		ended := sessionEnded{envelope: envelope{Type: typeSessionEnded}, SessionID: id, Reason: reason}
		send(t, host, ended)
		expect(t, controller, ended)
	}
}

func TestSignalingRejectsDisallowedSessionEndReasons(t *testing.T) {
	cases := []struct {
		role   deviceRole
		reason disconnectReason
	}{
		{roleController, reasonSharedDisplayChanged},
		{roleController, reasonHostBusy},
		{roleController, "hostScreenRecordingMissing"},
		{roleController, "hostAccessibilityMissing"},
		{roleController, "hostPermissionsMissing"},
		{roleController, reasonHostDisconnected},
		{roleController, reasonControllerDisconnected},
		{roleController, "unknownReason"},
		{roleController, ""},
		{roleHost, reasonHostBusy},
		{roleHost, reasonControllerDisconnected},
	}
	for _, tc := range cases {
		t.Run(string(tc.role)+"/"+string(tc.reason), func(t *testing.T) {
			server := httptest.NewServer(newSignalingHandler())
			t.Cleanup(server.Close)
			host := dialPeer(t, server)
			controller := dialPeer(t, server)
			registerPeer(t, controller, typeRegisterController, "controller-1", "MacBook")
			receive[deviceList](t, controller)
			registerPeer(t, host, typeRegisterHost, "host-1", "Mac mini")
			receive[deviceList](t, controller)
			id := startSession(t, host, controller)

			sender, other := controller, host
			disconnected := reasonControllerDisconnected
			if tc.role == roleHost {
				sender, other = host, controller
				disconnected = reasonHostDisconnected
			}
			send(t, sender, sessionEnded{
				envelope: envelope{Type: typeSessionEnded}, SessionID: id, Reason: tc.reason,
			})
			ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
			defer cancel()
			_, _, err := sender.Read(ctx)
			if status := websocket.CloseStatus(err); status != websocket.StatusPolicyViolation {
				t.Fatalf("sender close status = %v with error %v, want policy violation", status, err)
			}
			expect(t, other, sessionEnded{
				envelope: envelope{Type: typeSessionEnded}, SessionID: id, Reason: disconnected,
			})
		})
	}
}

func TestBusyHostAndDeviceUpdates(t *testing.T) {
	server := httptest.NewServer(newSignalingHandler())
	t.Cleanup(server.Close)
	host := dialPeer(t, server)
	first := dialPeer(t, server)
	second := dialPeer(t, server)

	firstDevice := device{Role: roleController, InstallationID: "controller-1", Name: "MacBook", Online: true}
	secondDevice := device{Role: roleController, InstallationID: "controller-2", Name: "Second MacBook", Online: true}
	hostDevice := device{Role: roleHost, InstallationID: "host-1", Name: "Mac mini", Online: true}
	registerPeer(t, first, typeRegisterController, firstDevice.InstallationID, firstDevice.Name)
	expectDeviceList(t, first, firstDevice)
	registerPeer(t, second, typeRegisterController, secondDevice.InstallationID, secondDevice.Name)
	expectDeviceList(t, first, firstDevice, secondDevice)
	expectDeviceList(t, second, firstDevice, secondDevice)

	registerPeer(t, host, typeRegisterHost, hostDevice.InstallationID, hostDevice.Name)
	expectDeviceList(t, first, firstDevice, secondDevice, hostDevice)
	expectDeviceList(t, second, firstDevice, secondDevice, hostDevice)

	requestSession(t, first)
	started := receive[sessionStarted](t, host)
	if started.ControllerName != firstDevice.Name {
		t.Fatalf("host received controller name %q, want %q", started.ControllerName, firstDevice.Name)
	}
	expect(t, first, started)
	id := started.SessionID
	requestSession(t, second)
	expect(t, second, sessionRejected{envelope: envelope{Type: typeSessionRejected}, Reason: reasonHostBusy})

	// The second controller cannot end a session by guessing its ID.
	ended := sessionEnded{envelope: envelope{Type: typeSessionEnded}, SessionID: id, Reason: reasonPeerEnded}
	send(t, second, ended)
	requestSession(t, second)
	expect(t, second, sessionRejected{envelope: envelope{Type: typeSessionRejected}, Reason: reasonHostBusy})

	send(t, first, ended)
	expect(t, host, ended)
	id = startSession(t, host, first)

	if err := host.Close(websocket.StatusNormalClosure, ""); err != nil {
		t.Fatal(err)
	}
	expect(t, first, sessionEnded{
		envelope: envelope{Type: typeSessionEnded}, SessionID: id, Reason: reasonHostDisconnected,
	})
	hostDevice.Online = false
	expectDeviceList(t, first, firstDevice, secondDevice, hostDevice)
	expectDeviceList(t, second, firstDevice, secondDevice, hostDevice)
	requestSession(t, second)
	expect(t, second, sessionRejected{envelope: envelope{Type: typeSessionRejected}, Reason: reasonHostDisconnected})

	if err := second.Close(websocket.StatusNormalClosure, ""); err != nil {
		t.Fatal(err)
	}
	secondDevice.Online = false
	expectDeviceList(t, first, firstDevice, secondDevice, hostDevice)

	// Re-registering the same installation restores its online entry.
	host = dialPeer(t, server)
	registerPeer(t, host, typeRegisterHost, hostDevice.InstallationID, hostDevice.Name)
	hostDevice.Online = true
	expectDeviceList(t, first, firstDevice, secondDevice, hostDevice)
	startSession(t, host, first)
}

func TestSignalingKeepsNewestOfflineDevices(t *testing.T) {
	const offlineLimit = 64
	server := httptest.NewServer(newSignalingHandler())
	t.Cleanup(server.Close)
	controller := dialPeer(t, server)
	onlineController := device{Role: roleController, InstallationID: "controller-1", Name: "MacBook", Online: true}
	registerPeer(t, controller, typeRegisterController, onlineController.InstallationID, onlineController.Name)
	expectDeviceList(t, controller, onlineController)

	host := dialPeer(t, server)
	onlineHost := device{Role: roleHost, InstallationID: "online-host", Name: "Online Mac mini", Online: true}
	registerPeer(t, host, typeRegisterHost, onlineHost.InstallationID, onlineHost.Name)
	expectDeviceList(t, controller, onlineController, onlineHost)

	hosts := make([]*websocket.Conn, offlineLimit+2)
	devices := []device{onlineController}
	for i := range hosts {
		hosts[i] = dialPeer(t, server)
		id := fmt.Sprintf("host-%02d", i)
		registerPeer(t, hosts[i], typeRegisterHost, id, id)
		devices = append(devices, device{Role: roleHost, InstallationID: id, Name: id, Online: true})
		expectDeviceList(t, controller, append(devices, onlineHost)...)
	}

	// Disconnect in reverse registration order to distinguish the two orders.
	for i := len(hosts) - 1; i >= 0; i-- {
		if err := hosts[i].Close(websocket.StatusNormalClosure, ""); err != nil {
			t.Fatal(err)
		}
		devices[i+1].Online = false
		if len(hosts)-i > offlineLimit {
			devices = devices[:len(devices)-1]
		}
		expectDeviceList(t, controller, append(devices, onlineHost)...)
	}

	// Reconnect the oldest remaining offline device and fill the freed slot.
	oldestIndex := len(devices) - 1
	reconnected := dialPeer(t, server)
	returning := devices[oldestIndex]
	registerPeer(t, reconnected, typeRegisterHost, returning.InstallationID, returning.Name)
	devices[oldestIndex].Online = true
	expectDeviceList(t, controller, append(devices, onlineHost)...)

	newHost := dialPeer(t, server)
	newDevice := device{Role: roleHost, InstallationID: "new-host", Name: "New Mac mini", Online: true}
	registerPeer(t, newHost, typeRegisterHost, newDevice.InstallationID, newDevice.Name)
	expectDeviceList(t, controller, append(devices, newDevice, onlineHost)...)
	if err := newHost.Close(websocket.StatusNormalClosure, ""); err != nil {
		t.Fatal(err)
	}
	newDevice.Online = false
	expectDeviceList(t, controller, append(devices, newDevice, onlineHost)...)

	// Its next disconnect makes it newest, so evict the next-oldest device.
	if err := reconnected.Close(websocket.StatusNormalClosure, ""); err != nil {
		t.Fatal(err)
	}
	devices[oldestIndex].Online = false
	devices = slices.Delete(devices, oldestIndex-1, oldestIndex)
	expectDeviceList(t, controller, append(devices, newDevice, onlineHost)...)
}

func TestHeartbeatTimeoutEndsSessionAndMarksHostOffline(t *testing.T) {
	server := httptest.NewServer(newSignalingHandlerWithHeartbeat(150*time.Millisecond, 100*time.Millisecond))
	t.Cleanup(server.Close)
	host := dialPeer(t, server)
	controller := dialPeer(t, server)
	registerPeer(t, controller, typeRegisterController, "c", "Controller")
	receive[deviceList](t, controller)
	registerPeer(t, host, typeRegisterHost, "host-1", "Host")
	receive[deviceList](t, controller)
	id := startSession(t, host, controller)
	// Only the controller continues reading and responding to WebSocket pings.
	expect(t, controller, sessionEnded{envelope: envelope{Type: typeSessionEnded}, SessionID: id, Reason: reasonNetworkInterrupted})
	expectDeviceList(t, controller, device{Role: roleController, InstallationID: "c", Name: "Controller", Online: true}, device{Role: roleHost, InstallationID: "host-1", Name: "Host"})
}

func TestReconnectReplacesLiveInstallation(t *testing.T) {
	server := httptest.NewServer(newSignalingHandler())
	t.Cleanup(server.Close)
	host := dialPeer(t, server)
	controller := dialPeer(t, server)
	registerPeer(t, controller, typeRegisterController, "c", "Controller")
	receive[deviceList](t, controller)
	reg := map[string]string{"type": "registerHost", "installationId": "host-1", "name": "Host"}
	send(t, host, reg)
	receive[deviceList](t, controller)
	id := startSession(t, host, controller)
	replacement := dialPeer(t, server)
	send(t, replacement, reg)
	expect(t, controller, sessionEnded{envelope: envelope{Type: typeSessionEnded}, SessionID: id, Reason: reasonNetworkInterrupted})
	expectDeviceList(t, controller, device{Role: roleController, InstallationID: "c", Name: "Controller", Online: true}, device{Role: roleHost, InstallationID: "host-1", Name: "Host", Online: true})
	ctx, cancel := context.WithTimeout(t.Context(), time.Second)
	defer cancel()
	// An old frame racing with the replacement must not turn its close into a policy violation.
	_ = wsjson.Write(ctx, host, sessionEnded{
		envelope: envelope{Type: typeSessionEnded}, SessionID: id, Reason: reasonPeerEnded,
	})
	if _, _, err := host.Read(ctx); websocket.CloseStatus(err) != 4001 {
		t.Fatalf("superseded socket must close with 4001: %v", err)
	}
	startSession(t, replacement, controller)
}

func TestHostSendsSessionEndBeforeGoingAway(t *testing.T) {
	server := httptest.NewServer(newSignalingHandler())
	t.Cleanup(server.Close)
	host, controller := dialPeer(t, server), dialPeer(t, server)
	registerPeer(t, controller, typeRegisterController, "c", "MacBook")
	receive[deviceList](t, controller)
	registerPeer(t, host, typeRegisterHost, "host-1", "Mini")
	receive[deviceList](t, controller)
	id := startSession(t, host, controller)

	ended := sessionEnded{
		envelope: envelope{Type: typeSessionEnded}, SessionID: id, Reason: reasonHostDisconnected,
	}
	send(t, host, ended)
	expect(t, controller, ended)
	if err := host.Close(websocket.StatusGoingAway, ""); err != nil {
		t.Fatal(err)
	}
	// Closing the socket after sessionEnded must only publish the offline state.
	expectDeviceList(t, controller, device{Role: roleController, InstallationID: "c", Name: "MacBook", Online: true},
		device{Role: roleHost, InstallationID: "host-1", Name: "Mini"})
}

func TestEmptyCloseFramePreservesRoleReason(t *testing.T) {
	for _, role := range []deviceRole{roleHost, roleController} {
		t.Run(string(role), func(t *testing.T) {
			server := httptest.NewServer(newSignalingHandler())
			t.Cleanup(server.Close)
			host, controller := dialPeer(t, server), dialPeer(t, server)
			registerPeer(t, controller, typeRegisterController, "c", "MacBook")
			receive[deviceList](t, controller)
			registerPeer(t, host, typeRegisterHost, "host-1", "Mini")
			receive[deviceList](t, controller)
			id := startSession(t, host, controller)
			closing, other, reason := host, controller, reasonHostDisconnected
			if role == roleController {
				closing, other, reason = controller, host, reasonControllerDisconnected
			}
			if err := closing.Close(websocket.StatusNoStatusRcvd, ""); err != nil {
				t.Fatal(err)
			}
			expect(t, other, sessionEnded{envelope: envelope{Type: typeSessionEnded}, SessionID: id, Reason: reason})
		})
	}
}
