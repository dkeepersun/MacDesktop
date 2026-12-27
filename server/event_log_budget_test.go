package main

import (
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"runtime"
	"runtime/metrics"
	"strings"
	"sync"
	"testing"
	"time"
)

// DKS-540: the share of each day file that sign-ins from anyone may use, the fold table once it is
// full, and the warning once its table is. Started from the adversarial tests of the DKS-530 review.

// inSlash48 is an address in the /64 numbered sub of the /48 prefix48 ("2001:db8:aa").
func inSlash48(prefix48 string, sub, host int) string {
	return fmt.Sprintf("%s:%x::%x", prefix48, sub, host+1)
}

// eventFileStats counts the lines and bytes of the event files.
func eventFileStats(t *testing.T, dataDir string) (lines int, size int64) {
	t.Helper()
	files, _ := filepath.Glob(filepath.Join(dataDir, eventLogDirname, "*.jsonl"))
	for _, name := range files {
		data, err := os.ReadFile(name)
		if err != nil {
			t.Fatal(err)
		}
		lines += strings.Count(string(data), "\n")
		size += int64(len(data))
	}
	return lines, size
}

// floodedName is the device name an anonymous client sends to make each line as long as it can.
var floodedName = strings.Repeat("\u0001", 256)

func anonymousFailure(ip, reason string) event {
	return event{Type: eventLoginFailed, IP: ip, Device: floodedName, Role: roleController, Account: unknownAccount,
		Reason: reason, Result: resultFailed}
}

func TestOneAddressFloodingRateLimitedSignInsWritesAFewLines(t *testing.T) {
	clock := &testClock{now: time.Date(2026, 11, 29, 0, 0, 30, 0, time.UTC)}
	dataDir := t.TempDir()
	events := startEventLog(dataDir, eventQueueSize, clock.Now)
	t.Cleanup(events.close)
	for i := range 200_000 {
		if i%20_000 == 0 {
			clock.advance(time.Second)
		}
		events.record(anonymousFailure("203.0.113.9", loginRateLimited))
	}
	clock.advance(time.Minute)
	events.flushFolded()
	flushEvents(t, events)
	if lines, size := eventFileStats(t, dataDir); lines != 2 || size > 1024 {
		t.Fatalf("200000 rate-limited failures wrote %d lines, %d bytes; want the first and the folded rest", lines, size)
	}
	if alerts := events.loginAlerts(); len(alerts) != 1 || alerts[0].Failures != 200_000 {
		t.Fatalf("the warning counts %+v", alerts)
	}
}

func TestFoldedSignInsLeaveRoomForOtherEventsAndAllReachTheLog(t *testing.T) {
	clock := &testClock{now: time.Date(2026, 11, 29, 0, 0, 30, 0, time.UTC)}
	events := startEventLog(t.TempDir(), eventQueueSize, clock.Now)
	t.Cleanup(events.close)
	const addresses = 1500
	want := make(map[string]int, addresses)
	for i := range addresses {
		ip := inSlash48("2001:db8:aa", i, 0)
		want[ip] = 2
		for range 3 {
			events.record(anonymousFailure(ip, loginRateLimited))
		}
		if i%256 == 255 {
			flushEvents(t, events)
		}
	}
	flushEvents(t, events)

	clock.advance(time.Minute)
	events.flushFolded()
	const devices = eventQueueSize / 2
	for i := range devices {
		events.record(event{Type: eventDeviceOnline, Device: fmt.Sprintf("Mac mini %d", i)})
	}

	deadline := time.Now().Add(5 * time.Second)
	for {
		recorded, _ := events.query(eventFilter{}, 0)
		summaries, online := make(map[string]int), make(map[string]bool)
		for _, e := range recorded {
			switch {
			case e.Type == eventLoginFailed && e.Count > 0:
				summaries[e.IP] += e.Count
			case e.Type == eventDeviceOnline:
				online[e.Device] = true
			}
		}
		if len(summaries) == addresses && len(online) == devices {
			for ip, count := range want {
				if got := summaries[ip]; got != count {
					t.Errorf("%s: %d folded failures; want %d", ip, got, count)
				}
			}
			return
		}
		if time.Now().After(deadline) {
			t.Fatalf("wrote summaries for %d/%d addresses and %d/%d devices online",
				len(summaries), addresses, len(online), devices)
		}
		time.Sleep(10 * time.Millisecond)
	}
}

