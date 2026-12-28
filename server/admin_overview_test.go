package main

import (
	"context"
	"fmt"
	"net/http"
	"net/http/httptest"
	"os"
	"regexp"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/coder/websocket"
)

// consoleDeviceRow returns the device table row of the device named name.
func consoleDeviceRow(t *testing.T, page, name string) string {
	t.Helper()
	start := strings.Index(page, "<td>"+name+"</td>")
	if start < 0 {
		t.Fatalf("no device row for %s", name)
	}
	row := page[start:]
	return row[:strings.Index(row, "</tr>")]
}

// consoleSection returns the console section with the heading id.
func consoleSection(t *testing.T, page, id string) string {
	t.Helper()
	start := strings.Index(page, `<section aria-labelledby="`+id+`">`)
	if start < 0 {
		t.Fatalf("the console has no section %s", id)
	}
	section := page[start:]
	return section[:strings.Index(section, "</section>")]
}

var overviewValuePattern = regexp.MustCompile(`(?s)data-overview="([a-z]+)"[^>]*>.*?<p class="value">([^<]*)</p>(?:\s*<p class="detail">([^<]*)</p>)?`)

type overviewCard struct {
	value, detail string
	alert         bool
}

// overviewCards reads the overview cards by their data-overview name.
func overviewCards(t *testing.T, page string) map[string]overviewCard {
	t.Helper()
	cards := make(map[string]overviewCard)
	for _, match := range overviewValuePattern.FindAllStringSubmatch(consoleSection(t, page, "overview"), -1) {
		card := overviewCard{value: strings.TrimSpace(match[2]), detail: strings.TrimSpace(match[3])}
		card.alert = regexp.MustCompile(`class="stat alert"[^>]*data-overview="` + match[1] + `"`).MatchString(page)
		cards[match[1]] = card
	}
	return cards
}

func dialWithHeader(t *testing.T, serverURL string, header http.Header) *websocket.Conn {
	t.Helper()
	ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
	defer cancel()
	connection, _, err := websocket.Dial(ctx, "ws"+strings.TrimPrefix(serverURL, "http")+"/ws",
		&websocket.DialOptions{HTTPHeader: header})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { connection.CloseNow() })
	return connection
}

func TestARegistrationWithoutAnOSVersionRegistersAsBefore(t *testing.T) {
	c := newConsoleTest(t)
	owner := c.signInAdmin()
	controller := dialPeer(t, c.server)
	send(t, controller, registration{
		envelope: envelope{Type: typeRegisterController}, Name: "MacBook", InstallationID: "controller-1",
		DeviceCredential: testCredential(roleController, "controller-1"), ProtocolVersion: 2, AppVersion: "0.4",
		OSVersion: "Version 26.1 (Build 25B78)",
	})
	receive[deviceList](t, controller)
	// The host registers without osVersion, so its row shows —.
	host := dialPeer(t, c.server)
	send(t, host, map[string]any{
		"type": typeRegisterHost, "name": "Mac mini", "installationId": "host-1",
		"deviceCredential": testCredential(roleHost, "host-1"), "protocolVersion": 2, "appVersion": "0.3",
	})
	expectDeviceList(t, controller,
		device{Role: roleController, InstallationID: "controller-1", Name: "MacBook", Online: true},
		device{Role: roleHost, InstallationID: "host-1", Name: "Mac mini", Online: true},
	)

	_, page := c.get(owner, "/")
	if !strings.Contains(page, `<th scope="col">系统版本</th>`) {
		t.Fatal("the device table has no system version column")
	}
	if row := consoleDeviceRow(t, page, "MacBook"); !strings.Contains(row, `<td data-column="os">Version 26.1 (Build 25B78)</td>`) {
		t.Errorf("controller row does not show its system version: %s", row)
	}
	if row := consoleDeviceRow(t, page, "Mac mini"); !strings.Contains(row, `<td data-column="os">—</td>`) {
		t.Errorf("host without a system version does not show a placeholder: %s", row)
	}
}

