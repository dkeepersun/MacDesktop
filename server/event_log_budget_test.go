package main

import (
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"os"
	"os/exec"
	"os/signal"
	"path/filepath"
	"runtime"
	"runtime/metrics"
	"strings"
	"sync"
	"syscall"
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

func TestTheAnonymousShareMatchesTheDayFileAfterWriteFailures(t *testing.T) {
	const limitTest = "MAC_DESKTOP_TEST_EVENT_FILE_LIMIT"
	if os.Getenv(limitTest) != "1" {
		// The file-size limit and its signal handler are process-wide.
		child := exec.CommandContext(t.Context(), os.Args[0], "-test.run=^"+t.Name()+"$")
		child.Env = append(os.Environ(), limitTest+"=1")
		if output, err := child.CombinedOutput(); err != nil {
			t.Fatalf("file-size limit test: %v\n%s", err, output)
		}
		return
	}
	signal.Ignore(syscall.SIGXFSZ)
	var originalLimit syscall.Rlimit
	if err := syscall.Getrlimit(syscall.RLIMIT_FSIZE, &originalLimit); err != nil {
		t.Fatal(err)
	}
	setLimit := func(t *testing.T, size uint64) {
		t.Helper()
		limit := originalLimit
		limit.Cur = size
		if err := syscall.Setrlimit(syscall.RLIMIT_FSIZE, &limit); err != nil {
			t.Fatal(err)
		}
	}

	const shareLines = 3
	for _, test := range []struct {
		name       string
		bytesShort int64
		wantSaved  int
	}{
		{name: "exact fit", wantSaved: shareLines},
		{name: "one byte over", bytesShort: 1, wantSaved: shareLines - 1},
	} {
		t.Run(test.name, func(t *testing.T) {
			dataDir := t.TempDir()
			now := func() time.Time { return time.Date(2026, 11, 29, 1, 0, 0, 0, time.UTC) }
			failure := event{Type: eventLoginFailed, Result: resultFailed, Reason: loginWrongPassword}
			seed := startEventLog(dataDir, eventQueueSize, now)
			seed.record(failure)
			seed.close()
			lines, lineSize := eventFileStats(t, dataDir)
			if lines != 1 {
				t.Fatalf("wrote %d initial records; want one", lines)
			}

			events := newIdleEventLog(dataDir, eventQueueSize, now)
			events.maxAnonymousBytes = shareLines*lineSize - test.bytesShort
			go events.write()
			t.Cleanup(events.close)
			recordAtFileLimit := func(size int64) {
				t.Helper()
				setLimit(t, uint64(size))
				defer setLimit(t, originalLimit.Cur)
				events.record(failure)
				flushEvents(t, events)
			}

			for saved := 1; saved < test.wantSaved; saved++ {
				recordAtFileLimit(int64(saved) * lineSize)
				events.record(failure)
				flushEvents(t, events)
				if lines, size := eventFileStats(t, dataDir); lines != saved+1 || size != int64(saved+1)*lineSize {
					t.Fatalf("after recovery %d, got %d lines and %d bytes; want %d failed sign-ins on disk", saved, lines, size, saved+1)
				}
			}
			// If the share-full event itself fails to write, the next attempt must still record it.
			recordAtFileLimit(int64(test.wantSaved) * lineSize)
			events.record(failure)
			flushEvents(t, events)
			records := decodeEvents(t, eventLines(t, dataDir))
			if len(records) != test.wantSaved+1 || records[test.wantSaved].Type != eventLogFull || records[test.wantSaved].Reason != anonymousLimitReason(events.maxAnonymousBytes) {
				t.Fatalf("after exceeding the share, got %+v; want %d failed sign-ins and one share-full event", records, test.wantSaved)
			}
		})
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
