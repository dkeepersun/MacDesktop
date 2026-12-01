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
// other code, and refuses session requests with the existing hostEndedSession.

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

	// A controller that predates DKS-504 still connects; the host ends the session at once.
	id := startSession(t, host, controller)
	send(t, host, sessionEnded{envelope: envelope{Type: typeSessionEnded}, SessionID: id, Reason: reasonHostEndedSession})
	want := sessionEnded{envelope: envelope{Type: typeSessionEnded}, SessionID: id, Reason: reasonHostEndedSession}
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
