package main

import (
	"context"
	"encoding/json"
	"net/http/httptest"
	"os"
	"reflect"
	"slices"
	"testing"
	"time"

	"github.com/coder/websocket"
)

// A host installing an update (DKS-504) reports `updating`, which the Go service passes on like any
// other code, and ends or refuses sessions with hostUpdating (DKS-595).

func TestHostStateUpdatingFixtureDecodes(t *testing.T) {
	data, err := os.ReadFile("../protocol/signaling/host-state-updating.json")
	if err != nil {
		t.Fatal(err)
	}
	message, err := decodeMessage(data)
	if err != nil {
		t.Fatal(err)
	}
	state, ok := message.(*hostState)
	if !ok || !slices.Equal(state.Status, []string{"updating"}) {
		t.Fatalf("decoded %#v; want a host state with updating", message)
	}
}

func TestUpdatingHostIsListedAndRefusesSessionsWithoutBeingClosed(t *testing.T) {
	server := httptest.NewServer(newSignalingHandler())
	t.Cleanup(server.Close)
	host, controller := connectTestDevices(t, server.URL)
	controllerDevice := device{Role: roleController, InstallationID: "controller-1", Name: "MacBook", Online: true}
	hostDevice := device{Role: roleHost, InstallationID: "host-1", Name: "Mac mini", Online: true}

	sendHostState(t, host, "updating")
	updating := hostDevice
	updating.Status = []string{"updating"}
	expectDeviceList(t, controller, controllerDevice, updating)

	// A controller may still ask for a session; the host ends it at once.
	id := startSession(t, host, controller)
	send(t, host, sessionEnded{envelope: envelope{Type: typeSessionEnded}, SessionID: id, Reason: reasonHostUpdating})
	want := sessionEnded{envelope: envelope{Type: typeSessionEnded}, SessionID: id, Reason: reasonHostUpdating}
	if got := receiveSkippingDeviceLists[sessionEnded](t, controller); !reflect.DeepEqual(got, want) {
		t.Fatalf("controller received %#v; want %#v", got, want)
	}

	// The host is still registered: the update did not install, and it accepts sessions again.
	sendHostState(t, host)
	if got := receiveSkippingDeviceLists[deviceList](t, controller, hostDevice); !reflect.DeepEqual(got.Devices, []device{controllerDevice, hostDevice}) {
		t.Fatalf("device list = %#v", got.Devices)
	}
	startSession(t, host, controller)
}

// DKS-595: the host that ends a session to install an update says so. The Go service accepts the reason
// from the host, passes it to the controller unchanged, and the admin console and the event log show
// the App's words for it.
func TestHostUpdatingEndsTheSessionWithItsOwnReason(t *testing.T) {
	data, err := os.ReadFile("../protocol/signaling/session-ended-host-updating.json")
	if err != nil {
		t.Fatal(err)
	}
	message, err := decodeMessage(data)
	if err != nil {
		t.Fatal(err)
	}
	if ended, ok := message.(*sessionEnded); !ok || ended.Reason != reasonHostUpdating {
		t.Fatalf("decoded %#v; want a session end with hostUpdating", message)
	}

	dataDir := t.TempDir()
	s := newTestSignaling(turnConfig{})
	s.events = startEventLog(dataDir, eventQueueSize, time.Now)
	t.Cleanup(s.events.close)
	server := httptest.NewServer(s.handler())
	t.Cleanup(server.Close)
	host, controller := connectTestDevices(t, server.URL)

	id := startSession(t, host, controller)
	send(t, host, sessionEnded{envelope: envelope{Type: typeSessionEnded}, SessionID: id, Reason: reasonHostUpdating})
	want := sessionEnded{envelope: envelope{Type: typeSessionEnded}, SessionID: id, Reason: reasonHostUpdating}
	if got := receiveSkippingDeviceLists[sessionEnded](t, controller); !reflect.DeepEqual(got, want) {
		t.Fatalf("controller received %#v; want %#v", got, want)
	}

	const label = "Mac mini 正在安装更新，会话已结束"
	if got := endReasonText(reasonHostUpdating); got != label {
		t.Fatalf("the console shows hostUpdating as %q; want %q", got, label)
	}
	flushEvents(t, s.events)
	ended, ok := findEvent(decodeEvents(t, eventLines(t, dataDir)), eventSessionEnded, nil)
	if !ok || ended.Reason != label || ended.Device != "MacBook" || ended.Peer != "Mac mini" {
		t.Fatalf("the session end was recorded as %+v (found %v); want the reason %q", ended, ok, label)
	}
	// The session is over: the host takes the next request.
	startSession(t, host, controller)
}

// receiveSkippingDeviceLists returns the next message that is not a device list, or with `until`, the
// first device list whose last entry is `until[0]`: the Go service also pushes the list as sessions end.
func receiveSkippingDeviceLists[T any](t *testing.T, connection *websocket.Conn, until ...device) T {
	t.Helper()
	for range 16 {
		ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
		_, data, err := connection.Read(ctx)
		cancel()
		if err != nil {
			t.Fatal(err)
		}
		var list deviceList
		if err := json.Unmarshal(data, &list); err != nil {
			t.Fatal(err)
		}
		if list.Type == typeDeviceList && (len(until) == 0 ||
			len(list.Devices) == 0 || !reflect.DeepEqual(list.Devices[len(list.Devices)-1], until[0])) {
			continue
		}
		var message T
		if err := json.Unmarshal(data, &message); err != nil {
			t.Fatal(err)
		}
		return message
	}
	t.Fatal("only device lists arrived")
	panic("unreachable")
}