func TestAnOSVersionThatCannotBeShownIsDroppedWithoutClosing(t *testing.T) {
	for name, version := range map[string]string{
		"too long":      strings.Repeat("9", maxOSVersionBytes+1),
		"control":       "Version 26.1\n(Build 25B78)",
		"bidi override": "Version \u202e26.1",
	} {
		t.Run(name, func(t *testing.T) {
			c := newConsoleTest(t)
			owner := c.signInAdmin()
			controller := dialPeer(t, c.server)
			send(t, controller, registration{
				envelope: envelope{Type: typeRegisterController}, Name: "MacBook", InstallationID: "controller-1",
				DeviceCredential: testCredential(roleController, "controller-1"), OSVersion: version,
			})
			expectDeviceList(t, controller, device{Role: roleController, InstallationID: "controller-1", Name: "MacBook", Online: true})
			_, page := c.get(owner, "/")
			if row := consoleDeviceRow(t, page, "MacBook"); !strings.Contains(row, `<td data-column="os">—</td>`) {
				t.Errorf("an OS version that cannot be shown appears: %s", row)
			}
		})
	}
}

func TestRegistrationFixturesCarryTheOSVersion(t *testing.T) {
	for _, file := range []string{"register-host-credential.json", "register-controller-credential.json"} {
		data, err := os.ReadFile("../protocol/signaling/" + file)
		if err != nil {
			t.Fatal(err)
		}
		message, err := decodeMessage(data)
		if err != nil {
			t.Fatal(err)
		}
		if registration, ok := message.(*registration); !ok || registration.OSVersion != "Version 26.1 (Build 25B78)" {
			t.Fatalf("%s decoded %#v", file, message)
		}
	}
}

func TestConsoleShowsWhereEachDeviceConnectsFrom(t *testing.T) {
	c := newConsoleTest(t)
	owner := c.signInAdmin()
	controller := dialPeer(t, c.server)
	registerPeer(t, controller, typeRegisterController, "controller-1", "MacBook")
	receive[deviceList](t, controller)
	// The test server is on this machine, so it stands for a reverse proxy here.
	host := dialWithHeader(t, c.server.URL, http.Header{"X-Forwarded-For": {"198.51.100.9, 203.0.113.7"}})
	registerPeer(t, host, typeRegisterHost, "host-1", "Mac mini")
	receive[deviceList](t, controller)

	_, page := c.get(owner, "/")
	if !strings.Contains(page, `<th scope="col">来源 IP</th>`) {
		t.Fatal("the device table has no source address column")
	}
	if row := consoleDeviceRow(t, page, "MacBook"); !regexp.MustCompile(`<td data-column="source" title="端口 \d+">127\.0\.0\.1</td>`).MatchString(row) {
		t.Errorf("controller row does not show its address with the port on hover: %s", row)
	}
	// The proxy's own entry is the last one; the ones before it are whatever the client sent.
	if row := consoleDeviceRow(t, page, "Mac mini"); !strings.Contains(row, `<td data-column="source">203.0.113.7</td>`) {
		t.Errorf("host row does not show the address the proxy saw: %s", row)
	}

	// Offline, a device keeps the address it last connected from.
	host.CloseNow()
	expectDevicesEventually(t, controller,
		device{Role: roleController, InstallationID: "controller-1", Name: "MacBook", Online: true},
		device{Role: roleHost, InstallationID: "host-1", Name: "Mac mini", Online: false},
	)
	_, page = c.get(owner, "/")
	if row := consoleDeviceRow(t, page, "Mac mini"); !strings.Contains(row, "203.0.113.7") {
		t.Errorf("offline host row lost its address: %s", row)
	}
}