func TestFoldedSignInsAreExportedAcrossMidnightAndShutdown(t *testing.T) {
	before := time.Date(2026, 11, 29, 23, 59, 30, 0, time.UTC)
	clock := &testClock{now: before}
	events := newIdleEventLog(t.TempDir(), 8, clock.Now)
	const addresses = 6
	for i := range addresses {
		ip := inSlash48("2001:db8:aa", i, 0)
		for range 3 {
			events.record(anonymousFailure(ip, loginRateLimited))
		}
	}

	// The next sign-in triggers rollover while the writer is still behind. Shutdown must
	// write both the previous day's backlog and the new day's summary.
	clock.advance(time.Minute)
	ip := inSlash48("2001:db8:aa", 0, 0)
	for range 4 {
		events.record(anonymousFailure(ip, loginRateLimited))
	}
	events.record(event{Type: eventServiceStopped})
	go events.write()
	events.close()

	previous, current := make(map[string]int), make(map[string]int)
	stopped := 0
	total, err := events.export(eventFilter{}, 100, func(e event) error {
		switch {
		case e.Type == eventServiceStopped:
			stopped++
		case e.Type == eventLoginFailed && e.Count > 0:
			summaries := previous
			if e.Time.After(before) {
				summaries = current
			}
			if _, exists := summaries[e.IP]; exists {
				t.Errorf("duplicate summary for %s at %s", e.IP, e.Time)
			}
			summaries[e.IP] = e.Count
		}
		return nil
	})
	if err != nil || total != 2*addresses+3 || stopped != 1 {
		t.Fatalf("export after shutdown: %d events, %d service stops, error %v", total, stopped, err)
	}
	if len(previous) != addresses || len(current) != 1 || current[ip] != 3 {
		t.Fatalf("summaries across midnight: before %v, after %v", previous, current)
	}
	for i := range addresses {
		ip := inSlash48("2001:db8:aa", i, 0)
		if previous[ip] != 2 {
			t.Errorf("%s: previous day has %d folded failures; want 2", ip, previous[ip])
		}
	}
}

func TestFoldedSignInsResumeWhileTheQueueStillHasEvents(t *testing.T) {
	clock := &testClock{now: time.Date(2026, 11, 29, 0, 0, 30, 0, time.UTC)}
	events := newIdleEventLog("", 8, clock.Now)
	for i := range 3 {
		failure := anonymousFailure(inSlash48("2001:db8:aa", i, 0), loginRateLimited)
		events.record(failure)
		events.record(failure)
	}
	events.record(event{Type: eventDeviceOnline})
	events.record(event{Type: eventDeviceOnline})
	clock.advance(time.Minute)
	events.record(anonymousFailure("203.0.113.9", loginRateLimited))
	events.flushFolded()

	recent, _, _ := events.since(eventPosition{})
	summaries := 0
	for _, e := range recent {
		if e.Type == eventLoginFailed && e.Count == 1 {
			summaries++
		}
	}
	if summaries != 2 {
		t.Fatalf("published %d summaries with two free slots; want 2", summaries)
	}
}

func TestTheInMemoryLogRetainsRecentEventsWhenOlderSummariesAreWritten(t *testing.T) {
	clock := &testClock{now: time.Date(2026, 11, 29, 0, 0, 30, 0, time.UTC)}
	events := startEventLog("", eventQueueSize, clock.Now)
	t.Cleanup(events.close)
	for i := range recentEventsKept + 50 {
		failure := anonymousFailure(inSlash48("2001:db8:aa", i, 0), loginRateLimited)
		events.record(failure)
		events.record(failure)
		if i%256 == 255 {
			flushEvents(t, events)
		}
	}
	flushEvents(t, events)
	clock.advance(time.Minute)
	events.record(event{Type: eventDeviceOnline})
	events.close()

	filter := eventFilter{Type: string(eventDeviceOnline)}
	if recorded, _ := events.query(filter, 10); len(recorded) != 1 {
		t.Errorf("in-memory query returned %d device events; want 1", len(recorded))
	}
	if exported, err := events.export(filter, 10, func(event) error { return nil }); err != nil || exported != 1 {
		t.Errorf("in-memory export returned %d device events and %v; want 1 event", exported, err)
	}
}

