package main

import (
	"context"
	"errors"
	"net/http/httptest"
	"os"
	"reflect"
	"slices"
	"strconv"
	"strings"
	"testing"
	"time"

	"github.com/coder/websocket"
	"github.com/coder/websocket/wsjson"
)

func sendHostState(t *testing.T, host *websocket.Conn, status ...string) {
	t.Helper()
	if status == nil {
		status = []string{}
	}
	send(t, host, map[string]any{"type": "hostState", "status": status})
}

// expectNoMessage closes the connection when its read times out, so it is a test's last read on it.
func expectNoMessage(t *testing.T, connection *websocket.Conn, who string) {
	t.Helper()
	ctx, cancel := context.WithTimeout(t.Context(), 200*time.Millisecond)
	defer cancel()
	if _, data, err := connection.Read(ctx); !errors.Is(err, context.DeadlineExceeded) {
		t.Fatalf("%s received %s (%v)", who, data, err)
	}
}

func TestHostStateReachesOnlyTheSameAccountsControllers(t *testing.T) {
	c := newCredentialTest(t)
	c.account("owner@example.com")
	c.account("friend@example.com")
	host := c.connect(roleHost, "host-owner", "Owner Mac mini",
		c.signIn("owner@example.com", roleHost, "host-owner", "Owner Mac mini"))
	controller := c.connect(roleController, "controller-owner", "Owner MacBook",
		c.signIn("owner@example.com", roleController, "controller-owner", "Owner MacBook"))
	friend := c.connect(roleController, "controller-friend", "Friend MacBook",
		c.signIn("friend@example.com", roleController, "controller-friend", "Friend MacBook"))
	ownController := device{Role: roleController, InstallationID: "controller-owner", Name: "Owner MacBook", Online: true}
	ownHost := device{Role: roleHost, InstallationID: "host-owner", Name: "Owner Mac mini", Online: true}
	expectDevicesEventually(t, controller, ownController, ownHost)
	expectDevicesEventually(t, friend,
		device{Role: roleController, InstallationID: "controller-friend", Name: "Friend MacBook", Online: true})

	sendHostState(t, host, "screenLocked", "accessibilityMissing")
	locked := ownHost
	locked.Status = []string{"screenLocked", "accessibilityMissing"}
	expectDeviceList(t, controller, ownController, locked)

	// The same report again changes nothing, so the next list is the one for the cleared state.
	sendHostState(t, host, "screenLocked", "accessibilityMissing")
	sendHostState(t, host)
	expectDeviceList(t, controller, ownController, ownHost)
	// Reading until the timeout closes the socket, so this check comes last.
	expectNoMessage(t, friend, "the other account's controller")
}

func TestHostStateFixtureDecodes(t *testing.T) {
	data, err := os.ReadFile("../protocol/signaling/host-state.json")
	if err != nil {
		t.Fatal(err)
	}
	message, err := decodeMessage(data)
	if err != nil {
		t.Fatal(err)
	}
	state, ok := message.(*hostState)
	if !ok || state.Type != typeHostState {
		t.Fatalf("decoded %#v; want a host state", message)
	}
	if want := []string{"localUserActive", "screenLocked", "screenRecordingMissing", "accessibilityMissing", "inSession"}; !slices.Equal(state.Status, want) {
		t.Fatalf("status = %q; want %q", state.Status, want)
	}
}

func TestHostStateDropsCodesItCannotPassOn(t *testing.T) {
	server := httptest.NewServer(newSignalingHandler(""))
	t.Cleanup(server.Close)
	host, controller := connectTestDevices(t, server.URL)
	codes := []string{"", "screen locked", strings.Repeat("a", 65), "screenLocked"}
	for i := range maxHostStatusCodes {
		codes = append(codes, "code"+strconv.Itoa(i))
	}
	sendHostState(t, host, codes...)

	// A newer host's state is only a hint: it keeps its connection and the first 16 codes that fit.
	want := append([]string{"screenLocked"}, codes[4:4+maxHostStatusCodes-1]...)
	expectDeviceList(t, controller,
		device{Role: roleController, InstallationID: "controller-1", Name: "MacBook", Online: true},
		device{Role: roleHost, InstallationID: "host-1", Name: "Mac mini", Online: true, Status: want})
}

func TestMalformedHostStateClosesWithPolicyViolation(t *testing.T) {
	for name, message := range map[string]map[string]any{
		"not an array": {"type": "hostState", "status": "screenLocked"},
		"not a string": {"type": "hostState", "status": []any{1}},
	} {
		t.Run(name, func(t *testing.T) {
			server := httptest.NewServer(newSignalingHandler(""))
			t.Cleanup(server.Close)
			host, controller := connectTestDevices(t, server.URL)
			send(t, host, message)
			expectClose(t, host, websocket.StatusPolicyViolation, 5*time.Second)
			expectDeviceList(t, controller,
				device{Role: roleController, InstallationID: "controller-1", Name: "MacBook", Online: true},
				device{Role: roleHost, InstallationID: "host-1", Name: "Mac mini", Online: false})
		})
	}

	t.Run("from a controller", func(t *testing.T) {
		server := httptest.NewServer(newSignalingHandler(""))
		t.Cleanup(server.Close)
		_, controller := connectTestDevices(t, server.URL)
		sendHostState(t, controller, "screenLocked")
		expectClose(t, controller, websocket.StatusPolicyViolation, 5*time.Second)
	})
}

