package main

import (
	"bytes"
	"encoding/json"
	"fmt"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"syscall"
	"testing"
	"time"

	"github.com/coder/websocket"
)

// DKS-530: what anyone who can reach the Go service, signed in or not, can make the event log keep,
// write and read, and what it may record of what they typed. Started from the adversarial tests of
// the DKS-513 security review.

// Markers stand in for secrets a client could put in any field it controls.
var clientMarkers = []string{"MARKpwdZ1", "MARKcredZ2", "MARKcodeZ3", "MARKsessZ4", "MARKturnZ5", "MARKresumeZ6", "MARKtempZ7"}

// waitForEvents waits until the event files hold an event that match accepts.
func waitForEvents(t *testing.T, c *consoleTest, match func(event) bool) []event {
	t.Helper()
	return waitForLoggedEvents(t, c.signaling.events, c.dataDir, match)
}

// waitForLoggedEvents waits until the event files of events, in dataDir, hold an event that match
// accepts, and returns every recorded event.
func waitForLoggedEvents(t *testing.T, events *eventLog, dataDir string, match func(event) bool) []event {
	t.Helper()
	deadline := time.Now().Add(5 * time.Second)
	for {
		flushEvents(t, events)
		recorded := decodeEvents(t, eventLines(t, dataDir))
		for _, e := range recorded {
			if match(e) {
				return recorded
			}
		}
		if time.Now().After(deadline) {
			t.Fatal("the expected event was not recorded")
		}
		time.Sleep(10 * time.Millisecond)
	}
}

func TestFieldsAClientControlsNeverCarryItsSecretsIntoTheLog(t *testing.T) {
	registryDir := t.TempDir()
	c := newConfiguredConsoleTest(t, func(s *signaling, store *accountStore) {
		s.shareCodes = store
		s.turn = turnConfig{urls: []string{"turn:turn.example.com:3478"}, sharedSecret: "real turn secret"}
		if err := s.loadDeviceRegistry(registryDir); err != nil {
			t.Fatal(err)
		}
	})
	const (
		password, credential, code, session = "MARKpwdZ1", "MARKcredZ2", "MARKcodeZ3", "MARKsessZ4"
		turn, resume, temp                  = "MARKturnZ5", "MARKresumeZ6", "MARKtempZ7"
	)
	owner := c.signInAdmin()
	// The admin console: a password typed as the username, an invalid email holding one.
	c.signIn(password+"-as-username", password)
	c.signIn(adminUsername, password+"wrong")
	c.post(owner, "/admin/accounts", url.Values{"email": {password + "-not-an-email"}, "password": {password}})
	c.post(owner, "/admin/accounts", url.Values{"email": {"x@example.com"}, "password": {"short"}})

	// The account API: secrets in the email, password, role and installation ID.
	c.apiLogin(password+" "+credential, password, deviceInfo{Role: roleHost, InstallationID: resume, Name: "Mac mini"})
	c.apiLogin(credential, password, deviceInfo{Role: deviceRole(session), InstallationID: "h", Name: "Mac mini"})
	c.apiLogin("owner@example.com", password, deviceInfo{Role: roleHost, InstallationID: "host-1", Name: "Mac mini"})
	_, hostCredential := c.apiLogin("owner@example.com", "owner password", deviceInfo{Role: roleHost, InstallationID: "host-1", Name: "Mac mini"})
	_, controllerCredential := c.apiLogin("owner@example.com", "owner password", deviceInfo{Role: roleController, InstallationID: "controller-1", Name: "MacBook"})

	// Registrations with secrets in the credential, installation ID, versions and resume key.
	rejected := c.connect(typeRegisterController, resume, "Old MacBook", credential, map[string]any{"osVersion": turn, "appVersion": temp})
	expectCloseReason(t, rejected, invalidDeviceCredential, "device credential rejected")
	host := c.connect(typeRegisterHost, "host-1", "Mac mini", hostCredential,
		map[string]any{"supportsShareCodes": true, "osVersion": turn + " " + resume, "appVersion": temp, "resumeKey": resume})
	receiveType[shareCodeState](t, host, typeShareCodeState)
	controller := c.connect(typeRegisterController, "controller-1", "MacBook", controllerCredential,
		map[string]any{"osVersion": turn, "appVersion": temp, "resumeKey": resume})
	receive[deviceList](t, controller)

	// A share code holding secrets, then a session whose stats and end carry them.
	send(t, controller, map[string]any{"type": typeUseShareCode, "code": code + "-" + password})
	receiveType[shareCodeRejected](t, controller, typeShareCodeRejected)
	settle(t, controller)
	send(t, controller, map[string]any{"type": typeSessionRequest, "hostInstallationId": "host-1", "reason": session})
	started := receiveType[sessionStarted](t, controller, typeSessionStarted)
	receiveType[sessionStarted](t, host, typeSessionStarted)
	send(t, controller, map[string]any{
		"type": typeSessionStats, "sessionId": started.SessionID, "path": "relay",
		"localCandidateType": turn, "remoteCandidateType": credential, "rttMs": 12.5, "extra": session,
		"authorization": credential,
	})
	settle(t, controller)
	send(t, controller, map[string]any{"type": typeSessionEnded, "sessionId": started.SessionID, "reason": session + "-" + password})
	controller.Close(websocket.StatusNormalClosure, session+" "+password)
	host.Close(websocket.StatusGoingAway, credential)
	waitForEvents(t, c, func(e event) bool { return e.Type == eventDeviceOffline && e.Role == roleHost })

	lines := eventLines(t, c.dataDir)
	if len(lines) < 10 {
		t.Fatalf("only %d events were recorded", len(lines))
	}
	for _, line := range lines {
		for _, marker := range clientMarkers {
			if strings.Contains(line, marker) {
				t.Errorf("event holds the marker %s: %s", marker, line)
			}
		}
		for _, secret := range []string{started.SessionID, hostCredential, controllerCredential, digest(hostCredential), "real turn secret"} {
			if strings.Contains(line, secret) {
				t.Errorf("event holds a real secret: %s", line)
			}
		}
	}
}