func TestOnlyALocalReverseProxyIsTrustedWithTheClientAddress(t *testing.T) {
	for _, test := range []struct {
		remote, forwarded string
		ip, port          string
	}{
		{"203.0.113.7:52814", "", "203.0.113.7", "52814"},
		// Anyone can send the header; only a proxy on this machine is believed.
		{"203.0.113.7:52814", "198.51.100.9", "203.0.113.7", "52814"},
		{"127.0.0.1:40000", "198.51.100.9, 203.0.113.7", "203.0.113.7", ""},
		{"[::1]:40000", " 2001:db8::7 ", "2001:db8::7", ""},
		{"127.0.0.1:40000", "", "127.0.0.1", "40000"},
		{"127.0.0.1:40000", "not an address", "127.0.0.1", "40000"},
		{"[2001:db8::1]:443", "", "2001:db8::1", "443"},
		{"[::ffff:203.0.113.7]:443", "", "203.0.113.7", "443"},
	} {
		request := httptest.NewRequest(http.MethodGet, "/ws", nil)
		request.RemoteAddr = test.remote
		if test.forwarded != "" {
			request.Header.Set("X-Forwarded-For", test.forwarded)
		}
		if got := sourceAddress(request); got.IP != test.ip || got.Port != test.port {
			t.Errorf("%s with X-Forwarded-For %q = %+v; want %s port %q", test.remote, test.forwarded, got, test.ip, test.port)
		}
	}
}

func TestConsoleShowsWhatEachHostReports(t *testing.T) {
	c := newConsoleTest(t)
	owner := c.signInAdmin()
	host, controller := connectTestDevices(t, c.server.URL)
	_, page := c.get(owner, "/")
	if !strings.Contains(page, `<th scope="col">主机上报</th>`) {
		t.Fatal("the device table has no host status column")
	}
	// A host that never reported shows a placeholder, like a controller.
	if row := consoleDeviceRow(t, page, "Mac mini"); !strings.Contains(row, `<td data-column="status">—</td>`) {
		t.Errorf("a host that never reported shows a status: %s", row)
	}

	startSession(t, host, controller)
	sendHostState(t, host, "inSession", "screenLocked", "accessibilityMissing", "screenRecordingMissing", "localUserActive", "hostScreenDimmed", "updating")
	receive[deviceList](t, controller)
	_, page = c.get(owner, "/")
	row := consoleDeviceRow(t, page, "Mac mini")
	// The labels and their order are the controller's host card's (DKS-276); an unknown code shows as is.
	labels := regexp.MustCompile(`<span title="[A-Za-z]+">([^<]+)</span>`).FindAllStringSubmatch(row, -1)
	var shown []string
	for _, label := range labels {
		shown = append(shown, label[1])
	}
	if want := []string{"正在更新", "MacBook 正在使用", "无法显示画面", "已锁屏", "只能看", "有人在用", "hostScreenDimmed"}; !slices.Equal(shown, want) {
		t.Errorf("host status = %q; want %q", shown, want)
	}
}

func TestHostStatusLabelsAreTheControllersHostCardLabels(t *testing.T) {
	source, err := os.ReadFile("../macOS/RemoteDesktopKit/Sources/ControllerCore/HostCardStatus.swift")
	if err != nil {
		t.Fatal(err)
	}
	// The cards' labels are `HostCardStatus.Label` and the controller's name followed by `inUseSuffix` (DKS-592);
	// ControllerCoreTests checks that the cards show no others.
	labels := regexp.MustCompile(`enum Label: String[^{]*\{([^}]*)\}`).FindStringSubmatch(string(source))
	suffix := regexp.MustCompile(`inUseSuffix = "([^"]+)"`).FindStringSubmatch(string(source))
	if labels == nil || suffix == nil {
		t.Fatal("HostCardStatus.swift has no Label enum or inUseSuffix")
	}
	app := []string{"%s" + suffix[1]}
	for _, match := range regexp.MustCompile(`\w+ = "([^"]+)"`).FindAllStringSubmatch(labels[1], -1) {
		app = append(app, match[1])
	}
	console := []string{hostInUseLabel}
	for _, status := range hostStatusOrder {
		console = append(console, hostStatusLabels[status])
	}
	slices.Sort(app)
	slices.Sort(console)
	if !slices.Equal(app, console) {
		t.Fatalf("console labels %q; the controller's host cards show %q", console, app)
	}
}