func TestTheEventPageAndCSVKeepNewerEventsAheadOfLateSummaries(t *testing.T) {
	c := newConsoleTest(t)
	c.console.csvLimit = eventPageLimit
	owner := c.signInAdmin()
	events := c.signaling.events
	for i := range 900 {
		failure := anonymousFailure(inSlash48("2001:db8:aa", i, 0), loginRateLimited)
		events.record(failure)
		events.record(failure)
	}
	flushEvents(t, events)

	c.clock.advance(time.Minute)
	events.record(event{Type: eventDeviceOnline, Device: "Mac mini after rollover"})
	events.record(anonymousFailure("203.0.113.9", loginRateLimited))
	events.close()

	status, page := c.get(owner, "/event-log")
	rows := eventRows(t, page)
	if status != http.StatusOK || len(rows) != eventPageLimit {
		t.Fatalf("event page returned status %d and %d rows", status, len(rows))
	}
	if rows[1].device != "Mac mini after rollover" {
		t.Errorf("the second-newest event should be the device going online; got %q", rows[1].device)
	}

	records := readCSV(t, c, owner, "/event-log.csv")
	if len(records) != 1+eventPageLimit+1 {
		t.Fatalf("CSV has %d rows including the header and limit note", len(records))
	}
	records = records[:len(records)-1] // The final row describes the export limit.
	for i := 2; i < len(records); i++ {
		if records[i][0] < records[i-1][0] {
			t.Fatalf("CSV moved backward in time from %s to %s", records[i-1][0], records[i][0])
		}
	}
	if device := records[len(records)-2][3]; device != "Mac mini after rollover" {
		t.Errorf("CSV omitted the device going online; got %q", device)
	}
}

func TestFoldedSignInBacklogIsBoundedWhileWritingIsStalled(t *testing.T) {
	start := time.Date(2026, 11, 29, 0, 0, 30, 0, time.UTC)
	clock := &testClock{now: start}
	events := newIdleEventLog(t.TempDir(), eventQueueSize, clock.Now)
	// Occupy the writer's queue before accumulating several complete minutes of summaries.
	for range eventQueueSize {
		events.record(event{Type: eventDeviceOnline})
	}
	for range 4 {
		for i := range maxTrackedAlertIPs {
			ip := inSlash48("2001:db8:aa", i, 0)
			events.record(anonymousFailure(ip, loginRateLimited))
			events.record(anonymousFailure(ip, loginRateLimited))
		}
		clock.advance(time.Minute)
		events.flushFolded()
	}
	go events.write()
	events.close()

	summaries := make(map[time.Time]int)
	_, err := events.export(eventFilter{Type: string(eventLoginFailed)}, 100_000, func(e event) error {
		summaries[e.Time] += e.Count
		return nil
	})
	if err != nil || len(summaries) != 3 {
		t.Fatalf("exported %d minutes of summaries; want 3; error %v", len(summaries), err)
	}
	for i := range 3 {
		at := start.Add(time.Duration(i) * time.Minute)
		if got := summaries[at]; got != maxTrackedAlertIPs {
			t.Errorf("%s: %d folded failures; want %d", at, got, maxTrackedAlertIPs)
		}
	}
}

func TestOneIPv4AddressCanWriteOnlyAFewLinesAMinuteAndShortOnes(t *testing.T) {
	clock := &testClock{now: time.Date(2026, 11, 29, 0, 0, 1, 0, time.UTC)}
	dataDir := t.TempDir()
	events := startEventLog(dataDir, 1<<16, clock.Now)
	t.Cleanup(events.close)
	reasons := []string{loginRateLimited, loginNoCredential, loginCredentialRevoked, "邮箱格式不对"}
	const minutes = 10
	for range minutes * 60 {
		for _, reason := range reasons {
			for range 50 {
				events.record(anonymousFailure("203.0.113.50", reason))
			}
		}
		clock.advance(time.Second)
	}
	events.flushFolded()
	flushEvents(t, events)
	lines, size := eventFileStats(t, dataDir)
	// The first of each reason a minute, and the folded rest.
	if lines > (minutes+1)*len(reasons)*2 { // the first of each reason a minute and the folded rest, over 11 minutes
		t.Fatalf("%d minutes wrote %d lines", minutes, lines)
	}
	// What a client names its device is cut short and stripped of control characters.
	if perLine := size / int64(lines); perLine > 400 {
		t.Fatalf("lines average %d bytes", perLine)
	}
	for _, line := range eventLines(t, dataDir) {
		if strings.Contains(line, `\u0001`) {
			t.Fatalf("a control character reached the log: %s", line)
		}
	}
}

