package main

import (
	"bufio"
	"bytes"
	"context"
	"encoding/csv"
	"encoding/json"
	"io"
	"log"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/coder/websocket"
)

// flushEvents waits until everything recorded so far is written to the event files.
func flushEvents(t *testing.T, events *eventLog) {
	t.Helper()
	at := events.position()
	events.waitWritten(at.seq, 5*time.Second)
	events.mu.Lock()
	written := events.written
	events.mu.Unlock()
	if written < at.seq {
		t.Fatalf("events up to %d were not written; written %d", at.seq, written)
	}
}

// eventLines returns every line of every event file in dataDir's events/, oldest file first.
func eventLines(t *testing.T, dataDir string) []string {
	t.Helper()
	names, err := filepath.Glob(filepath.Join(dataDir, eventLogDirname, "*.jsonl"))
	if err != nil {
		t.Fatal(err)
	}
	slices.Sort(names)
	var lines []string
	for _, name := range names {
		data, err := os.ReadFile(name)
		if err != nil {
			t.Fatal(err)
		}
		for line := range strings.SplitSeq(strings.TrimSpace(string(data)), "\n") {
			if line != "" {
				lines = append(lines, line)
			}
		}
	}
	return lines
}

func decodeEvents(t *testing.T, lines []string) []event {
	t.Helper()
	var events []event
	for _, line := range lines {
		var e event
		if err := json.Unmarshal([]byte(line), &e); err != nil {
			t.Fatalf("event line %q does not decode: %v", line, err)
		}
		events = append(events, e)
	}
	return events
}

func findEvent(events []event, kind eventType, match func(event) bool) (event, bool) {
	for _, e := range events {
		if e.Type == kind && (match == nil || match(e)) {
			return e, true
		}
	}
	return event{}, false
}

// apiLogin signs a device in through the account API and returns the status and the credential.
func (c *consoleTest) apiLogin(email, password string, device deviceInfo) (int, string) {
	c.t.Helper()
	body, _ := json.Marshal(loginRequest{Email: email, Password: password, Device: device})
	response, err := http.Post(c.server.URL+"/api/accounts/login", "application/json", bytes.NewReader(body))
	if err != nil {
		c.t.Fatal(err)
	}
	defer response.Body.Close()
	var answer loginResponse
	_ = json.NewDecoder(response.Body).Decode(&answer)
	return response.StatusCode, answer.DeviceCredential
}

func (c *consoleTest) connect(kind messageType, installationID, name, credential string, extra map[string]any) *websocket.Conn {
	c.t.Helper()
	connection := dialPeer(c.t, c.server)
	message := map[string]any{"type": kind, "installationId": installationID, "name": name, "deviceCredential": credential}
	for key, value := range extra {
		message[key] = value
	}
	send(c.t, connection, message)
	return connection
}

var flashValuePattern = regexp.MustCompile(`<code>([^<]+)</code>`)