func TestAPasswordShapedLikeAnEmailIsNotRecorded(t *testing.T) {
	c := newConsoleTest(t)
	c.signInAdmin() // creates owner@example.com
	const password = "Summer@2026.home"
	c.apiLogin(password, "whatever was in the password field", deviceInfo{Role: roleController, InstallationID: "c", Name: "MacBook"})
	c.apiLogin("Owner@Example.com", "wrong password", deviceInfo{Role: roleController, InstallationID: "c", Name: "MacBook"})
	recorded := waitForEvents(t, c, func(e event) bool { return e.Account == "owner@example.com" })
	for _, line := range eventLines(t, c.dataDir) {
		if strings.Contains(strings.ToLower(line), strings.ToLower(password)) {
			t.Fatalf("an email that is no account was recorded: %s", line)
		}
	}
	unknown, ok := findEvent(recorded, eventLoginFailed, func(e event) bool { return e.Account == unknownAccount })
	if !ok || unknown.Reason != loginWrongPassword {
		t.Fatalf("the unknown email was recorded as %+v", unknown)
	}
}

func TestTheEventPagesAreForTheSignedInAdminOnly(t *testing.T) {
	c := newConsoleTest(t)
	signedOut := c.browser()
	paths := []string{"/event-log", "/event-log.csv", "/events?log=x-0", "/event-log?ip=1"}
	for _, path := range paths {
		if status, _ := c.get(signedOut, path); status == http.StatusOK {
			t.Errorf("signed out, %s returned 200", path)
		}
	}
	if _, err := c.store.createAccount("owner@example.com", "owner password"); err != nil {
		t.Fatal(err)
	}
	initial, _, _ := c.signIn(adminUsername, initialAdminPassword)
	for _, path := range paths {
		if status, _ := c.get(initial, path); status == http.StatusOK {
			t.Errorf("with the initial password, %s returned 200", path)
		}
	}
	c.post(initial, "/admin/password", url.Values{"current": {initialAdminPassword}, "password": {testAdminPassword}, "confirm": {testAdminPassword}})
	// Filters that look like paths are ignored; the files read come only from the directory listing.
	for _, query := range []string{"from=../../etc/passwd", "to=..%2F..%2Fetc", "type=../../x", "from=2026-11-29T00:00:00Z/../../x", "type=device/../.."} {
		records := readCSV(t, c, initial, "/event-log.csv?"+query)
		for _, record := range records[1:] {
			if !strings.HasPrefix(record[0], "2026-") {
				t.Errorf("?%s exported %q", query, record)
			}
		}
	}
}