func TestAnonymousSignInsCannotUseUpTheDayForEveryoneElse(t *testing.T) {
	clock := &testClock{now: time.Date(2026, 11, 29, 0, 0, 1, 0, time.UTC)}
	dataDir := t.TempDir()
	events := newIdleEventLog(dataDir, 1<<16, clock.Now)
	events.maxFileBytes, events.maxAnonymousBytes = 256<<10, 64<<10
	go events.write()
	t.Cleanup(events.close)
	// One /48 rotating its /64s, a minute every 4000 so the fold table drains as over a real attack.
	requests := 0
	for sub := 0; events.anonymousOverLimit.Load() == 0 && sub < 200_000; sub++ {
		if sub%4000 == 0 {
			clock.advance(time.Minute)
		}
		events.record(anonymousFailure(inSlash48("2001:db8:bb", sub%65536, sub/65536), loginRateLimited))
		if requests++; requests%500 == 0 {
			flushEvents(t, events)
		}
	}
	for range 1000 {
		events.record(anonymousFailure("198.51.100.1", loginWrongPassword))
	}
	flushEvents(t, events)
	if events.anonymousOverLimit.Load() == 0 {
		t.Fatal("the anonymous share never filled")
	}
	// Everything else still has its share.
	for _, e := range []event{
		{Type: eventDeviceRemoved, Account: "owner@example.com", Device: adminConsoleDevice, IP: "192.0.2.1"},
		{Type: eventLoginSucceeded, Account: "owner@example.com", Device: "MacBook", Role: roleController, IP: "192.0.2.2"},
		{Type: eventDeviceOnline, Account: "owner@example.com", Device: "Mac mini", Role: roleHost, IP: "192.0.2.3"},
	} {
		events.record(e)
	}
	flushEvents(t, events)
	for _, kind := range []eventType{eventDeviceRemoved, eventLoginSucceeded, eventDeviceOnline} {
		if got, _ := events.query(eventFilter{Type: string(kind)}, 10); len(got) != 1 {
			t.Errorf("after the anonymous flood, %s was saved %d times", kind, len(got))
		}
	}
	recorded := decodeEvents(t, eventLines(t, dataDir))
	anonymous, full := int64(0), 0
	for _, line := range eventLines(t, dataDir) {
		if strings.Contains(line, `"type":"login.failed"`) {
			anonymous += int64(len(line)) + 1
		}
	}
	for _, e := range recorded {
		if e.Type == eventLogFull {
			full++
			if e.Reason != anonymousLimitReason(events.maxAnonymousBytes) {
				t.Errorf("the full line says %q", e.Reason)
			}
		}
	}
	if anonymous > events.maxAnonymousBytes || full != 1 {
		t.Fatalf("sign-in failures took %d bytes (share %d), %d full lines", anonymous, events.maxAnonymousBytes, full)
	}
}

func TestThePageSaysHowManyFailedSignInsTheShareLeftOut(t *testing.T) {
	c := newConfiguredConsoleTest(t, func(s *signaling, _ *accountStore) {
		s.events.maxAnonymousBytes = 8 << 10
	})
	owner := c.signInAdmin()
	for i := range 200 {
		c.signaling.events.record(anonymousFailure(fmt.Sprintf("192.0.2.%d", i), loginWrongPassword))
	}
	flushEvents(t, c.signaling.events)
	left := c.signaling.events.anonymousOverLimit.Load()
	_, page := c.get(owner, "/event-log")
	if left == 0 || !strings.Contains(page, fmt.Sprintf("有一天的登录失败用完了 8 KB 的份额：Go 服务这次启动以来有 %d 次登录失败只计数", left)) {
		t.Fatalf("%d failures were left out; the page does not say so", left)
	}
}