func TestEveryKindOfEventIsRecordedAndNoneHoldsASecret(t *testing.T) {
	const turnSecret = "turn shared secret 7Q2"
	registryDir := t.TempDir()
	c := newConfiguredConsoleTest(t, func(s *signaling, store *accountStore) {
		s.shareCodes = store
		s.turn = turnConfig{urls: []string{"turn:turn.example.com:3478"}, sharedSecret: turnSecret}
		if err := s.loadDeviceRegistry(registryDir); err != nil {
			t.Fatal(err)
		}
	})
	events := c.signaling.events
	secrets := []string{turnSecret, testAdminPassword, initialAdminPassword, "owner password"}
	keep := func(values ...string) {
		for _, value := range values {
			secrets = append(secrets, value, digest(value))
		}
	}

	// The Go service starts; the admin signs in, changes the initial password and fails once.
	recordServiceStarted(events)
	owner := c.signInAdmin()
	ownerID := c.store.accounts()[0].ID
	c.signIn(adminUsername, "wrong admin guess")
	keep("wrong admin guess")
	c.post(owner, "/admin/accounts", url.Values{"email": {"guest@example.com"}, "password": {"guest password"}})
	keep("guest password")

	// Sign-ins through the account API: a wrong password, the limit, and two devices that succeed.
	if status, _ := c.apiLogin("owner@example.com", "wrong password guess", deviceInfo{Role: roleHost, InstallationID: "host-1", Name: "Mac mini"}); status != http.StatusUnauthorized {
		t.Fatalf("a wrong password returned %d", status)
	}
	keep("wrong password guess")
	for range maxFailuresPerAccount {
		c.apiLogin("nobody@example.com", "guess", deviceInfo{Role: roleController, InstallationID: "x", Name: "X"})
	}
	if status, _ := c.apiLogin("nobody@example.com", "guess", deviceInfo{Role: roleController, InstallationID: "x", Name: "X"}); status != http.StatusTooManyRequests {
		t.Fatalf("the sixth wrong password returned %d; want the limit", status)
	}
	_, hostCredential := c.apiLogin("owner@example.com", "owner password", deviceInfo{Role: roleHost, InstallationID: "host-1", Name: "Mac mini"})
	_, controllerCredential := c.apiLogin("owner@example.com", "owner password", deviceInfo{Role: roleController, InstallationID: "controller-1", Name: "MacBook"})
	_, guestCredential := c.apiLogin("guest@example.com", "guest password", deviceInfo{Role: roleController, InstallationID: "guest-1", Name: "Guest MacBook"})
	if hostCredential == "" || controllerCredential == "" || guestCredential == "" {
		t.Fatal("a sign-in returned no credential")
	}
	keep(hostCredential, controllerCredential, guestCredential)

	// Registrations whose credential does not work, or that have none.
	revoked := c.connect(typeRegisterController, "stale-1", "Old MacBook", "not-a-credential-4Z", nil)
	expectCloseReason(t, revoked, invalidDeviceCredential, "device credential rejected")
	keep("not-a-credential-4Z")
	unsigned := dialPeer(t, c.server)
	send(t, unsigned, map[string]any{"type": typeRegisterController, "installationId": "old-2", "name": "Older MacBook"})
	expectUpgradeRequired(t, unsigned, signInRequiredReason)

	// The devices come online; the host creates its share code and replaces it.
	host := c.connect(typeRegisterHost, "host-1", "Mac mini", hostCredential, nil)
	receiveType[shareCodeState](t, host, typeShareCodeState)
	controller := c.connect(typeRegisterController, "controller-1", "MacBook", controllerCredential, nil)
	receive[deviceList](t, controller)
	var codes []string
	for range 2 {
		send(t, host, map[string]any{"type": typeCreateShareCode})
		created := receiveType[shareCode](t, host, typeShareCode)
		normalized, _ := normalizeShareCode(created.Code)
		codes = append(codes, created.Code, normalized)
		keep(created.Code, normalized, created.CodeID)
	}

	// Another account's controller tries a wrong code, then uses the current one.
	guest := c.connect(typeRegisterController, "guest-1", "Guest MacBook", guestCredential, nil)
	receive[deviceList](t, guest)
	send(t, guest, map[string]any{"type": typeUseShareCode, "code": "0000-0000-0000"})
	keep("0000-0000-0000", "000000000000")
	receiveType[shareCodeRejected](t, guest, typeShareCodeRejected)
	send(t, guest, map[string]any{"type": typeUseShareCode, "code": codes[2]})
	receiveType[shareCodeAccepted](t, guest, typeShareCodeAccepted)

	// A session: a request for a host that is not there, then one that starts, reports and ends.
	settle(t, controller)
	send(t, controller, sessionRequest{envelope: envelope{Type: typeSessionRequest}, HostInstallationID: "host-1"})
	started := receiveType[sessionStarted](t, controller, typeSessionStarted)
	receiveType[sessionStarted](t, host, typeSessionStarted)
	keep(started.SessionID)
	for _, server := range started.ICEServers {
		if server.Username != nil {
			keep(*server.Username, *server.Credential)
		}
	}
	stats, err := os.ReadFile("../protocol/signaling/session-stats.json")
	if err != nil {
		t.Fatal(err)
	}
	if err := controller.Write(t.Context(), websocket.MessageText, withSessionID(t, stats, started.SessionID)); err != nil {
		t.Fatal(err)
	}
	settle(t, controller)
	send(t, controller, sessionEnded{envelope: envelope{Type: typeSessionEnded}, SessionID: started.SessionID, Reason: reasonPeerEnded})
	receiveType[sessionEnded](t, host, typeSessionEnded)

	// The resume keys the registry gave the devices.
	registry, err := os.ReadFile(filepath.Join(registryDir, deviceRegistryFilename))
	if err != nil {
		t.Fatal(err)
	}
	var saved []savedDevice
	if err := json.Unmarshal(registry, &saved); err != nil {
		t.Fatal(err)
	}
	for _, device := range saved {
		if device.ResumeKey == "" {
			t.Fatalf("%s has no resume key", device.InstallationID)
		}
		keep(device.ResumeKey)
	}

	// A controller of another account disconnects normally.
	other := c.connect(typeRegisterController, "controller-2", "iMac", testCredential(roleController, "controller-2"), nil)
	receive[deviceList](t, other)
	other.Close(websocket.StatusNormalClosure, "")

	// The host signs out, which retires its code; the admin resets the owner's password, removes the
	// host and deletes the guest.
	send(t, host, map[string]any{"type": typeDeleteShareCode})
	receiveType[shareCodeRevoked](t, guest, typeShareCodeRevoked)
	c.post(owner, "/admin/accounts/reset-password", url.Values{"accountId": {ownerID}})
	_, page := c.get(owner, "/")
	flash := flashValuePattern.FindStringSubmatch(page)
	if flash == nil {
		t.Fatal("the reset password was not shown")
	}
	keep(flash[1])
	expectCloseReason(t, controller, invalidDeviceCredential, "device credential revoked")
	c.post(owner, "/admin/devices/remove", url.Values{"role": {string(roleHost)}, "installationId": {"host-1"}})
	expectCloseReason(t, host, deviceRemoved, "device removed by the admin")
	guestID := ""
	for _, account := range c.store.accounts() {
		if account.Email == "guest@example.com" {
			guestID = account.ID
		}
	}
	c.post(owner, "/admin/accounts/delete", url.Values{"accountId": {guestID}})
	expectCloseReason(t, guest, deviceRemoved, "device removed by the admin")
	recordServiceStopped(events, true)

	// The disconnects of the closed connections reach the log asynchronously.
	deadline := time.Now().Add(5 * time.Second)
	var recorded []event
	var lines []string
	for {
		flushEvents(t, events)
		lines = eventLines(t, c.dataDir)
		recorded = decodeEvents(t, lines)
		offline := 0
		for _, e := range recorded {
			if e.Type == eventDeviceOffline {
				offline++
			}
		}
		if offline >= 4 || time.Now().After(deadline) {
			break
		}
		time.Sleep(10 * time.Millisecond)
	}

	for _, known := range eventTypes {
		if known.Type == eventLogFull {
			continue // TestADayFileStopsGrowingAtItsLimit
		}
		if _, ok := findEvent(recorded, known.Type, nil); !ok {
			t.Errorf("no %s (%s) event was recorded", known.Type, known.Label)
		}
	}
	allowed := []string{"id", "time", "type", "account", "device", "role", "ip", "result", "reason", "peer",
		"peerRole", "peerAccount", "durationSeconds", "quality", "count"}
	for _, line := range lines {
		for _, secret := range secrets {
			if secret != "" && strings.Contains(line, secret) {
				t.Errorf("event %s holds the secret %q", line, secret)
			}
		}
		var fields map[string]json.RawMessage
		if err := json.Unmarshal([]byte(line), &fields); err != nil {
			t.Fatal(err)
		}
		for key := range fields {
			if !slices.Contains(allowed, key) {
				t.Errorf("event %s has the field %q", line, key)
			}
		}
	}

	// Failed sign-ins tell a wrong password, the limit and a credential that stopped working apart.
	for _, reason := range []string{loginWrongPassword, loginRateLimited, loginCredentialRevoked, loginNoCredential} {
		if _, ok := findEvent(recorded, eventLoginFailed, func(e event) bool { return e.Reason == reason }); !ok {
			t.Errorf("no failed sign-in says %q", reason)
		}
	}
	wrong, _ := findEvent(recorded, eventLoginFailed, func(e event) bool { return e.Reason == loginWrongPassword })
	if wrong.Account != "owner@example.com" || wrong.Device != "Mac mini" || wrong.Role != roleHost || wrong.IP != "127.0.0.1" {
		t.Errorf("the wrong password was recorded as %+v", wrong)
	}
	ended, _ := findEvent(recorded, eventSessionEnded, nil)
	if ended.Account != "owner@example.com" || ended.Device != "MacBook" || ended.Peer != "Mac mini" ||
		ended.Reason != endReasonText(reasonPeerEnded) || ended.DurationSeconds == nil ||
		!strings.HasPrefix(ended.Quality, "中继（本地 relay，远端 srflx） · 18.5 ms · 8.21 Mb/s · 59.8 fps") ||
		!strings.Contains(ended.Quality, "平均延迟 18.5 ms") {
		t.Errorf("the session end was recorded as %+v", ended)
	}
	used, _ := findEvent(recorded, eventShareCodeUsed, nil)
	if used.Account != "guest@example.com" || used.Peer != "Mac mini" || used.PeerAccount != "owner@example.com" {
		t.Errorf("the share code use was recorded as %+v", used)
	}
	for _, want := range []struct {
		device, reason string
	}{{"iMac", offlineClosed}, {"MacBook", offlineSignedOut}, {"Mac mini", offlineRemoved}, {"Guest MacBook", offlineUserDeleted}} {
		if _, ok := findEvent(recorded, eventDeviceOffline, func(e event) bool {
			return e.Device == want.device && e.Reason == want.reason
		}); !ok {
			t.Errorf("%s going offline was not recorded with %q", want.device, want.reason)
		}
	}
	if removed, _ := findEvent(recorded, eventDeviceRemoved, nil); removed.Device != "Mac mini" || removed.Account != "owner@example.com" {
		t.Errorf("the device removal was recorded as %+v", removed)
	}
}