func TestIdleDevicesShowNormalDisconnectInConsole(t *testing.T) {
	for _, name := range []string{"Mac mini", "MacBook"} {
		t.Run(name, func(t *testing.T) {
			c := newConsoleTest(t)
			owner := c.signInAdmin()
			host, controller := connectTestDevices(t, c.server.URL)
			connection := controller
			if name == "Mac mini" {
				connection = host
			}
			if err := connection.Close(websocket.StatusGoingAway, ""); err != nil {
				t.Fatal(err)
			}

			deadline := time.Now().Add(5 * time.Second)
			for {
				_, page := c.get(owner, "/")
				row := consoleDeviceRow(t, page, name)
				if strings.Contains(row, `class="status offline"`) {
					cell := regexp.MustCompile(`<td data-column="disconnect"[^>]*>[^<]*</td>`).FindString(row)
					if !strings.Contains(cell, ">正常断开</td>") {
						t.Errorf("device row does not show a normal disconnect: %s", cell)
					}
					break
				}
				if time.Now().After(deadline) {
					t.Fatalf("device row did not go offline: %s", row)
				}
				time.Sleep(10 * time.Millisecond)
			}
		})
	}
}

func TestDisconnectDuringSessionShowsSessionEndInConsole(t *testing.T) {
	c := newConsoleTest(t)
	owner := c.signInAdmin()
	host, controller := connectTestDevices(t, c.server.URL)
	id := startSession(t, host, controller)
	if err := controller.Close(websocket.StatusGoingAway, ""); err != nil {
		t.Fatal(err)
	}
	expect(t, host, sessionEnded{
		envelope: envelope{Type: typeSessionEnded}, SessionID: id, Reason: reasonControllerDisconnected,
	})

	_, page := c.get(owner, "/")
	for _, name := range []string{"Mac mini", "MacBook"} {
		row := consoleDeviceRow(t, page, name)
		if !regexp.MustCompile(`<td data-column="disconnect" title="[^"]+">控制端断开了会话</td>`).MatchString(row) {
			t.Errorf("%s row does not show the session end: %s", name, row)
		}
	}
}

func TestEndedSessionsStayInRecentSessionsWithTheirReason(t *testing.T) {
	c := newConsoleTest(t)
	owner := c.signInAdmin()
	host, controller := connectTestDevices(t, c.server.URL)
	_, page := c.get(owner, "/")
	if recent := consoleSection(t, page, "recent-sessions"); !strings.Contains(recent, "还没有结束的会话。") {
		t.Fatalf("a fresh service lists ended sessions: %s", recent)
	}

	before := time.Now().Truncate(time.Millisecond)
	id := startSession(t, host, controller)
	ended := sessionEnded{envelope: envelope{Type: typeSessionEnded}, SessionID: id, Reason: reasonRelayUnreachable}
	send(t, controller, ended)
	receive[sessionEnded](t, host)
	after := time.Now()

	_, page = c.get(owner, "/")
	recent := consoleSection(t, page, "recent-sessions")
	row := regexp.MustCompile(`<tr>\s*<td>MacBook</td>\s*<td>Mac mini</td>\s*` +
		`<td>\s*<time datetime="([^"]+)" data-started>[^<]+</time>\s*</td>\s*` +
		`<td>\s*<time datetime="([^"]+)" data-ended>[^<]+</time>\s*</td>\s*` +
		`<td>不到 1 分钟</td>\s*<td data-column="last-quality">—</td>\s*<td data-column="average-rtt">—</td>\s*` +
		`<td data-column="relay">—</td>\s*<td>([^<]+)</td>\s*</tr>`).FindStringSubmatch(recent)
	if row == nil {
		t.Fatalf("recent sessions do not list the ended session: %s", recent)
	}
	for _, at := range row[1:3] {
		if parsed, err := time.Parse(time.RFC3339Nano, at); err != nil || parsed.Before(before) || parsed.After(after) {
			t.Errorf("session time %q is outside [%v, %v]", at, before, after)
		}
	}
	// The App's wording, without its 「已断开（…）」 frame.
	if want := "无法建立连接：直连不通，也连不上 TURN 中继"; row[3] != want {
		t.Errorf("end reason = %q; want %q", row[3], want)
	}
	// Both devices show it as their last disconnect.
	for _, name := range []string{"MacBook", "Mac mini"} {
		if device := consoleDeviceRow(t, page, name); !regexp.MustCompile(`<td data-column="disconnect" title="[^"]+">无法建立连接：直连不通，也连不上 TURN 中继</td>`).MatchString(device) {
			t.Errorf("%s row does not show its last disconnect: %s", name, device)
		}
	}
	if !strings.Contains(consoleSection(t, page, "sessions"), "当前没有会话。") {
		t.Error("the ended session is still a current one")
	}

	// A host that loses its connection shows that as its last disconnect.
	host.CloseNow()
	receive[deviceList](t, controller)
	_, page = c.get(owner, "/")
	if device := consoleDeviceRow(t, page, "Mac mini"); !strings.Contains(device, ">网络中断或心跳超时</td>") {
		t.Errorf("host row does not show the network interruption: %s", device)
	}
}