func TestTheAnonymousShareIsCountedAgainAfterARestart(t *testing.T) {
	dataDir := t.TempDir()
	clock := &testClock{now: time.Date(2026, 11, 29, 1, 0, 0, 0, time.UTC)}
	open := func() *eventLog {
		events := newIdleEventLog(dataDir, 1<<12, clock.Now)
		events.maxFileBytes, events.maxAnonymousBytes = 128<<10, 32<<10
		go events.write()
		return events
	}
	for round := range 3 {
		events := open()
		for i := range 400 {
			events.record(anonymousFailure(fmt.Sprintf("192.0.2.%d", i%250), loginWrongPassword))
		}
		events.record(event{Type: eventDeviceOnline, Device: fmt.Sprintf("round %d", round)})
		flushEvents(t, events)
		events.close()
	}
	anonymous, full, online := int64(0), 0, 0
	for _, line := range eventLines(t, dataDir) {
		switch {
		case strings.Contains(line, `"type":"login.failed"`):
			anonymous += int64(len(line)) + 1
		case strings.Contains(line, `"type":"service.eventLogFull"`):
			full++
		case strings.Contains(line, `"type":"device.online"`):
			online++
		}
	}
	if anonymous > 32<<10 || full != 1 || online != 3 {
		t.Fatalf("after restarts: %d bytes of sign-in failures, %d full lines, %d devices online", anonymous, full, online)
	}
}

// openLimited starts a log over dataDir whose day file may hold 64 KB.
func openLimited(dataDir string, clock *testClock) *eventLog {
	events := newIdleEventLog(dataDir, 1024, clock.Now)
	events.maxFileBytes = 64 << 10
	go events.write()
	return events
}

func TestAFullDayFileSaysSoOnceAcrossRestarts(t *testing.T) {
	dataDir := t.TempDir()
	clock := &testClock{now: time.Date(2026, 11, 29, 1, 0, 0, 0, time.UTC)}
	events := openLimited(dataDir, clock)
	// Lines as long as a registered device's name makes them, so the line that fills the file is long.
	long := strings.Repeat("名", maxEventFieldRunes)
	for i := range 100 {
		events.record(event{Type: eventDeviceOnline, Device: long, Account: fmt.Sprintf("a%d@example.com", i)})
	}
	flushEvents(t, events)
	events.close()
	for range 3 {
		events = openLimited(dataDir, clock)
		for range 50 {
			events.record(event{Type: eventDeviceOnline, Device: "x"})
		}
		flushEvents(t, events)
		events.close()
	}
	data, err := os.ReadFile(filepath.Join(dataDir, eventLogDirname, eventFileName(clock.Now())))
	if err != nil {
		t.Fatal(err)
	}
	if full := strings.Count(string(data), string(eventLogFull)); full != 1 || len(data) > 64<<10 {
		t.Fatalf("after 3 restarts: %d bytes, %d full lines", len(data), full)
	}
}

func TestTheLineThatReachesTheLimitNeverPassesIt(t *testing.T) {
	for _, extra := range []int{-2, -1, 0, 1, 2} {
		dataDir := t.TempDir()
		clock := &testClock{now: time.Date(2026, 11, 29, 1, 0, 0, 0, time.UTC)}
		events := newIdleEventLog(dataDir, 1024, clock.Now)
		// Small enough that the edge falls within one device name.
		const limit = eventFullReserve + 512
		events.maxFileBytes = limit
		go events.write()
		events.record(event{Type: eventDeviceOnline, Device: "a"})
		flushEvents(t, events)
		_, size := eventFileStats(t, dataDir)
		probe, _ := json.Marshal(event{ID: events.boot + "-2", Time: clock.Now().UTC(), Type: eventDeviceOnline, Result: resultOK, Device: "b"})
		room := limit - eventFullReserve - int(size) - (len(probe) + 1) + extra
		// One line at the edge: as many runes as fit, in the longest field there is.
		events.record(event{Type: eventDeviceOnline, Device: strings.Repeat("b", max(1, 1+room))})
		flushEvents(t, events)
		events.close()
		data, _ := os.ReadFile(filepath.Join(dataDir, eventLogDirname, eventFileName(clock.Now())))
		full := strings.Count(string(data), string(eventLogFull))
		if len(data) > limit || full > 1 || (full == 1) != (events.overLimit.Load() == 1) {
			t.Errorf("extra %+d: %d bytes, %d full lines, %d over the limit", extra, len(data), full, events.overLimit.Load())
		}
	}
}