func TestStreamedEventsCannotInjectStreamFields(t *testing.T) {
	c := newConsoleTest(t)
	owner := c.signInAdmin()
	arrived := streamEvents(t, c, owner, "log="+c.signaling.events.position().String(), nil)
	// Line breaks are not printable: they reach neither the log nor the stream (DKS-540).
	c.signaling.events.record(event{Type: eventDeviceOnline, Device: "a\n\ndata: x\r\nid: 9\n<script>"})
	if shown := nextStreamed(t, arrived); shown.Device != "a??data: x??id: 9?<script>" {
		t.Fatalf("streamed %+v", shown)
	}
	data, _ := json.Marshal(showEvent(event{Type: eventDeviceOnline, Device: "a\n\ndata: x\r\nid: 9\n"}))
	if bytes.ContainsAny(data, "\r\n") {
		t.Fatalf("a streamed event has raw line breaks: %s", data)
	}
}

func TestEventFilesArePrivateWhateverTheUmask(t *testing.T) {
	previous := syscall.Umask(0)
	defer syscall.Umask(previous)
	for _, mask := range []int{0, 0o022, 0o077} {
		syscall.Umask(mask)
		today := eventFileName(time.Now())
		// Existing loose permissions are tightened, and new files are private.
		loose := t.TempDir()
		os.MkdirAll(filepath.Join(loose, eventLogDirname), 0o777)
		os.Chmod(filepath.Join(loose, eventLogDirname), 0o777)
		os.WriteFile(filepath.Join(loose, eventLogDirname, today), nil, 0o666)
		os.Chmod(filepath.Join(loose, eventLogDirname, today), 0o666)
		for _, dataDir := range []string{loose, t.TempDir()} {
			events := startEventLog(dataDir, 16, time.Now)
			events.record(event{Type: eventServiceStarted})
			flushEvents(t, events)
			events.close()
			directory, _ := os.Stat(filepath.Join(dataDir, eventLogDirname))
			file, _ := os.Stat(filepath.Join(dataDir, eventLogDirname, today))
			if directory.Mode().Perm() != 0o700 || file.Mode().Perm() != 0o600 {
				t.Errorf("umask %03o: events/ %v, file %v; want 0700 and 0600", mask, directory.Mode().Perm(), file.Mode().Perm())
			}
		}
	}
}

func TestTheEventLogDoesNotFollowSymbolicLinks(t *testing.T) {
	logs := captureLog(t)
	dataDir := t.TempDir()
	dir := filepath.Join(dataDir, eventLogDirname)
	os.MkdirAll(dir, 0o700)
	// Today's file links to a file elsewhere; an expired name links outside; an expired name is a
	// directory that cannot be removed.
	victim := filepath.Join(t.TempDir(), "victim.txt")
	os.WriteFile(victim, []byte("victim\n"), 0o644)
	os.Symlink(victim, filepath.Join(dir, eventFileName(time.Now())))
	kept := filepath.Join(t.TempDir(), "keep.txt")
	os.WriteFile(kept, []byte("keep\n"), 0o644)
	os.Symlink(kept, filepath.Join(dir, "2000-01-01.jsonl"))
	os.MkdirAll(filepath.Join(dir, "2000-01-02.jsonl", "inner"), 0o700)
	events := startEventLog(dataDir, 16, time.Now)
	for range 3 {
		events.record(event{Type: eventServiceStarted})
		flushEvents(t, events)
		events.removeExpired()
		events.query(eventFilter{}, 0)
	}
	events.close()
	if data, _ := os.ReadFile(victim); string(data) != "victim\n" {
		t.Errorf("wrote through a linked day file: %q", data)
	}
	if _, err := os.Stat(kept); err != nil {
		t.Errorf("the cleanup removed a file outside events/: %v", err)
	}
	if count := strings.Count(logs(), "remove expired"); count != 1 {
		t.Errorf("logged a failed cleanup %d times; want once:\n%s", count, logs())
	}

	// events/ itself links to a directory elsewhere: nothing is written there and it keeps its mode.
	linked := t.TempDir()
	target := t.TempDir()
	os.Chmod(target, 0o755)
	os.Symlink(target, filepath.Join(linked, eventLogDirname))
	events = startEventLog(linked, 16, time.Now)
	events.record(event{Type: eventServiceStarted})
	flushEvents(t, events)
	events.close()
	info, _ := os.Stat(target)
	entries, _ := os.ReadDir(target)
	if info.Mode().Perm() != 0o755 || len(entries) != 0 {
		t.Errorf("a linked events/ was followed: mode %v, %d entries", info.Mode().Perm(), len(entries))
	}
}