func TestRecentSessionsKeepTheLatestFifty(t *testing.T) {
	c := newConsoleTest(t)
	owner := c.signInAdmin()
	host, controller := connectTestDevices(t, c.server.URL)
	for range maxRecentSessions + 1 {
		id := startSession(t, host, controller)
		send(t, controller, sessionEnded{envelope: envelope{Type: typeSessionEnded}, SessionID: id, Reason: reasonPeerEnded})
		receive[sessionEnded](t, host)
	}
	// The last one ends differently, so it shows whether the newest comes first.
	id := startSession(t, host, controller)
	send(t, host, sessionEnded{envelope: envelope{Type: typeSessionEnded}, SessionID: id, Reason: reasonHostEndedSession})
	receive[sessionEnded](t, controller)

	_, page := c.get(owner, "/")
	rows := regexp.MustCompile(`<td>(会话已结束|Mac mini 上有人断开了会话)</td>\s*</tr>`).FindAllStringSubmatch(consoleSection(t, page, "recent-sessions"), -1)
	if maxRecentSessions != 50 || len(rows) != maxRecentSessions {
		t.Fatalf("recent sessions list %d of %d; want %d", len(rows), maxRecentSessions+2, 50)
	}
	if rows[0][1] != "Mac mini 上有人断开了会话" {
		t.Errorf("the newest session is not listed first: %q", rows[0][1])
	}
}

func TestEveryEndReasonShowsTheAppsWording(t *testing.T) {
	for reason, want := range map[disconnectReason]string{
		reasonPeerEnded:              "会话已结束",
		reasonHostEndedSession:       "Mac mini 上有人断开了会话",
		reasonHostUpdating:           "Mac mini 正在安装更新，会话已结束",
		reasonNetworkPathChanged:     "网络中断",
		reasonControllerDisconnected: "控制端断开了会话",
		reasonRelayNotConfigured:     "无法建立连接：直连不通，Go 服务没有配置 TURN 中继",
		"somethingNew":               "其他原因",
	} {
		if got := endReasonText(reason); got != want {
			t.Errorf("endReasonText(%s) = %q; want %q", reason, got, want)
		}
	}
	// Every reason the Go service accepts has the App's wording.
	for _, reason := range []disconnectReason{reasonPeerEnded, reasonHostDisconnected, reasonHostEndedSession, reasonHostUpdating,
		reasonControllerDisconnected, reasonNetworkInterrupted, reasonNetworkPathChanged, reasonSharedDisplayChanged,
		reasonHostBusy, reasonHostScreenRecordingMissing, reasonHostAccessibilityMissing, reasonHostPermissionsMissing,
		reasonRelayNotConfigured, reasonRelayUnreachable} {
		if _, ok := appDisconnectReasonLabels[reason]; !ok {
			t.Errorf("no App wording for %s", reason)
		}
	}
}