// recordSeconds times count records of the same failure from ip.
func recordSeconds(events *eventLog, ip string, count int) time.Duration {
	start := time.Now()
	for range count {
		events.record(event{Type: eventLoginFailed, IP: ip, Reason: loginRateLimited, Result: resultFailed})
	}
	return time.Since(start)
}

func TestAFullFoldTableFoldsTheOtherAddressesTogetherAtTheSameCost(t *testing.T) {
	clock := &testClock{now: time.Date(2026, 11, 29, 0, 0, 1, 0, time.UTC)}
	dataDir := t.TempDir()
	events := startEventLog(dataDir, 1<<16, clock.Now)
	t.Cleanup(events.close)
	const failures = 20_000
	empty := recordSeconds(events, "198.51.100.200", failures)
	// The address above holds one entry; these fill the rest.
	for i := range maxTrackedAlertIPs - 1 {
		events.record(event{Type: eventLoginFailed, IP: inSlash48("2001:db8:aa", i, 0), Reason: loginRateLimited, Result: resultFailed})
	}
	flushEvents(t, events)
	before, _ := eventFileStats(t, dataDir)
	full := recordSeconds(events, "198.51.100.7", failures)
	for i := range 100 {
		events.record(event{Type: eventLoginFailed, IP: fmt.Sprintf("198.51.100.%d", i), Reason: loginRateLimited, Result: resultFailed})
	}
	flushEvents(t, events)
	after, _ := eventFileStats(t, dataDir)
	if after-before > 1 {
		t.Fatalf("with the table full, %d more failures from other addresses wrote %d lines", failures+100, after-before)
	}
	// Each record costs about the same with the table full as with it empty.
	if full > 5*empty+50*time.Millisecond {
		t.Fatalf("%d records took %v with the table full, %v with it empty", failures, full, empty)
	}
	events.mu.Lock()
	tracked := len(events.folded)
	events.mu.Unlock()
	if tracked > maxTrackedAlertIPs+len(eventTypes) {
		t.Fatalf("the fold table holds %d entries", tracked)
	}

	// The next minute writes what the other addresses folded, as one line.
	clock.advance(time.Minute)
	events.flushFolded()
	flushEvents(t, events)
	recorded := decodeEvents(t, eventLines(t, dataDir))
	other, ok := findEvent(recorded, eventLoginFailed, func(e event) bool { return e.IP == otherAddresses })
	if !ok || other.Count != failures+100-1 {
		t.Fatalf("the other addresses were written as %+v", other)
	}
}

func TestAFloodOfAddressesShowsTheWarningIsIncomplete(t *testing.T) {
	c := newConsoleTest(t)
	owner := c.signInAdmin()
	if _, page := c.get(owner, "/"); strings.Contains(page, "统计不完整") {
		t.Fatal("the overview says the count is incomplete before anything happened")
	}
	for i := range maxTrackedAlertIPs + 1 {
		c.signaling.events.record(event{Type: eventLoginFailed, IP: inSlash48("2001:db8:cc", i, 0), Reason: loginRateLimited, Result: resultFailed})
	}
	if _, page := c.get(owner, "/"); !strings.Contains(page, "登录失败的来源地址过多（超过 4096 个），统计不完整") {
		t.Fatal("the overview does not say the count is incomplete")
	}
	c.clock.advance(loginAlertWindow + time.Minute)
	if _, page := c.get(owner, "/"); strings.Contains(page, "统计不完整") {
		t.Fatal("the notice outlives the window")
	}
}