func TestFailedSignInsFromOneAddressKeepBoundedStateAndCost(t *testing.T) {
	clock := &testClock{now: time.Date(2026, 11, 29, 0, 0, 0, 0, time.UTC)}
	events := newIdleEventLog("", 1<<10, clock.Now)
	const failures = 200_000
	start := time.Now()
	for i := range failures {
		if i%1000 == 0 {
			clock.advance(time.Millisecond)
		}
		events.record(event{Type: eventLoginFailed, IP: "203.0.113.9", Result: resultFailed, Reason: loginRateLimited})
	}
	// Each record costs the same however many failed before it: the old counter took 36 s for these.
	if elapsed := time.Since(start); elapsed > 10*time.Second {
		t.Fatalf("%d failures took %v", failures, elapsed)
	}
	events.mu.Lock()
	tracked := len(events.loginFailures)
	events.mu.Unlock()
	if tracked != 1 {
		t.Fatalf("one address is tracked %d times", tracked)
	}
	if alerts := events.loginAlerts(); len(alerts) != 1 || alerts[0].IP != "203.0.113.9" || alerts[0].Failures != failures {
		t.Fatalf("alerts = %+v", alerts)
	}
	// The queue saw one line for the burst, not one per failure.
	if position := events.position(); position.seq > 2 {
		t.Fatalf("the rate-limited burst queued %d events", position.seq)
	}
}

func TestOneIPv6PrefixCannotCrowdOutTheSignInWarning(t *testing.T) {
	clock := &testClock{now: time.Date(2026, 11, 29, 0, 0, 0, 0, time.UTC)}
	events := newIdleEventLog("", 1<<16, clock.Now)
	// Every address of one /64 counts as that /64, as the sign-in limit counts them.
	for i := range 2 * maxTrackedAlertIPs {
		events.record(event{Type: eventLoginFailed, IP: fmt.Sprintf("2001:db8:1:2::%x", i+1), Result: resultFailed})
	}
	// Then many prefixes with one failure each, and one address that keeps failing among them.
	for i := range 3 * maxTrackedAlertIPs {
		events.record(event{Type: eventLoginFailed, IP: fmt.Sprintf("2001:db8:%x:%x::1", i/0x10000+2, i%0x10000), Result: resultFailed})
		if i%(maxTrackedAlertIPs/4) == 0 {
			for range 3 {
				events.record(event{Type: eventLoginFailed, IP: "198.51.100.7", Result: resultFailed})
			}
		}
	}
	events.mu.Lock()
	tracked := len(events.loginFailures)
	events.mu.Unlock()
	if tracked > maxTrackedAlertIPs {
		t.Fatalf("tracking %d addresses; at most %d", tracked, maxTrackedAlertIPs)
	}
	alerts := events.loginAlerts()
	want := map[string]int{"2001:db8:1:2::/64": 2 * maxTrackedAlertIPs, "198.51.100.7": 36}
	if len(alerts) != 2 {
		t.Fatalf("alerts = %+v; want %v", alerts, want)
	}
	for _, alert := range alerts {
		if want[alert.IP] != alert.Failures {
			t.Errorf("alert %+v; want %v", alert, want)
		}
	}
}