func TestShareCodeSessionsAreMarkedAndThePageHoldsNoSecret(t *testing.T) {
	c := newConsoleTest(t)
	owner := c.signInAdmin()
	turn := turnConfig{urls: []string{"turn:relay.example.test:3478"}, sharedSecret: "TURN-SHARED-SECRET-VALUE"}
	c.signaling.mu.Lock()
	c.signaling.shareCodes = c.store
	c.signaling.turn = turn
	c.signaling.mu.Unlock()
	if _, err := c.store.createAccount("guest@example.com", "guest password"); err != nil {
		t.Fatal(err)
	}
	login := func(email, password string, role deviceRole, installationID, name string) string {
		credential, _, err := c.store.login(email, password, deviceInfo{Role: role, InstallationID: installationID, Name: name})
		if err != nil {
			t.Fatal(err)
		}
		return credential
	}
	hostCredential := login("owner@example.com", "owner password", roleHost, "host-1", "Mac mini")
	guestCredential := login("guest@example.com", "guest password", roleController, "guest-1", "Guest MacBook")
	host := dialPeer(t, c.server)
	send(t, host, map[string]any{"type": typeRegisterHost, "installationId": "host-1", "name": "Mac mini",
		"deviceCredential": hostCredential})
	receiveType[shareCodeState](t, host, typeShareCodeState)
	send(t, host, map[string]any{"type": typeCreateShareCode})
	code := receiveType[shareCode](t, host, typeShareCode)
	guest := dialPeer(t, c.server)
	send(t, guest, map[string]any{"type": typeRegisterController, "installationId": "guest-1", "name": "Guest MacBook",
		"deviceCredential": guestCredential})
	receiveType[deviceList](t, guest, typeDeviceList)
	send(t, guest, map[string]any{"type": typeUseShareCode, "code": code.Code})
	receiveType[shareCodeAccepted](t, guest, typeShareCodeAccepted)
	requestSession(t, guest)
	started := receiveType[sessionStarted](t, guest, typeSessionStarted)
	receiveType[sessionStarted](t, host, typeSessionStarted)

	_, during := c.get(owner, "/")
	shared := regexp.MustCompile(`<tr class="shared">\s*<td>` + regexp.QuoteMeta(guestLabel) + `</td>\s*<td>Mac mini</td>`)
	if !shared.MatchString(consoleSection(t, during, "sessions")) {
		t.Errorf("the current share code session is not marked: %s", consoleSection(t, during, "sessions"))
	}
	send(t, guest, sessionEnded{envelope: envelope{Type: typeSessionEnded}, SessionID: started.SessionID, Reason: reasonPeerEnded})
	receiveType[sessionEnded](t, host, typeSessionEnded)
	_, after := c.get(owner, "/")
	if !shared.MatchString(consoleSection(t, after, "recent-sessions")) {
		t.Errorf("the ended share code session is not marked: %s", consoleSection(t, after, "recent-sessions"))
	}

	normalized, _ := normalizeShareCode(code.Code)
	secrets := []string{hostCredential, guestCredential, digest(hostCredential), digest(guestCredential),
		code.Code, normalized, digest(normalized), code.CodeID, turn.sharedSecret, started.SessionID}
	for _, server := range started.ICEServers {
		secrets = append(secrets, *server.Credential)
	}
	c.store.mu.Lock()
	for _, account := range c.store.data.Accounts {
		secrets = append(secrets, account.PasswordHash)
	}
	secrets = append(secrets, c.store.data.Admin.PasswordHash)
	c.store.mu.Unlock()
	c.signaling.mu.Lock()
	for _, entry := range c.signaling.devices {
		if entry.resumeKey != "" {
			secrets = append(secrets, entry.resumeKey)
		}
	}
	c.signaling.mu.Unlock()
	for _, page := range []string{during, after} {
		for _, secret := range secrets {
			if secret != "" && strings.Contains(page, secret) {
				t.Errorf("the console page contains the secret %q", secret)
			}
		}
	}
}