func TestAnAddressThatKeepsFailingIsWarnedAboutOrTheCountSaysItIsIncomplete(t *testing.T) {
	for _, perSecond := range []int{1, 5, 20} {
		clock := &testClock{now: time.Date(2026, 11, 29, 0, 0, 0, 0, time.UTC)}
		events := newIdleEventLog("", 1<<22, clock.Now)
		target := "198.51.100.66"
		sub := 0
		// The table is full of /64s just under the threshold, and 100 more come every second.
		for ; sub < maxTrackedAlertIPs; sub++ {
			for range loginAlertThreshold - 1 {
				events.record(event{Type: eventLoginFailed, IP: inSlash48("2001:db8:cc", sub, 0), Reason: loginRateLimited})
			}
		}
		for range 60 {
			clock.advance(time.Second)
			for range perSecond {
				events.record(event{Type: eventLoginFailed, IP: target, Reason: loginRateLimited})
			}
			for range 100 {
				ip := inSlash48("2001:db8:cc", sub%65536, sub/65536)
				sub++
				for range loginAlertThreshold - 1 {
					events.record(event{Type: eventLoginFailed, IP: ip, Reason: loginRateLimited})
				}
			}
		}
		warned := false
		for _, alert := range events.loginAlerts() {
			warned = warned || alert.IP == target
		}
		if !warned && !events.alertsIncomplete() {
			t.Errorf("%d failures a second: neither a warning nor a notice that the count is incomplete", perSecond)
		}
	}
}

func TestAFloodOfSingleFailuresDoesNotPushOutAWarning(t *testing.T) {
	clock := &testClock{now: time.Date(2026, 11, 29, 0, 0, 0, 0, time.UTC)}
	events := newIdleEventLog("", 1<<22, clock.Now)
	const target = "198.51.100.66"
	for range loginAlertThreshold {
		events.record(event{Type: eventLoginFailed, IP: target, Reason: loginRateLimited})
	}
	for k := range 100_000 {
		events.record(event{Type: eventLoginFailed, IP: inSlash48("2001:db8:dd", k%65536, k/65536), Reason: loginRateLimited})
	}
	warned := false
	for _, alert := range events.loginAlerts() {
		warned = warned || alert.IP == target
	}
	if !warned {
		t.Fatal("100000 addresses with one failure each pushed out the warning")
	}
	// The hosts of one /64 are one address.
	one := newIdleEventLog("", 1<<22, clock.Now)
	for k := range 20_000 {
		one.record(event{Type: eventLoginFailed, IP: inSlash48("2001:db8:ee", 7, k), Reason: loginRateLimited})
	}
	if alerts := one.loginAlerts(); len(alerts) != 1 || alerts[0].IP != "2001:db8:ee:7::/64" || alerts[0].Failures != 20_000 {
		t.Fatalf("one /64's hosts are warned about as %+v", alerts)
	}
}

func TestEmailsThatAreNoAccountAreNotRecordedHoweverTheyAreWritten(t *testing.T) {
	c := newConsoleTest(t)
	c.signInAdmin()
	for _, typed := range []string{"Summer@2026.home", "OWNER@example.com.", "owner@example.com​"} {
		c.apiLogin(typed, "whatever", deviceInfo{Role: roleController, InstallationID: "c", Name: "MacBook"})
	}
	c.apiLogin(" owner@example.com ", "whatever", deviceInfo{Role: roleController, InstallationID: "c", Name: "MacBook"})
	recorded := waitForEvents(t, c, func(e event) bool { return e.Account == "owner@example.com" })
	unknown := 0
	for _, e := range recorded {
		if e.Type == eventLoginFailed && e.Account == unknownAccount {
			unknown++
		}
	}
	for _, line := range eventLines(t, c.dataDir) {
		for _, typed := range []string{"summer@2026.home", "example.com.\"", "​", `​`} {
			if strings.Contains(strings.ToLower(line), typed) {
				t.Errorf("an email that is no account was recorded: %s", line)
			}
		}
	}
	if unknown != 3 {
		t.Fatalf("%d failures were recorded as an unknown account; want 3", unknown)
	}
}

// liveHeap is the heap the last finished collection found in use. Unlike HeapInuse, it leaves out
// the garbage the collector has not got to yet, so a collector that runs late on a loaded machine does
// not grow it.
func liveHeap() uint64 {
	sample := []metrics.Sample{{Name: "/gc/heap/live:bytes"}}
	metrics.Read(sample)
	return sample[0].Value.Uint64()
}

