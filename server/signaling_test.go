package main

import (
	"context"
	"net/http/httptest"
	"reflect"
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
	offer := sessionDescription{envelope: envelope{Type: typeOffer}, SessionID: id, SDP: "host offer\r\n"}
	send(t, host, offer)
	expect(t, controller, offer)

	answer := sessionDescription{envelope: envelope{Type: typeAnswer}, SessionID: id, SDP: "controller answer\r\n"}
	send(t, controller, answer)
	expect(t, host, answer)

	index := 0
	mid := "video"
	fromHost := iceCandidate{
		envelope:  envelope{Type: typeICECandidate},
		SessionID: id,
		Candidate: candidate{Candidate: "host candidate", SDPMid: &mid, SDPMLineIndex: &index},
	}
	send(t, host, fromHost)
	expect(t, controller, fromHost)

	fromController := iceCandidate{
		envelope:  envelope{Type: typeICECandidate},
		SessionID: id,
		Candidate: candidate{Candidate: "controller candidate"},
	}
	send(t, controller, fromController)
	expect(t, host, fromController)

	ended := sessionEnded{envelope: envelope{Type: typeSessionEnded}, SessionID: id, Reason: reasonSharedDisplayChanged}
	send(t, host, ended)
	expect(t, controller, ended)

	newID := startSession(t, host, controller)
	if newID == id {
		t.Fatal("a new session reused an ended session's ID")
	}
	send(t, host, offer) // A stale offer must not reach the new session.
	offer.SessionID = newID
	send(t, host, offer)
	expect(t, controller, offer)

	if err := controller.CloseNow(); err != nil {
		t.Fatal(err)
	}
	expect(t, host, sessionEnded{
		envelope: envelope{Type: typeSessionEnded}, SessionID: newID, Reason: reasonControllerDisconnected,
	})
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

	id := startSession(t, host, first)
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