func TestOverviewCountsDevicesSessionsAndUsers(t *testing.T) {
	c := newConsoleTest(t)
	owner := c.signInAdmin()
	host, controller := connectTestDevices(t, c.server.URL)
	second := dialPeer(t, c.server)
	registerPeer(t, second, typeRegisterHost, "host-2", "iMac")
	receive[deviceList](t, controller)
	second.CloseNow()
	receive[deviceList](t, controller)
	// A user's controller that signed in but never registered counts as an offline controller.
	if _, _, err := c.store.login("owner@example.com", "owner password",
		deviceInfo{Role: roleController, InstallationID: "laptop", Name: "Owner laptop"}); err != nil {
		t.Fatal(err)
	}
	if _, err := c.store.createAccount("friend@example.com", "friend password"); err != nil {
		t.Fatal(err)
	}
	startSession(t, host, controller)

	_, page := c.get(owner, "/")
	cards := overviewCards(t, page)
	for name, want := range map[string]string{
		"hosts": "1 / 2", "controllers": "1 / 2", "sessions": "1", "users": "2",
	} {
		if cards[name].value != want {
			t.Errorf("overview %s = %q; want %q", name, cards[name].value, want)
		}
	}
	// Until the controller reports its session's path (DKS-512), how many go through the relay is unknown.
	if cards["sessions"].detail != "走中继 —" {
		t.Errorf("relayed sessions = %q; want a placeholder", cards["sessions"].detail)
	}
}

func TestOverviewShowsTheServiceVersionAndUptime(t *testing.T) {
	c := newConsoleTest(t)
	owner := c.signInAdmin()
	c.clock.advance(2*time.Hour + 5*time.Minute)
	_, page := c.get(owner, "/")
	card := overviewCards(t, page)["service"]
	if card.value != serviceVersion() || card.value == "" {
		t.Errorf("service version = %q; want %q", card.value, serviceVersion())
	}
	if want := fmt.Sprintf("协议 %d · 已运行 2 小时 5 分", serviceProtocolVersion); card.detail != want {
		t.Errorf("service detail = %q; want %q", card.detail, want)
	}
	// A console session lasts 12 hours, so sign in again.
	c.clock.advance(3 * 24 * time.Hour)
	owner, _, _ = c.signIn(adminUsername, testAdminPassword)
	_, page = c.get(owner, "/")
	if detail := overviewCards(t, page)["service"].detail; !strings.HasSuffix(detail, "已运行 3 天 2 小时") {
		t.Errorf("service detail after days = %q", detail)
	}
}

func TestOverviewShowsTheCertificateExpiryAndAlertsWithinFourteenDays(t *testing.T) {
	c := newConsoleTest(t)
	owner := c.signInAdmin()
	_, page := c.get(owner, "/")
	if card := overviewCards(t, page)["certificate"]; card.value != "未启用 TLS" || card.alert {
		t.Errorf("certificate without TLS = %+v", card)
	}

	now := c.clock.Now()
	for _, test := range []struct {
		expiry time.Time
		value  string
		detail string
		alert  bool
	}{
		{now.Add(14*24*time.Hour + time.Hour), "2026-12-13", "还剩 14 天", false},
		{now.Add(14*24*time.Hour - time.Hour), "2026-12-12", "还剩 13 天", true},
		{now.Add(time.Hour), "2026-11-29", "不到 1 天", true},
		{now.Add(-time.Hour), "2026-11-28", "已过期", true},
	} {
		c.certificateExpiry.Store(&test.expiry)
		_, page := c.get(owner, "/")
		card := overviewCards(t, page)["certificate"]
		if card.value != test.value || card.detail != test.detail || card.alert != test.alert {
			t.Errorf("certificate expiring %v = %+v; want %q %q alert %v", test.expiry, card, test.value, test.detail, test.alert)
		}
	}
}