// eventReadLiveHeapLimit is how much the live heap may grow while the page's query or the export reads
// the event log's big days. Read a line at a time, a day keeps a few hundred KB; a collection also
// counts as live what is allocated while it runs, which its pacing keeps near the heap goal, 4 MB for
// a heap this small (up to 5.2 MB seen under -race on a loaded machine). A day of 15 MB read whole into
// a buffer its size keeps 14 MB live, its 40000 events kept until the end 16 MB; a day of 22 MB more
// (DKS-588).
const eventReadLiveHeapLimit = 10 << 20

// peakLiveHeapGrowth runs do while collecting every few milliseconds, and returns how much the largest
// live heap it found is over the one before do, and how many times it collected while do ran.
func peakLiveHeapGrowth(do func()) (grown int64, collections int) {
	runtime.GC()
	base := liveHeap()
	peak, collected := base, 0
	stop := make(chan struct{})
	var sampling sync.WaitGroup
	sampling.Go(func() {
		for {
			runtime.GC()
			peak = max(peak, liveHeap())
			collected++
			select {
			case <-stop:
				return
			case <-time.After(5 * time.Millisecond):
			}
		}
	})
	// do may end the test early; the sampling still stops.
	defer func() {
		close(stop)
		sampling.Wait()
		grown, collections = int64(peak)-int64(base), collected
	}()
	do()
	return
}

func TestThePageAndTheExportOfManyFullDaysKeepBoundedMemory(t *testing.T) {
	c := newConsoleTest(t)
	owner := c.signInAdmin()
	// Reading 80000 lines under -race on a loaded machine takes longer than the 5 seconds the other
	// tests' client waits: this test is about memory, not time (DKS-586).
	client := *owner
	client.Timeout = time.Minute
	now := c.clock.Now().UTC()
	// Two days of 15 MB rather than more, smaller ones, so that reading even one day whole, or keeping
	// all of one day's matches, is over the limit (DKS-588).
	const days, linesPerDay = 2, 40_000 // about 30 MB in the test's temporary directory
	for d := range days {
		writeBigDay(t, c.dataDir, now.AddDate(0, 0, -d).Truncate(24*time.Hour), linesPerDay)
	}
	measure := func(name string, do func()) {
		t.Helper()
		grown, collections := peakLiveHeapGrowth(do)
		t.Logf("%s: the live heap grew %d KB at most over %d collections", name, grown>>10, collections)
		if grown > eventReadLiveHeapLimit {
			t.Errorf("%s: the live heap grew %d MB over %d days of %d events", name, grown>>20, days, linesPerDay)
		}
	}
	for _, page := range []struct{ name, path string }{
		{"the page", "/event-log"},
		{"a filter that matches nothing", "/event-log?ip=10.9.9.9"},
	} {
		measure(page.name, func() {
			if status, _ := c.get(&client, page.path); status != http.StatusOK {
				t.Fatalf("%s: status %d", page.name, status)
			}
		})
	}
	exported := int64(0)
	measure("the export", func() {
		response, err := client.Get(c.server.URL + "/event-log.csv")
		if err != nil {
			t.Fatal(err)
		}
		defer response.Body.Close()
		if exported, err = io.Copy(io.Discard, response.Body); err != nil {
			t.Fatal(err)
		}
	})
	if exported < days*linesPerDay*50 {
		t.Fatalf("the export is %d bytes", exported)
	}
}

func TestAnExportReadsTheSameDaysTwiceWhileOneExpires(t *testing.T) {
	today := time.Date(2026, 11, 29, 0, 0, 0, 0, time.UTC)
	oldest := today.AddDate(0, 0, 1-eventRetentionDays)
	// The oldest day expires between the two reads of the export.
	c := newConfiguredConsoleTest(t, func(s *signaling, _ *accountStore) {
		s.events.betweenExportReads = func() {
			if err := os.Remove(filepath.Join(s.events.dir, eventFileName(oldest))); err != nil {
				t.Error(err)
			}
		}
	})
	if !c.clock.Now().Equal(today) {
		t.Fatalf("the test clock starts at %v", c.clock.Now())
	}
	owner := c.signInAdmin()
	writeBigDay(t, c.dataDir, oldest, 10)
	writeBigDay(t, c.dataDir, today, 10)
	records := readCSV(t, c, owner, "/event-log.csv?type=login.failed")
	if len(records) != 1+20 {
		t.Fatalf("the export holds %d events; want the 20 its first read counted", len(records)-1)
	}
}