func TestEventFilesArePrivateDailyAndKeptFor30Days(t *testing.T) {
	dataDir := t.TempDir()
	dir := filepath.Join(dataDir, eventLogDirname)
	if err := os.MkdirAll(dir, 0o755); err != nil {
		t.Fatal(err)
	}
	for _, name := range []string{"2026-10-30.jsonl", "2026-10-31.jsonl", "2025-01-01.jsonl", "notes.txt"} {
		if err := os.WriteFile(filepath.Join(dir, name), []byte("{}\n"), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	clock := &testClock{now: time.Date(2026, 11, 29, 23, 59, 0, 0, time.UTC)}
	events := startEventLog(dataDir, eventQueueSize, clock.Now)
	t.Cleanup(events.close)
	events.record(event{Type: eventServiceStarted})
	flushEvents(t, events)

	present := func() []string {
		entries, err := os.ReadDir(dir)
		if err != nil {
			t.Fatal(err)
		}
		var names []string
		for _, entry := range entries {
			names = append(names, entry.Name())
		}
		return names
	}
	if got, want := present(), []string{"2026-10-31.jsonl", "2026-11-29.jsonl", "notes.txt"}; !slices.Equal(got, want) {
		t.Fatalf("event files = %v; want %v: only today's and the 29 days' before it are kept", got, want)
	}
	info, err := os.Stat(dir)
	if err != nil || info.Mode().Perm() != 0o700 {
		t.Fatalf("events/ mode = %v (%v); want 0700", info.Mode().Perm(), err)
	}
	info, err = os.Stat(filepath.Join(dir, "2026-11-29.jsonl"))
	if err != nil || info.Mode().Perm() != 0o600 {
		t.Fatalf("event file mode = %v (%v); want 0600", info.Mode().Perm(), err)
	}

	// The next day's event goes to a new file, and the day that fell out of the 30 goes.
	clock.advance(2 * time.Minute)
	events.record(event{Type: eventServiceStopped})
	flushEvents(t, events)
	if got, want := present(), []string{"2026-11-29.jsonl", "2026-11-30.jsonl", "notes.txt"}; !slices.Equal(got, want) {
		t.Fatalf("event files = %v; want %v", got, want)
	}
	recorded := decodeEvents(t, eventLines(t, dataDir))
	if len(recorded) != 2 || recorded[0].Type != eventServiceStarted || recorded[1].Type != eventServiceStopped {
		t.Fatalf("recorded %+v", recorded)
	}
}

// captureLog collects what the standard logger prints while the test runs.
func captureLog(t *testing.T) func() string {
	t.Helper()
	var mu sync.Mutex
	var logs bytes.Buffer
	previous := log.Writer()
	log.SetOutput(writerFunc(func(p []byte) (int, error) {
		mu.Lock()
		defer mu.Unlock()
		return logs.Write(p)
	}))
	t.Cleanup(func() { log.SetOutput(previous) })
	return func() string {
		mu.Lock()
		defer mu.Unlock()
		return logs.String()
	}
}

type writerFunc func([]byte) (int, error)

func (f writerFunc) Write(p []byte) (int, error) { return f(p) }

func TestSignalingWorksWhenEventsCannotBeWritten(t *testing.T) {
	logs := captureLog(t)
	dataDir := t.TempDir()
	// A file where events/ belongs makes every write fail.
	if err := os.WriteFile(filepath.Join(dataDir, eventLogDirname), nil, 0o600); err != nil {
		t.Fatal(err)
	}
	s := newTestSignaling(turnConfig{})
	s.events = startEventLog(dataDir, eventQueueSize, time.Now)
	t.Cleanup(s.events.close)
	server := httptest.NewServer(s.handler())
	t.Cleanup(server.Close)

	host, controller := connectTestDevices(t, server.URL)
	for range 3 {
		id := startSession(t, host, controller)
		send(t, controller, sessionEnded{envelope: envelope{Type: typeSessionEnded}, SessionID: id, Reason: reasonPeerEnded})
		expect(t, host, sessionEnded{envelope: envelope{Type: typeSessionEnded}, SessionID: id, Reason: reasonPeerEnded})
	}
	host.Close(websocket.StatusNormalClosure, "")
	expectDeviceList(t, controller,
		device{Role: roleController, InstallationID: "controller-1", Name: "MacBook", Online: true},
		device{Role: roleHost, InstallationID: "host-1", Name: "Mac mini"})
	flushEvents(t, s.events)
	if position := s.events.position(); position.seq < 10 {
		t.Fatalf("recorded %d events; want the devices, sessions and disconnect", position.seq)
	}
	if failures := strings.Count(logs(), "event log: "); failures != 1 {
		t.Fatalf("logged %d event log failures; want one:\n%s", failures, logs())
	}
}

func TestAFullEventQueueDropsEventsWithoutBlocking(t *testing.T) {
	logs := captureLog(t)
	events := newIdleEventLog(t.TempDir(), 2, time.Now)
	finished := make(chan struct{})
	go func() {
		defer close(finished)
		for range 5 {
			events.record(event{Type: eventDeviceOnline})
		}
	}()
	select {
	case <-finished:
	case <-time.After(5 * time.Second):
		t.Fatal("record blocked on a full queue")
	}
	if dropped := events.dropped.Load(); dropped != 3 {
		t.Fatalf("dropped %d events; want 3", dropped)
	}
	if position := events.position(); position.seq != 2 {
		t.Fatalf("kept %d events; want 2", position.seq)
	}
	if count := strings.Count(logs(), "write queue is full"); count != 1 {
		t.Fatalf("logged the full queue %d times; want once", count)
	}
}

// eventRow is a row of the 「事件」 page.
type eventRow struct {
	id, kind, account, device, ip, result, reason, detail string
}

var eventRowPattern = regexp.MustCompile(`(?s)<tr data-event="([^"]+)">(.*?)</tr>`)
var eventCellPattern = regexp.MustCompile(`(?s)<td data-column="([a-z]+)"[^>]*>(.*?)</td>`)

func eventRows(t *testing.T, page string) []eventRow {
	t.Helper()
	var rows []eventRow
	for _, match := range eventRowPattern.FindAllStringSubmatch(page, -1) {
		cells := map[string]string{}
		for _, cell := range eventCellPattern.FindAllStringSubmatch(match[2], -1) {
			cells[cell[1]] = cell[2]
		}
		rows = append(rows, eventRow{id: match[1], kind: cells["type"], account: cells["account"], device: cells["device"],
			ip: cells["ip"], result: cells["result"], reason: cells["reason"], detail: cells["detail"]})
	}
	return rows
}

// recordAt records an event at a time of the test clock.
func (c *consoleTest) recordAt(at time.Time, e event) {
	e.Time = at
	c.signaling.events.record(e)
}

func TestSuccessfulAdminSignInsAlwaysNameAdminInTheEventLog(t *testing.T) {
	c := newConsoleTest(t)
	admin := c.signInAdmin()
	for _, username := range []string{"Admin", " admin ", " ADMIN "} {
		if _, response, _ := c.signIn(username, testAdminPassword); response.StatusCode != http.StatusSeeOther {
			t.Fatalf("sign-in as %q: %s", username, response.Status)
		}
	}

	flushEvents(t, c.signaling.events)
	status, page := c.get(admin, "/event-log?type=login.succeeded")
	rows := eventRows(t, page)
	if status != http.StatusOK || len(rows) != 4 {
		t.Fatalf("login event page returned %d and showed %d successful sign-ins; want four", status, len(rows))
	}
	for _, row := range rows {
		if row.kind != "登录成功" || row.account != "admin" {
			t.Errorf("sign-in event = %q for %q; want 登录成功 for admin", row.kind, row.account)
		}
	}
}

func TestTheEventPageFiltersByTypeAccountDeviceTimeAndIP(t *testing.T) {
	c := newConsoleTest(t)
	owner := c.signInAdmin()
	base := c.clock.Now()
	c.recordAt(base.Add(1*time.Minute), event{Type: eventDeviceOnline, Account: "owner@example.com", Device: "Mac mini", Role: roleHost, IP: "203.0.113.7"})
	c.recordAt(base.Add(2*time.Minute), event{Type: eventLoginFailed, Account: "guest@example.com", Device: "Guest MacBook", Role: roleController, IP: "198.51.100.20", Result: resultFailed, Reason: loginWrongPassword})
	c.recordAt(base.Add(3*time.Minute), event{Type: eventSessionEnded, Account: "owner@example.com", Device: "MacBook", Role: roleController, IP: "203.0.113.9", Peer: "Mac mini", PeerRole: roleHost, Reason: "会话已结束", DurationSeconds: new(int64(754))})
	c.recordAt(base.Add(26*time.Hour), event{Type: eventDeviceOffline, Account: "owner@example.com", Device: "Mac mini", Role: roleHost, IP: "203.0.113.7", Reason: offlineClosed})

	ids := func(path string) []string {
		t.Helper()
		status, page := c.get(owner, path)
		if status != http.StatusOK {
			t.Fatalf("%s returned %d", path, status)
		}
		var kinds []string
		for _, row := range eventRows(t, page) {
			kinds = append(kinds, row.kind)
		}
		return kinds
	}
	at := func(d time.Duration) string { return url.QueryEscape(base.Add(d).Format(time.RFC3339)) }
	for _, check := range []struct {
		path string
		want []string
	}{
		{"/event-log", []string{"设备下线", "会话结束", "登录失败", "设备上线", "修改 admin 密码", "登录成功"}},
		{"/event-log?type=device", []string{"设备下线", "设备上线"}},
		{"/event-log?type=login.failed", []string{"登录失败"}},
		{"/event-log?account=GUEST", []string{"登录失败"}},
		// The device filter matches the session's host too.
		{"/event-log?device=mac+mini", []string{"设备下线", "会话结束", "设备上线"}},
		{"/event-log?ip=203.0.113", []string{"设备下线", "会话结束", "设备上线"}},
		{"/event-log?from=" + at(90*time.Second) + "&to=" + at(3*time.Minute), []string{"会话结束", "登录失败"}},
		{"/event-log?from=" + at(time.Hour), []string{"设备下线"}},
		{"/event-log?type=session&account=owner&ip=203.0.113.9", []string{"会话结束"}},
		{"/event-log?type=shareCode", nil},
	} {
		if got := ids(check.path); !slices.Equal(got, check.want) {
			t.Errorf("%s shows %v; want %v", check.path, got, check.want)
		}
	}
	_, page := c.get(owner, "/event-log?type=session")
	rows := eventRows(t, page)
	if len(rows) != 1 || rows[0].detail != "主机 Mac mini · 时长 12 分钟" || rows[0].device != `MacBook<span class="muted"> · 控制端</span>` {
		t.Errorf("the session row is %+v", rows)
	}
	if !strings.Contains(page, `<option value="session" selected>`) {
		t.Error("the type filter does not keep its choice")
	}
	if _, page := c.get(owner, "/event-log?type=login.failed"); eventRows(t, page)[0].result != "失败" ||
		!strings.Contains(page, `<td data-column="result" class="failed">失败</td>`) {
		t.Error("a failed sign-in is not marked failed")
	}
}

func TestTheEventPageShowsTheLatest200NewestFirst(t *testing.T) {
	c := newConsoleTest(t)
	owner := c.signInAdmin()
	base := c.clock.Now()
	for i := range 250 {
		c.recordAt(base.Add(time.Duration(i)*time.Second), event{Type: eventDeviceOnline, Device: "MacBook"})
	}
	_, page := c.get(owner, "/event-log?type=device.online")
	rows := eventRows(t, page)
	if len(rows) != eventPageLimit {
		t.Fatalf("the page shows %d events; want %d", len(rows), eventPageLimit)
	}
	newest := regexp.MustCompile(`<time datetime="([^"]+)"`).FindAllStringSubmatch(page, -1)
	if newest[0][1] != base.Add(249*time.Second).Format("2006-01-02T15:04:05.000Z07:00") ||
		newest[199][1] != base.Add(50*time.Second).Format("2006-01-02T15:04:05.000Z07:00") {
		t.Fatalf("the page runs from %s to %s", newest[0][1], newest[199][1])
	}
}

func TestTheEventPageNeedsTheAdminAndEscapesEverything(t *testing.T) {
	c := newConsoleTest(t)
	signedOut := c.browser()
	if response, err := signedOut.Get(c.server.URL + "/event-log"); err != nil || response.StatusCode != http.StatusSeeOther {
		t.Fatalf("a signed-out /event-log returned %v %v; want a redirect to the sign-in", response.Status, err)
	}
	if status, _ := c.get(signedOut, "/event-log.csv"); status != http.StatusUnauthorized {
		t.Fatalf("a signed-out CSV export returned %d", status)
	}
	owner := c.signInAdmin()
	c.signaling.events.record(event{Type: eventDeviceOnline, Device: `<script>alert("name")</script>`, Account: `a"b<@example.com`})
	_, page := c.get(owner, "/event-log")
	if strings.Contains(page, `<script>alert(`) || !strings.Contains(page, `&lt;script&gt;alert(&#34;name&#34;)&lt;/script&gt;`) ||
		!strings.Contains(page, `a&#34;b&lt;@example.com`) {
		t.Fatal("the event page does not escape what devices send")
	}
}

func readCSV(t *testing.T, c *consoleTest, client *http.Client, path string) [][]string {
	t.Helper()
	response, err := client.Get(c.server.URL + path)
	if err != nil {
		t.Fatal(err)
	}
	defer response.Body.Close()
	if response.StatusCode != http.StatusOK || response.Header.Get("Content-Type") != "text/csv; charset=utf-8" ||
		!strings.HasPrefix(response.Header.Get("Content-Disposition"), `attachment; filename="mac-desktop-events-`) {
		t.Fatalf("CSV export returned %s %v", response.Status, response.Header)
	}
	data, _ := io.ReadAll(response.Body)
	body, bom := bytes.CutPrefix(data, []byte{0xEF, 0xBB, 0xBF})
	if !bom {
		t.Fatal("the CSV has no byte order mark")
	}
	records, err := csv.NewReader(bytes.NewReader(body)).ReadAll()
	if err != nil {
		t.Fatal(err)
	}
	return records
}

func TestCSVExportHasTheFilteredEventsAndNoFormulas(t *testing.T) {
	c := newConsoleTest(t)
	owner := c.signInAdmin()
	base := c.clock.Now()
	c.recordAt(base.Add(time.Minute), event{Type: eventDeviceOnline, Account: "=1+1@example.com", Device: "+SUM(A1)", Role: roleHost, IP: "-2", Reason: "@cmd", Peer: "\t=1", PeerRole: roleHost})
	c.recordAt(base.Add(90*time.Second), event{Type: eventDeviceOnline, Account: "a=1", Device: "1-2", Reason: "\r=1"})
	c.recordAt(base.Add(2*time.Minute), event{Type: eventDeviceOnline, Account: "owner@example.com", Device: "Mac mini", Role: roleHost, IP: "203.0.113.7"})
	c.recordAt(base.Add(3*time.Minute), event{Type: eventLoginFailed, Account: "owner@example.com", Device: "MacBook", Role: roleController, IP: "203.0.113.8", Result: resultFailed, Reason: loginRateLimited})
	for i := range 250 {
		c.recordAt(base.Add(time.Hour+time.Duration(i)*time.Second), event{Type: eventSessionRequested, Device: "MacBook"})
	}

	records := readCSV(t, c, owner, "/event-log.csv?type=device.online")
	want := [][]string{
		eventCSVHeader,
		// A tab or carriage return never reaches the log (DKS-540), so neither can start a formula.
		{base.Add(time.Minute).Format(time.RFC3339), "设备上线", "'=1+1@example.com", "'+SUM(A1)", "主机", "'-2", "成功", "'@cmd", "主机 ?=1"},
		{base.Add(90 * time.Second).Format(time.RFC3339), "设备上线", "a=1", "1-2", "", "", "成功", "?=1", ""},
		{base.Add(2 * time.Minute).Format(time.RFC3339), "设备上线", "owner@example.com", "Mac mini", "主机", "203.0.113.7", "成功", "", ""},
	}
	if !slices.EqualFunc(records, want, slices.Equal) {
		t.Fatalf("CSV = %q; want %q", records, want)
	}
	if records := readCSV(t, c, owner, "/event-log.csv?ip=203.0.113.8"); len(records) != 2 || records[1][7] != loginRateLimited {
		t.Fatalf("the IP filter exported %q", records)
	}
	// The export is not limited to the page's 200 (TestTheCSVExportStopsAtItsLimitAndSaysSo).
	if records := readCSV(t, c, owner, "/event-log.csv?type=session.requested"); len(records) != 251 {
		t.Fatalf("exported %d session requests; want 250", len(records)-1)
	}
	// The page links the export of its own filter.
	_, page := c.get(owner, "/event-log?type=login&ip=203.0.113.8")
	if !strings.Contains(page, `href="/event-log.csv?ip=203.0.113.8&amp;type=login"`) {
		t.Fatal("the page does not link the export of its filter")
	}
}

// streamEvents opens the page's update stream and returns the events it sends, as they arrive.
func streamEvents(t *testing.T, c *consoleTest, client *http.Client, query string, header http.Header) <-chan consoleEvent {
	t.Helper()
	ctx, cancel := context.WithCancel(t.Context())
	t.Cleanup(cancel)
	request, _ := http.NewRequestWithContext(ctx, http.MethodGet, c.server.URL+"/events?"+query, nil)
	for key, values := range header {
		request.Header[key] = values
	}
	streaming := *client
	streaming.Timeout = 0
	response, err := streaming.Do(request)
	if err != nil {
		t.Fatal(err)
	}
	if response.StatusCode != http.StatusOK {
		t.Fatalf("the stream returned %s", response.Status)
	}
	arrived := make(chan consoleEvent, 16)
	go func() {
		defer response.Body.Close()
		defer close(arrived)
		scanner := bufio.NewScanner(response.Body)
		kind := ""
		for scanner.Scan() {
			line := scanner.Text()
			if name, ok := strings.CutPrefix(line, "event: "); ok {
				kind = name
			} else if data, ok := strings.CutPrefix(line, "data: "); ok && kind == "log" {
				var shown consoleEvent
				if json.Unmarshal([]byte(data), &shown) == nil {
					arrived <- shown
				}
			} else if line == "" {
				kind = ""
			}
		}
	}()
	return arrived
}

func nextStreamed(t *testing.T, arrived <-chan consoleEvent) consoleEvent {
	t.Helper()
	select {
	case shown, ok := <-arrived:
		if !ok {
			t.Fatal("the stream ended")
		}
		return shown
	case <-time.After(5 * time.Second):
		t.Fatal("no event arrived on the stream")
	}
	return consoleEvent{}
}

var livePattern = regexp.MustCompile(`data-live="/events\?([^"]+)"`)

func TestNewEventsArriveOnTheStreamWithThePagesFilter(t *testing.T) {
	c := newConsoleTest(t)
	owner := c.signInAdmin()
	c.signaling.events.record(event{Type: eventDeviceOnline, Device: "before the page"})
	_, page := c.get(owner, "/event-log?type=device")
	live := livePattern.FindStringSubmatch(page)
	if live == nil {
		t.Fatal("the event page has no update stream")
	}
	query := strings.ReplaceAll(live[1], "&amp;", "&")
	arrived := streamEvents(t, c, owner, query, nil)

	c.signaling.events.record(event{Type: eventLoginFailed, Device: "not a device event", Result: resultFailed})
	c.signaling.events.record(event{Type: eventDeviceOffline, Device: `<b>Mac mini</b>`, Role: roleHost, IP: "203.0.113.7", Reason: offlineInterrupted})
	shown := nextStreamed(t, arrived)
	if shown.TypeLabel != "设备下线" || shown.Device != `<b>Mac mini</b>` || shown.Role != "主机" || shown.Reason != offlineInterrupted ||
		shown.ID == "" || shown.Time.IsZero() {
		t.Fatalf("streamed %+v", shown)
	}

	// After a reconnect the stream continues after the last event it sent.
	again := streamEvents(t, c, owner, query, http.Header{"Last-Event-ID": {shown.ID}})
	c.signaling.events.record(event{Type: eventDeviceOnline, Device: "after the reconnect"})
	if next := nextStreamed(t, again); next.Device != "after the reconnect" {
		t.Fatalf("after a reconnect the stream sent %+v", next)
	}
}

func TestTheOverviewWarnsOfTenFailedSignInsFromOneAddressInFiveMinutes(t *testing.T) {
	c := newConsoleTest(t)
	owner := c.signInAdmin()
	alerts := regexp.MustCompile(`data-login-alert="([^"]+)">([^<]+)<`)
	for i := range loginAlertThreshold - 1 {
		c.apiLogin("user"+string(rune('a'+i))+"@example.com", "wrong guess", deviceInfo{Role: roleController, InstallationID: "x", Name: "X"})
	}
	if _, page := c.get(owner, "/"); alerts.MatchString(page) {
		t.Fatal("nine failed sign-ins already show the warning")
	}
	c.clock.advance(4 * time.Minute)
	c.apiLogin("last@example.com", "wrong guess", deviceInfo{Role: roleController, InstallationID: "x", Name: "X"})
	_, page := c.get(owner, "/")
	match := alerts.FindStringSubmatch(page)
	if match == nil || match[1] != "127.0.0.1" || match[2] != "登录失败过多：127.0.0.1 在 5 分钟内登录失败 10 次。" {
		t.Fatalf("the overview warns %q", match)
	}
	// Once the first failures are more than five minutes old, the warning goes.
	c.clock.advance(90 * time.Second)
	if _, page := c.get(owner, "/"); alerts.MatchString(page) {
		t.Fatal("the warning outlives the five minutes")
	}
}

func TestReachingTheSignInWarningReloadsOpenConsoles(t *testing.T) {
	c := newConsoleTest(t)
	c.signInAdmin()
	c.signaling.mu.Lock()
	changed := c.signaling.changed
	c.signaling.mu.Unlock()
	for range loginAlertThreshold {
		c.signaling.events.record(event{Type: eventLoginFailed, IP: "198.51.100.1", Result: resultFailed})
	}
	select {
	case <-changed:
	case <-time.After(5 * time.Second):
		t.Fatal("open consoles were not told about the warning")
	}
}

func TestTheGoServiceRecordsItsStartAndStopInTheDataDirectory(t *testing.T) {
	dir := configureTestRegistry(t)
	credentials := signInInDataDir(t, dir, deviceInfo{Role: roleController, InstallationID: "controller-1", Name: "MacBook"})
	baseURL, _, stop := startRegistryProcess(t)
	controller := dialWebSocketPeer(t, baseURL, nil)
	registerSignedIn(t, controller, typeRegisterController, "controller-1", "MacBook", credentials[0])
	receive[deviceList](t, controller)
	stop()

	recorded := decodeEvents(t, eventLines(t, dir))
	var kinds []eventType
	for _, e := range recorded {
		kinds = append(kinds, e.Type)
	}
	if len(kinds) < 3 || kinds[0] != eventServiceStarted || kinds[len(kinds)-1] != eventServiceStopped ||
		!slices.Contains(kinds, eventDeviceOnline) {
		t.Fatalf("the Go service recorded %v", kinds)
	}
	if online, _ := findEvent(recorded, eventDeviceOnline, nil); online.Account != "test@example.com" || online.Device != "MacBook" {
		t.Fatalf("the controller came online as %+v", online)
	}
}