func TestRateLimitedSignInsAreWrittenOncePerAddressAndMinute(t *testing.T) {
	c := newConsoleTest(t)
	owner := c.signInAdmin()
	name := strings.Repeat("\u0001", 256)
	device := deviceInfo{Role: roleController, InstallationID: "x", Name: name}
	const attempts = 600
	for range attempts {
		c.apiLogin("nobody@example.com", "guess", device)
		// Registrations without a working credential, from anyone, are folded the same way.
		connection := c.connect(typeRegisterController, "stale", name, "not-a-credential", nil)
		expectCloseReason(t, connection, invalidDeviceCredential, "device credential rejected")
	}
	waitForEvents(t, c, func(e event) bool { return e.Reason == loginCredentialRevoked })
	recorded := decodeEvents(t, eventLines(t, c.dataDir))
	failed := 0
	for _, e := range recorded {
		if e.Type == eventLoginFailed {
			failed++
		}
	}
	// Five wrong passwords, the first limited one and the first rejected credential of the minute.
	if failed != maxFailuresPerAccount+2 {
		t.Fatalf("%d attempts recorded %d failed sign-ins", 2*attempts, failed)
	}

	// The next minute writes what the last one folded, with its count.
	c.clock.advance(time.Minute)
	c.signaling.events.flushFolded()
	recorded = waitForEvents(t, c, func(e event) bool { return e.Count > 0 })
	limited, _ := findEvent(recorded, eventLoginFailed, func(e event) bool { return e.Reason == loginRateLimited && e.Count > 0 })
	revoked, _ := findEvent(recorded, eventLoginFailed, func(e event) bool { return e.Reason == loginCredentialRevoked && e.Count > 0 })
	if limited.Count != attempts-maxFailuresPerAccount-1 || revoked.Count != attempts-1 {
		t.Fatalf("folded %d limited sign-ins and %d rejected credentials; want %d and %d",
			limited.Count, revoked.Count, attempts-maxFailuresPerAccount-1, attempts-1)
	}
	_, page := c.get(owner, "/event-log?type=login.failed")
	if !strings.Contains(page, fmt.Sprintf("同一分钟内又有 %d 次", attempts-1)) {
		t.Error("the page does not show how many attempts a line stands for")
	}
	if alerts := c.signaling.events.loginAlerts(); len(alerts) != 1 || alerts[0].Failures != 2*attempts {
		t.Errorf("alerts = %+v; every attempt counts", alerts)
	}
}

func TestADayFileStopsGrowingAtItsLimit(t *testing.T) {
	logs := captureLog(t)
	dataDir := t.TempDir()
	clock := &testClock{now: time.Date(2026, 11, 29, 12, 0, 0, 0, time.UTC)}
	events := newIdleEventLog(dataDir, 1<<12, clock.Now)
	events.maxFileBytes = 64 << 10
	go events.write()
	t.Cleanup(events.close)
	for i := range 1000 {
		events.record(event{Type: eventDeviceOnline, Device: fmt.Sprintf("%0200d", i)})
		if i%100 == 0 {
			flushEvents(t, events)
		}
	}
	flushEvents(t, events)
	info, err := os.Stat(filepath.Join(dataDir, eventLogDirname, "2026-11-29.jsonl"))
	if err != nil || info.Size() > events.maxFileBytes {
		t.Fatalf("the day file is %d bytes (%v); at most %d", info.Size(), err, events.maxFileBytes)
	}
	recorded := decodeEvents(t, eventLines(t, dataDir))
	full := 0
	for _, e := range recorded {
		if e.Type == eventLogFull {
			full++
		}
	}
	if full != 1 || recorded[len(recorded)-1].Type != eventLogFull {
		t.Fatalf("%d lines say the file is full; want one, last", full)
	}
	if lost := events.overLimit.Load(); lost != uint64(1000-len(recorded)+1) {
		t.Fatalf("counted %d events over the limit; %d were written", lost, len(recorded)-1)
	}
	if count := strings.Count(logs(), "event log: "); count != 1 {
		t.Fatalf("logged the limit %d times; want once:\n%s", count, logs())
	}
	// The next day starts a new file.
	clock.advance(12 * time.Hour)
	events.record(event{Type: eventDeviceOnline, Device: "tomorrow"})
	flushEvents(t, events)
	if _, err := os.Stat(filepath.Join(dataDir, eventLogDirname, "2026-11-30.jsonl")); err != nil {
		t.Fatal(err)
	}
}

func TestALineCutShortByAFailedWriteDoesNotTakeTheNextOne(t *testing.T) {
	dataDir := t.TempDir()
	dir := filepath.Join(dataDir, eventLogDirname)
	os.MkdirAll(dir, 0o700)
	now := time.Now()
	os.WriteFile(filepath.Join(dir, eventFileName(now)), []byte(`{"id":"old-1","type":"device.onl`), 0o600)
	events := startEventLog(dataDir, 16, time.Now)
	events.record(event{Type: eventServiceStarted})
	flushEvents(t, events)
	events.close()
	got, _ := events.query(eventFilter{}, 0)
	if len(got) != 1 || got[0].Type != eventServiceStarted {
		t.Fatalf("after a cut-short line, the log reads %+v", got)
	}
}

