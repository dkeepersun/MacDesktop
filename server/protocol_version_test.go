package main

import (
	"context"
	"errors"
	"strings"
	"testing"
	"time"

	"github.com/coder/websocket"
)

func startVersionTestServer(t *testing.T, minimumProtocol, minimumApp string) string {
	t.Helper()
	configureTestRegistry(t)
	t.Setenv("MAC_DESKTOP_MIN_PROTOCOL_VERSION", minimumProtocol)
	t.Setenv("MAC_DESKTOP_MIN_APP_VERSION", minimumApp)
	return startRegistryTestServer(t).URL
}

// The close reason is the prompt itself; the Apps read the version back from it.
func expectUpgradeRequired(t *testing.T, connection *websocket.Conn, wantReason string) {
	t.Helper()
	ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
	defer cancel()
	_, _, err := connection.Read(ctx)
	var closeErr websocket.CloseError
	if !errors.As(err, &closeErr) || closeErr.Code != upgradeRequired {
		t.Fatalf("registration closed with %v; want upgrade required (4006)", err)
	}
	if closeErr.Reason != wantReason {
		t.Fatalf("close reason = %q; want %q", closeErr.Reason, wantReason)
	}
}

func TestRegistrationBelowMinimumProtocolVersionIsToldToUpgrade(t *testing.T) {
	baseURL := startVersionTestServer(t, "2", "0.2")
	logs := captureLog(t)
	controller := dialWebSocketPeer(t, baseURL, nil)
	current := device{Role: roleController, InstallationID: "controller-1", Name: "MacBook", Online: true}
	send(t, controller, registration{
		envelope: envelope{Type: typeRegisterController}, Name: current.Name, InstallationID: current.InstallationID,
		DeviceCredential: testCredential(roleController, current.InstallationID), ProtocolVersion: 2, AppVersion: "0.2.1",
	})
	expectDeviceList(t, controller, current)

	for name, message := range map[string]registration{
		"older host":             {envelope: envelope{Type: typeRegisterHost}, ProtocolVersion: 1, AppVersion: "0.1.0"},
		"unversioned host":       {envelope: envelope{Type: typeRegisterHost}},
		"older controller":       {envelope: envelope{Type: typeRegisterController}, ProtocolVersion: 1},
		"older connection test":  {envelope: envelope{Type: typeRegisterControllerTest}, ProtocolVersion: 1},
		"unversioned blank name": {envelope: envelope{Type: typeRegisterHost}, InstallationID: "host-2"},
	} {
		t.Run(name, func(t *testing.T) {
			if message.InstallationID == "" {
				message.Name, message.InstallationID = "Mac mini", "host-1"
			}
			old := dialWebSocketPeer(t, baseURL, nil)
			send(t, old, message)
			expectUpgradeRequired(t, old, "请升级到 0.2 或更高版本")
		})
	}

	// Rejected registrations never reach the device list.
	newer := device{Role: roleHost, InstallationID: "host-3", Name: "Mac mini", Online: true}
	host := dialWebSocketPeer(t, baseURL, nil)
	send(t, host, registration{
		envelope: envelope{Type: typeRegisterHost}, Name: newer.Name, InstallationID: newer.InstallationID,
		DeviceCredential: testCredential(roleHost, newer.InstallationID), ProtocolVersion: 3,
	})
	expectDeviceList(t, controller, current, newer)

	// The log names the device and the versions, not the address it came from (DKS-647).
	if !strings.Contains(logs(), "signaling registration of a host uses protocol 1; minimum is 2") {
		t.Errorf("no log of the older host's registration:\n%s", logs())
	}
	assertNoLoopbackAddress(t, logs())
}

func TestUnversionedRegistrationIsAllowedByDefault(t *testing.T) {
	baseURL := startVersionTestServer(t, "", "")
	controller := dialWebSocketPeer(t, baseURL, nil)
	registerPeer(t, controller, typeRegisterController, "controller-1", "MacBook")
	expectDeviceList(t, controller, device{Role: roleController, InstallationID: "controller-1", Name: "MacBook", Online: true})
}

func TestMinimumProtocolVersionConfiguration(t *testing.T) {
	for name, tc := range map[string]struct{ protocol, app, wantError string }{
		"not a number":                  {"one", "0.1", "MAC_DESKTOP_MIN_PROTOCOL_VERSION"},
		"negative":                      {"-1", "0.1", "MAC_DESKTOP_MIN_PROTOCOL_VERSION"},
		"raised without an app version": {"1", "", "MAC_DESKTOP_MIN_APP_VERSION"},
		"app version with a space":      {"1", "0.1 beta", "MAC_DESKTOP_MIN_APP_VERSION"},
		"app version too long":          {"1", strings.Repeat("1.", 20) + "0", "MAC_DESKTOP_MIN_APP_VERSION"},
	} {
		t.Run(name, func(t *testing.T) {
			configureTestRegistry(t)
			t.Setenv("MAC_DESKTOP_MIN_PROTOCOL_VERSION", tc.protocol)
			t.Setenv("MAC_DESKTOP_MIN_APP_VERSION", tc.app)
			_, err := newSignalingServer(turnConfig{})
			if err == nil || !strings.Contains(err.Error(), tc.wantError) {
				t.Fatalf("newSignalingServer error = %v; want one naming %s", err, tc.wantError)
			}
		})
	}
}

func TestRegistrationRejectsMalformedVersionFields(t *testing.T) {
	baseURL := startVersionTestServer(t, "", "")
	for name, fields := range map[string]string{
		"negative protocol version":   `"protocolVersion":-1`,
		"fractional protocol version": `"protocolVersion":1.5`,
		"string protocol version":     `"protocolVersion":"1"`,
		"app version with a newline":  `"appVersion":"0.1\n"`,
		"app version too long":        `"appVersion":"` + strings.Repeat("9", maxAppVersionBytes+1) + `"`,
	} {
		t.Run(name, func(t *testing.T) {
			connection := dialWebSocketPeer(t, baseURL, nil)
			ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
			defer cancel()
			message := `{"type":"registerHost","name":"Mac mini","installationId":"host-1",` +
				`"deviceCredential":"` + testCredential(roleHost, "host-1") + `",` + fields + `}`
			if err := connection.Write(ctx, websocket.MessageText, []byte(message)); err != nil {
				t.Fatal(err)
			}
			if _, _, err := connection.Read(ctx); websocket.CloseStatus(err) != websocket.StatusPolicyViolation {
				t.Fatalf("close = %v; want policy violation", err)
			}
		})
	}
}
