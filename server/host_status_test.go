package main

import (
	"context"
	"errors"
	"net/http/httptest"
	"os"
	"slices"
	"strconv"
	"strings"
	"testing"
	"time"

	"github.com/coder/websocket"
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

func TestMalformedHostStateClosesWithPolicyViolation(t *testing.T) {
	tooMany := make([]string, maxHostStatusCodes+1)
	for i := range tooMany {
		tooMany[i] = "code" + strconv.Itoa(i)
	}
	for name, message := range map[string]map[string]any{
		"not an array":      {"type": "hostState", "status": "screenLocked"},
		"not a string":      {"type": "hostState", "status": []any{1}},
		"empty code":        {"type": "hostState", "status": []string{""}},
		"code with a space": {"type": "hostState", "status": []string{"screen locked"}},
		"too long a code":   {"type": "hostState", "status": []string{strings.Repeat("a", 65)}},
		"too many codes":    {"type": "hostState", "status": tooMany},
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
	sendHostState(t, host)
	expectDeviceList(t, second, firstDevice, secondDevice, thirdDevice, hostDevice)
}

func TestConsoleShowsWhenEachSessionStarted(t *testing.T) {
	c := newConsoleTest(t)
	owner := c.signInOwner()
	host, controller := connectTestDevices(t, c.server.URL)
	before := time.Now().Truncate(time.Millisecond)
	startSession(t, host, controller)
	after := time.Now()

	_, page := c.get(owner, "/")
	if !strings.Contains(page, `<th scope="col">开始时间</th>`) {
		t.Fatal("the session table has no start time column")
	}
	rows := adminSessionRows(t, page)
	if len(rows) != 1 || rows[0].startedAt.Before(before) || rows[0].startedAt.After(after) {
		t.Fatalf("console sessions = %+v; want one that started in [%v, %v]", rows, before, after)
	}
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