// writeBigDay writes a day file of lines events, for the queries below. It stays in the test's
// temporary directory.
func writeBigDay(t *testing.T, dataDir string, day time.Time, lines int) {
	t.Helper()
	dir := filepath.Join(dataDir, eventLogDirname)
	os.MkdirAll(dir, 0o700)
	file, err := os.Create(filepath.Join(dir, eventFileName(day)))
	if err != nil {
		t.Fatal(err)
	}
	defer file.Close()
	for i := range lines {
		line, _ := json.Marshal(event{ID: fmt.Sprintf("old-%d", i+1), Time: day.Add(time.Duration(i) * time.Millisecond),
			Type: eventLoginFailed, IP: "203.0.113.9", Device: strings.Repeat("x", 200), Result: resultFailed, Reason: loginRateLimited})
		file.Write(append(line, '\n'))
	}
}

func TestQueriesOfABigDayKeepBoundedMemory(t *testing.T) {
	dataDir := t.TempDir()
	day := time.Date(2026, 11, 29, 0, 0, 0, 0, time.UTC)
	const lines = 60_000 // about 22 MB
	writeBigDay(t, dataDir, day, lines)
	events := startEventLog(dataDir, 16, func() time.Time { return day.Add(12 * time.Hour) })
	t.Cleanup(events.close)

	var before, after runtime.MemStats
	runtime.GC()
	runtime.ReadMemStats(&before)
	got, _ := events.query(eventFilter{}, eventPageLimit)
	runtime.GC()
	runtime.ReadMemStats(&after)
	if len(got) != eventPageLimit || got[0].ID != fmt.Sprintf("old-%d", lines) || got[eventPageLimit-1].ID != fmt.Sprintf("old-%d", lines-eventPageLimit+1) {
		t.Fatalf("the page query returned %d events from %s to %s", len(got), got[0].ID, got[len(got)-1].ID)
	}
	if kept := int64(after.HeapAlloc) - int64(before.HeapAlloc); kept > 4<<20 {
		t.Fatalf("the page query keeps %d bytes for %d events", kept, len(got))
	}
	runtime.KeepAlive(got)

	// While it reads, the query never holds more than a few hundred events.
	peak := uint64(0)
	done := make(chan struct{})
	go func() {
		defer close(done)
		events.query(eventFilter{}, eventPageLimit)
	}()
	for sampling := true; sampling; {
		select {
		case <-done:
			sampling = false
		default:
			var stats runtime.MemStats
			runtime.ReadMemStats(&stats)
			peak = max(peak, stats.HeapInuse)
			time.Sleep(time.Millisecond)
		}
	}
	if grown := int64(peak) - int64(before.HeapInuse); grown > 48<<20 {
		t.Fatalf("the page query's heap grew %d MB while reading a 22 MB day", grown>>20)
	}
}

func TestTheCSVExportStopsAtItsLimitAndSaysSo(t *testing.T) {
	c := newConsoleTest(t)
	c.console.csvLimit = 50
	owner := c.signInAdmin()
	base := c.clock.Now()
	for i := range 120 {
		c.recordAt(base.Add(time.Duration(i)*time.Second), event{Type: eventDeviceOnline, Device: fmt.Sprintf("device %03d", i)})
	}
	records := readCSV(t, c, owner, "/event-log.csv?type=device.online")
	if len(records) != 1+50+1 {
		t.Fatalf("exported %d rows; want the header, 50 events and the note", len(records))
	}
	// The latest 50, oldest first, then the note.
	if records[1][3] != "device 070" || records[50][3] != "device 119" {
		t.Fatalf("exported %s to %s", records[1][3], records[50][3])
	}
	if note := records[51][0]; note != "只导出了最新的 50 条，符合条件的共有 120 条。请缩小时间范围再导出。" {
		t.Fatalf("the last row is %q", records[51])
	}
	if records := readCSV(t, c, owner, "/event-log.csv?type=device.online&device=device+11"); len(records) != 11 {
		t.Fatalf("a filter under the limit exported %d rows with a note", len(records))
	}
	_, page := c.get(owner, "/event-log")
	if !strings.Contains(page, "最多导出最新的 50 条") {
		t.Error("the page does not say the export is limited")
	}
}