func TestHostInSessionNamesItsControllerToTheOtherControllers(t *testing.T) {
	server := httptest.NewServer(newSignalingHandler(""))
	t.Cleanup(server.Close)
	host, first := connectTestDevices(t, server.URL)
	firstDevice := device{Role: roleController, InstallationID: "controller-1", Name: "MacBook", Online: true}
	secondDevice := device{Role: roleController, InstallationID: "controller-2", Name: "MacBook Air", Online: true}
	hostDevice := device{Role: roleHost, InstallationID: "host-1", Name: "Mac mini", Online: true}
	second := dialPeer(t, server)
	registerPeer(t, second, typeRegisterController, secondDevice.InstallationID, secondDevice.Name)
	expectDeviceList(t, second, firstDevice, secondDevice, hostDevice)
	expectDeviceList(t, first, firstDevice, secondDevice, hostDevice)

	// A host that predates DKS-276 never reports, so its entry keeps only the online state.
	id := startSession(t, host, first)
	third := dialPeer(t, server)
	registerPeer(t, third, typeRegisterController, "controller-3", "iMac")
	thirdDevice := device{Role: roleController, InstallationID: "controller-3", Name: "iMac", Online: true}
	expectDeviceList(t, second, firstDevice, secondDevice, thirdDevice, hostDevice)

	sendHostState(t, host, "inSession")
	busy := hostDevice
	busy.Status = []string{"inSession"}
	busy.InUseBy = &deviceRef{Name: "MacBook", InstallationID: "controller-1"}
	expectDeviceList(t, second, firstDevice, secondDevice, thirdDevice, busy)

	ended := sessionEnded{envelope: envelope{Type: typeSessionEnded}, SessionID: id, Reason: reasonPeerEnded}
	send(t, first, ended)
	expect(t, host, ended)
	// The other controllers stop seeing it in use as soon as the session ends, then get the host's report.
	busy.InUseBy = nil
	expectDeviceList(t, second, firstDevice, secondDevice, thirdDevice, busy)
	sendHostState(t, host)
	expectDeviceList(t, second, firstDevice, secondDevice, thirdDevice, hostDevice)
}

// expectLastDeviceList reads device lists until none arrives for a while and checks the last one. The
// read timeout closes the connection, so it is a test's last read on it.
func expectLastDeviceList(t *testing.T, connection *websocket.Conn, devices ...device) {
	t.Helper()
	var last *deviceList
	for {
		ctx, cancel := context.WithTimeout(t.Context(), 300*time.Millisecond)
		var list deviceList
		err := wsjson.Read(ctx, connection, &list)
		cancel()
		if errors.Is(err, context.DeadlineExceeded) {
			break
		}
		if err != nil {
			t.Fatal(err)
		}
		if list.Type != typeDeviceList {
			t.Fatalf("received %#v; want a device list", list)
		}
		last = &list
	}
	want := deviceList{envelope: envelope{Type: typeDeviceList}, Devices: devices}
	if last == nil || !reflect.DeepEqual(*last, want) {
		t.Fatalf("last device list = %#v; want %#v", last, want)
	}
}

// The host ends a session itself (its menu, a shared display change, a capture failure). HostSessionEngine
// reports its state without inSession before it sends sessionEnded, but either can reach Go first.
func TestHostEndingTheSessionClearsInUseByWhicheverReportArrivesFirst(t *testing.T) {
	firstDevice := device{Role: roleController, InstallationID: "controller-1", Name: "MacBook", Online: true}
	secondDevice := device{Role: roleController, InstallationID: "controller-2", Name: "MacBook Air", Online: true}
	hostDevice := device{Role: roleHost, InstallationID: "host-1", Name: "Mac mini", Online: true}
	inSession := hostDevice
	inSession.Status = []string{"inSession"}
	busy := inSession
	busy.InUseBy = &deviceRef{Name: "MacBook", InstallationID: "controller-1"}

	start := func(t *testing.T) (host, second *websocket.Conn, ended sessionEnded) {
		t.Helper()
		server := httptest.NewServer(newSignalingHandler(""))
		t.Cleanup(server.Close)
		host, first := connectTestDevices(t, server.URL)
		second = dialPeer(t, server)
		registerPeer(t, second, typeRegisterController, secondDevice.InstallationID, secondDevice.Name)
		expectDeviceList(t, second, firstDevice, secondDevice, hostDevice)
		expectDeviceList(t, first, firstDevice, secondDevice, hostDevice)
		id := startSession(t, host, first)
		sendHostState(t, host, "inSession")
		expectDeviceList(t, second, firstDevice, secondDevice, busy)
		return host, second, sessionEnded{envelope: envelope{Type: typeSessionEnded}, SessionID: id, Reason: reasonHostEndedSession}
	}

	t.Run("hostState first", func(t *testing.T) {
		host, second, ended := start(t)
		sendHostState(t, host)
		expectDeviceList(t, second, firstDevice, secondDevice, hostDevice)
		send(t, host, ended)
		expectLastDeviceList(t, second, firstDevice, secondDevice, hostDevice)
	})

	t.Run("sessionEnded first", func(t *testing.T) {
		host, second, ended := start(t)
		send(t, host, ended)
		// The card changes as soon as the session ends, before the host's next report.
		expectDeviceList(t, second, firstDevice, secondDevice, inSession)
		sendHostState(t, host)
		expectLastDeviceList(t, second, firstDevice, secondDevice, hostDevice)
	})
}

func TestUnknownHostStatusCodesPassThroughOnce(t *testing.T) {
	server := httptest.NewServer(newSignalingHandler(""))
	t.Cleanup(server.Close)
	host, controller := connectTestDevices(t, server.URL)
	sendHostState(t, host, "somethingNewer", "screenLocked", "somethingNewer")
	expectDeviceList(t, controller,
		device{Role: roleController, InstallationID: "controller-1", Name: "MacBook", Online: true},
		device{Role: roleHost, InstallationID: "host-1", Name: "Mac mini", Online: true,
			Status: []string{"somethingNewer", "screenLocked"}})
}
