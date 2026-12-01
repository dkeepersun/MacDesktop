package main

import (
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"testing"
	"time"

	"github.com/coder/websocket"
)

// Fake coturn output (DKS-514): usage lines as coturn 4.19.2 writes them with `verbose`.

const testRealm = "desktop.example.test"

func coturnUsageLine(at time.Time, peer bool, username string, received, sent uint64) string {
	kind := "usage"
	if peer {
		kind = "peer usage"
	}
	return fmt.Sprintf("%s INFO %s: realm=<%s>, username=<%s>, rp=12, rb=%d, sp=34, sb=%d (session 001000000000000001)\n",
		at.Format(coturnTimeLayout), kind, testRealm, username, received, sent)
}

func turnUsername(startedAt time.Time, installationID string) string {
	return strconv.FormatInt(startedAt.Add(turnCredentialLifetime).Unix(), 10) + ":" + installationID
}

func appendCoturnLog(t *testing.T, dir, name string, lines ...string) {
	t.Helper()
	file, err := os.OpenFile(filepath.Join(dir, name), os.O_WRONLY|os.O_APPEND|os.O_CREATE, 0o660)
	if err != nil {
		t.Fatal(err)
	}
	defer file.Close()
	if _, err := file.WriteString(strings.Join(lines, "")); err != nil {
		t.Fatal(err)
	}
}

func fileSize(t *testing.T, path string) int64 {
	t.Helper()
	info, err := os.Stat(path)
	if err != nil {
		t.Fatal(err)
	}
	return info.Size()
}

func TestParseRelayUsageReadsBothSidesAndIgnoresOtherLines(t *testing.T) {
	now := time.Date(2026, 12, 1, 9, 0, 0, 0, time.UTC)
	at := time.Date(2026, 11, 30, 23, 59, 59, 500e6, time.FixedZone("", 9*3600))
	username := "1764633600:host-1"

	usage, ok, malformed := parseRelayUsage(strings.TrimSuffix(coturnUsageLine(at, false, username, 1000, 24), "\n"), now)
	if !ok || malformed || usage.peer || usage.username != username || usage.bytes != 1024 || !usage.at.Equal(at) {
		t.Fatalf("client side = %+v, %v, %v", usage, ok, malformed)
	}
	if usage.at.Location() != time.UTC {
		t.Errorf("usage time is not UTC: %v", usage.at)
	}
	peer, ok, _ := parseRelayUsage(strings.TrimSuffix(coturnUsageLine(at, true, username, 7, 3), "\n"), now)
	if !ok || !peer.peer || peer.bytes != 10 {
		t.Fatalf("peer side = %+v, %v", peer, ok)
	}
	// With log-file-line coturn puts the source position before the level.
	withPosition := "2026-12-01T00:00:00.000+0000 ns_ioalib_engine_impl.c(4926) INFO usage: realm=<r>, username=<1:a>, " +
		"rp=1, rb=5, sp=1, sb=5 (session 000000000000000001)"
	if usage, ok, _ := parseRelayUsage(withPosition, now); !ok || usage.bytes != 10 {
		t.Errorf("line with source position = %+v, %v", usage, ok)
	}
	// Another timestamp format still counts, on the day it was read.
	if usage, ok, _ := parseRelayUsage("1764633600 INFO usage: realm=<r>, username=<1:a>, rp=1, rb=1, sp=1, sb=1 (session 1)", now); !ok || !usage.at.Equal(now) {
		t.Errorf("line with another timestamp = %+v, %v", usage, ok)
	}

	for _, line := range []string{
		"2026-12-01T00:00:00.000+0000 INFO session 001000000000000001: closed (2nd stage), user <1:a> realm <r> origin <>, local 10.0.0.1:3478, remote 1.2.3.4:5, reason: allocation timeout",
		"2026-12-01T00:00:00.000+0000 INFO realm <r> user <1:a>: incoming packet ALLOCATE processed, success (session 001000000000000001)",
		"",
	} {
		if _, ok, malformed := parseRelayUsage(line, now); ok || malformed {
			t.Errorf("%q: usage %v, malformed %v; want another of coturn's lines", line, ok, malformed)
		}
	}
}

func TestMalformedUsageLinesAreCountedNotRead(t *testing.T) {
	now := time.Date(2026, 12, 1, 9, 0, 0, 0, time.UTC)
	good := strings.TrimSuffix(coturnUsageLine(now, false, "1:a", 1, 1), "\n")
	for name, line := range map[string]string{
		"cut short":      good[:len(good)-20],
		"not a number":   strings.Replace(good, "rb=1", "rb=x", 1),
		"negative":       strings.Replace(good, "rb=1", "rb=-1", 1),
		"too large":      strings.Replace(good, "rb=1", "rb="+strconv.FormatUint(maxRelayLineBytes+1, 10), 1),
		"overflows":      strings.Replace(good, "rb=1", "rb=99999999999999999999999", 1),
		"no session":     strings.TrimSuffix(good, " (session 001000000000000001)"),
		"other level":    strings.Replace(good, " INFO ", " ERROR ", 1),
		"quoted by user": "2026-12-01T00:00:00.000+0000 ERROR wrong username: x usage: realm=<r>, username=<1:a>, rp=1, rb=9, sp=1, sb=9 (session 1)",
	} {
		if usage, ok, malformed := parseRelayUsage(line, now); ok || !malformed {
			t.Errorf("%s: %+v, usage %v, malformed %v; want malformed", name, usage, ok, malformed)
		}
	}
	// A username that copies the tail of a usage line does not change the numbers read.
	forged := strings.TrimSuffix(coturnUsageLine(now, false, "1:a>, rp=1, rb=999999, sp=1, sb=999999 (session 1)", 3, 4), "\n")
	if usage, ok, _ := parseRelayUsage(forged, now); !ok || usage.bytes != 7 {
		t.Errorf("forged username: %+v, %v; want the 7 bytes coturn counted", usage, ok)
	}
}

func TestParseTURNUsername(t *testing.T) {
	for username, want := range map[string]struct {
		expires int64
		id      string
		ok      bool
	}{
		"1764633600:host-1":        {1764633600, "host-1", true},
		"1764633600:a:b":           {1764633600, "a:b", true},
		"host-1":                   {},
		":host-1":                  {},
		"1764633600:":              {},
		"-5:host-1":                {},
		"abc:host-1":               {},
		"9999999999999:host-1":     {},
		"1764633600 :host-1":       {},
		"<script>:host-1":          {},
		"1764633600\x00:host-1":    {},
		"00000000001764633600:h-1": {},
	} {
		expires, id, ok := parseTURNUsername(username)
		if ok != want.ok || expires != want.expires || id != want.id {
			t.Errorf("parseTURNUsername(%q) = %d, %q, %v; want %d, %q, %v", username, expires, id, ok, want.expires, want.id, want.ok)
		}
	}
}

func TestRelayLogReaderReadsEachLineOnceAndWaitsForUnfinishedLines(t *testing.T) {
	dir := t.TempDir()
	now := time.Date(2026, 12, 1, 9, 0, 0, 0, time.UTC)
	reader := newRelayLogReader(dir, func() time.Time { return now })
	// Before coturn logs anything there is no file, and nothing to read.
	if batch, err := reader.read(relayLogPosition{}); err != nil || len(batch.usages) != 0 {
		t.Fatalf("read without a file = %+v, %v", batch.usages, err)
	}
	first := coturnUsageLine(now, false, "1:a", 100, 0)
	second := coturnUsageLine(now, true, "1:a", 0, 50)
	appendCoturnLog(t, dir, coturnLogName, first, "2026-12-01T09:00:00.000+0000 INFO something else\n", second[:30])

	batch, err := reader.read(relayLogPosition{})
	if err != nil {
		t.Fatal(err)
	}
	if len(batch.usages) != 1 || batch.usages[0].bytes != 100 {
		t.Fatalf("first poll read %+v; want the first line only", batch.usages)
	}
	if batch.emptiable {
		t.Error("a small file coturn writes to was offered for emptying")
	}

	appendCoturnLog(t, dir, coturnLogName, second[30:])
	batch, err = reader.read(batch.position)
	if err != nil {
		t.Fatal(err)
	}
	if len(batch.usages) != 1 || !batch.usages[0].peer || batch.usages[0].bytes != 50 {
		t.Fatalf("second poll read %+v; want the finished second line only", batch.usages)
	}
	batch, err = reader.read(batch.position)
	if err != nil || len(batch.usages) != 0 {
		t.Fatalf("third poll read %+v, %v; want nothing new", batch.usages, err)
	}
}

func TestRelayLogReaderFollowsTheFileWhenItIsEmptiedOrReplaced(t *testing.T) {
	dir := t.TempDir()
	now := time.Date(2026, 12, 1, 0, 0, 5, 0, time.UTC)
	reader := newRelayLogReader(dir, func() time.Time { return now })
	line := coturnUsageLine(now, false, "1:a", 10, 0)
	reader.truncateAfter = int64(len(line)) * 2
	path := filepath.Join(dir, coturnLogName)

	appendCoturnLog(t, dir, coturnLogName, line)
	batch, _ := reader.read(relayLogPosition{})
	if len(batch.usages) != 1 || batch.emptiable {
		t.Fatalf("first read = %+v, emptiable %v", batch.usages, batch.emptiable)
	}
	// Read to its end past truncateAfter, the file may be emptied.
	appendCoturnLog(t, dir, coturnLogName, line)
	batch, _ = reader.read(batch.position)
	if len(batch.usages) != 1 || !batch.emptiable || batch.size != fileSize(t, path) {
		t.Fatalf("second read = %+v, emptiable %v, size %d", batch.usages, batch.emptiable, batch.size)
	}
	if emptied, err := reader.truncate(batch.position, batch.size); !emptied || err != nil {
		t.Fatalf("truncate = %v, %v", emptied, err)
	}
	if size := fileSize(t, path); size != 0 {
		t.Errorf("the file holds %d bytes after emptying", size)
	}
	// coturn appends after the emptying: the new lines start the file and are read from its start,
	// though the saved offset was not reset.
	appendCoturnLog(t, dir, coturnLogName, coturnUsageLine(now, false, "1:a", 7, 0))
	batch, _ = reader.read(batch.position)
	if len(batch.usages) != 1 || batch.usages[0].bytes != 7 {
		t.Fatalf("read after emptying = %+v; want the line written since", batch.usages)
	}

	// The file is deleted and coturn opens a new one ("log file reopened"), which grew past the old
	// offset by the next poll: it is another file, read from its start.
	position := batch.position
	if err := os.Remove(path); err != nil {
		t.Fatal(err)
	}
	appendCoturnLog(t, dir, coturnLogName, strings.Repeat(coturnUsageLine(now, false, "1:a", 1, 0), 3))
	batch, _ = reader.read(position)
	if len(batch.usages) != 3 || batch.position.Inode == position.Inode {
		t.Fatalf("read of the new file = %d lines at %+v; want all 3 of it", len(batch.usages), batch.position)
	}
	// Emptying checks the file is still the one read.
	if emptied, err := reader.truncate(position, fileSize(t, path)); emptied || err != nil {
		t.Errorf("another file was emptied: %v, %v", emptied, err)
	}
}

func TestRelayLogReaderBoundsWhatAFloodCosts(t *testing.T) {
	dir := t.TempDir()
	now := time.Date(2026, 12, 1, 9, 0, 0, 0, time.UTC)
	reader := newRelayLogReader(dir, func() time.Time { return now })
	line := coturnUsageLine(now, false, "1:a", 1, 0)
	reader.maxReadBytes = int64(len(line)) * 3
	reader.truncateAfter = int64(len(line)) * 5
	reader.skipBeyond = int64(len(line)) * 20
	path := filepath.Join(dir, coturnLogName)

	// A poll reads at most maxReadBytes; the rest waits.
	appendCoturnLog(t, dir, coturnLogName, strings.Repeat(line, 5))
	batch, _ := reader.read(relayLogPosition{})
	if len(batch.usages) != 3 || batch.emptiable {
		t.Fatalf("first poll read %d lines, emptiable %v; want 3, not emptiable", len(batch.usages), batch.emptiable)
	}
	batch, _ = reader.read(batch.position)
	if len(batch.usages) != 2 || !batch.emptiable {
		t.Fatalf("second poll read %d lines, emptiable %v; want the other 2, emptiable", len(batch.usages), batch.emptiable)
	}

	// coturn writes after the read: the file is left for the next poll instead of losing the line.
	appendCoturnLog(t, dir, coturnLogName, line)
	if emptied, err := reader.truncate(batch.position, batch.size); emptied || err != nil {
		t.Errorf("a file written since its read was emptied: %v, %v", emptied, err)
	}

	// More left unread than skipBeyond is skipped and offered for emptying.
	if err := os.Truncate(path, 0); err != nil {
		t.Fatal(err)
	}
	// After emptying the file, poll reads it again from offset 0.
	appendCoturnLog(t, dir, coturnLogName, strings.Repeat(line, 21))
	batch, _ = reader.read(relayLogPosition{Inode: batch.position.Inode})
	if len(batch.usages) != 0 || batch.skipped != fileSize(t, path) || !batch.emptiable {
		t.Fatalf("flooded file: %d lines, skipped %d, emptiable %v; want it skipped whole", len(batch.usages), batch.skipped, batch.emptiable)
	}

	// A line longer than coturn writes is skipped to its end and counted; one coturn has not finished
	// waits.
	if err := os.Truncate(path, 0); err != nil {
		t.Fatal(err)
	}
	reader.maxReadBytes, reader.skipBeyond = 1<<20, 1<<20
	appendCoturnLog(t, dir, coturnLogName, strings.Repeat("x", maxRelayLineLength*2))
	batch, _ = reader.read(relayLogPosition{Inode: batch.position.Inode})
	if batch.position.Offset != 0 || batch.malformed != 0 {
		t.Fatalf("unfinished long line: %+v, %d malformed; want it left for later", batch.position, batch.malformed)
	}
	appendCoturnLog(t, dir, coturnLogName, "\n", line)
	batch, _ = reader.read(batch.position)
	if len(batch.usages) != 1 || batch.malformed != 1 {
		t.Fatalf("after a long line: %d lines, %d malformed; want 1 and 1", len(batch.usages), batch.malformed)
	}
}

func TestRelayLogReaderRefusesLinks(t *testing.T) {
	dir := t.TempDir()
	now := time.Date(2026, 12, 1, 9, 0, 0, 0, time.UTC)
	reader := newRelayLogReader(dir, func() time.Time { return now })
	elsewhere := t.TempDir()
	appendCoturnLog(t, elsewhere, "secret.log", coturnUsageLine(now, false, "1:a", 1, 1))
	if err := os.Symlink(filepath.Join(elsewhere, "secret.log"), filepath.Join(dir, coturnLogName)); err != nil {
		t.Fatal(err)
	}
	if batch, err := reader.read(relayLogPosition{}); err == nil || len(batch.usages) != 0 {
		t.Errorf("a log file that is a symbolic link was read: %+v, %v", batch.usages, err)
	}
	if emptied, err := reader.truncate(relayLogPosition{}, 0); emptied || err == nil {
		t.Errorf("a log file that is a symbolic link was emptied: %v, %v", emptied, err)
	}

	link := filepath.Join(t.TempDir(), "logs")
	if err := os.Symlink(elsewhere, link); err != nil {
		t.Fatal(err)
	}
	if _, err := newRelayLogReader(link, reader.now).read(relayLogPosition{}); err == nil {
		t.Error("a log directory that is a symbolic link was read")
	}
}

// relayLedgerTest is a ledger reading fake coturn files, with a clock it controls.
type relayLedgerTest struct {
	t       *testing.T
	dataDir string
	logDir  string
	clock   *testClock
	traffic *relayTraffic
}

func newRelayLedgerTest(t *testing.T, now time.Time) *relayLedgerTest {
	test := &relayLedgerTest{t: t, dataDir: t.TempDir(), logDir: t.TempDir(), clock: &testClock{now: now}}
	test.traffic = openRelayTraffic(test.dataDir, test.logDir, test.clock.Now)
	return test
}

// knownDevices attributes host-1 and controller-1 to their devices, by name, and nothing else.
func knownDevices(usages []relayUsage) []relayCharge {
	var charges []relayCharge
	for _, usage := range usages {
		charge := relayCharge{at: usage.at, bytes: usage.bytes}
		if _, id, ok := parseTURNUsername(usage.username); ok {
			switch id {
			case "host-1":
				charge.device, charge.name = deviceID{roleHost, id}, "Mac mini"
			case "controller-1":
				charge.device, charge.name = deviceID{roleController, id}, "MacBook"
			}
		}
		charges = append(charges, charge)
	}
	return charges
}

func (test *relayLedgerTest) log(lines ...string) {
	test.t.Helper()
	appendCoturnLog(test.t, test.logDir, coturnLogName, lines...)
}

// removeExpired runs the event log's cleanup of events/, which takes the ledger's day files too.
func (test *relayLedgerTest) removeExpired() {
	newIdleEventLog(test.dataDir, 1, test.clock.Now).removeExpired()
}

func TestRelayLedgerSumsTheMonthAndRanksDevices(t *testing.T) {
	now := time.Date(2026, 12, 15, 12, 0, 0, 0, time.UTC)
	test := newRelayLedgerTest(t, now)
	lines := []string{
		coturnUsageLine(now, false, "1:host-1", 3<<20, 1<<20),
		coturnUsageLine(now, true, "1:host-1", 1<<20, 0),
		coturnUsageLine(now.Add(-24*time.Hour), false, "1:controller-1", 512, 512),
		coturnUsageLine(now, false, "1:unknown-device", 100, 0),
		coturnUsageLine(now, false, "not a turn username", 24, 0),
	}
	// More devices than the top 5 shows: hosts named after their bytes.
	for i := range 6 {
		lines = append(lines, coturnUsageLine(now, false, fmt.Sprintf("1:other-%d", i), uint64(i+1), 0))
	}
	test.log(lines...)
	test.traffic.poll(func(usages []relayUsage) []relayCharge {
		charges := knownDevices(usages)
		for i, usage := range usages {
			if _, id, ok := parseTURNUsername(usage.username); ok && strings.HasPrefix(id, "other-") {
				charges[i].device, charges[i].name = deviceID{roleHost, id}, id
			}
		}
		return charges
	})

	overview := test.traffic.overview()
	if overview.Month != "2026 年 12 月（UTC）" {
		t.Errorf("month = %q", overview.Month)
	}
	wantTotal := uint64(5<<20 + 1024 + 124 + 21)
	if overview.Total != bytesText(wantTotal) {
		t.Errorf("total = %q; want %q", overview.Total, bytesText(wantTotal))
	}
	if overview.Unattributed != "124 B" {
		t.Errorf("unattributed = %q; want 124 B", overview.Unattributed)
	}
	want := []relayTopDevice{
		{Name: "Mac mini", Role: "主机", Bytes: "5.0 MB"},
		{Name: "MacBook", Role: "控制端", Bytes: "1.0 KB"},
		{Name: "other-5", Role: "主机", Bytes: "6 B"},
		{Name: "other-4", Role: "主机", Bytes: "5 B"},
		{Name: "other-3", Role: "主机", Bytes: "4 B"},
	}
	if fmt.Sprint(overview.Top) != fmt.Sprint(want) {
		t.Errorf("top devices = %+v; want %+v", overview.Top, want)
	}
}

func TestRelayLedgerStartsEachMonthAfreshAndKeepsDaysForRetention(t *testing.T) {
	end := time.Date(2026, 11, 30, 23, 59, 0, 0, time.UTC)
	test := newRelayLedgerTest(t, end)
	test.log(coturnUsageLine(end, false, "1:host-1", 1000, 0))
	test.traffic.poll(knownDevices)
	if got := test.traffic.overview().Total; got != "1000 B" {
		t.Fatalf("November total = %q", got)
	}

	// The line of November's last second, read in December, still counts for November.
	test.clock.advance(2 * time.Minute)
	december := test.clock.Now()
	test.log(coturnUsageLine(end.Add(30*time.Second), false, "1:host-1", 7, 0), coturnUsageLine(december, false, "1:host-1", 20, 0))
	test.traffic.poll(knownDevices)
	overview := test.traffic.overview()
	if overview.Month != "2026 年 12 月（UTC）" || overview.Total != "20 B" {
		t.Fatalf("December overview = %+v; want only December's 20 B", overview)
	}
	if len(overview.Top) != 1 || overview.Top[0].Bytes != "20 B" {
		t.Errorf("December top devices = %+v", overview.Top)
	}
	var november relayDayFile
	readJSON(t, filepath.Join(test.dataDir, "events", "relay-traffic-2026-11-30.json"), &november)
	if november.TotalBytes != 1007 {
		t.Errorf("November 30 day file = %+v; want 1007 bytes", november)
	}

	// Days stay for the retention period, then go from the ledger and the event directory.
	test.clock.advance(eventRetentionDays * 24 * time.Hour)
	test.log(coturnUsageLine(test.clock.Now(), false, "1:host-1", 1, 0))
	test.traffic.poll(knownDevices)
	test.removeExpired()
	if _, err := os.Stat(filepath.Join(test.dataDir, "events", "relay-traffic-2026-11-30.json")); !os.IsNotExist(err) {
		t.Errorf("an expired day file is still there: %v", err)
	}
	test.traffic.mu.Lock()
	_, kept := test.traffic.state.Days["2026-11-30"]
	test.traffic.mu.Unlock()
	if kept {
		t.Error("the ledger still keeps a day past the retention period and the month")
	}
}

func TestRelayLedgerKeepsTheWholeMonthPastTheRetentionPeriod(t *testing.T) {
	first := time.Date(2026, 12, 1, 0, 0, 1, 0, time.UTC)
	test := newRelayLedgerTest(t, first)
	test.log(coturnUsageLine(first, false, "1:host-1", 100, 0))
	test.traffic.poll(knownDevices)
	// On the 31st the 1st is past the 30 days the day files are kept, and still in the month.
	test.clock.advance(30*24*time.Hour + time.Hour)
	test.log(coturnUsageLine(test.clock.Now(), false, "1:host-1", 1, 0))
	test.traffic.poll(knownDevices)
	if got := test.traffic.overview().Total; got != "101 B" {
		t.Errorf("total on December 31 = %q; want the whole month's 101 B", got)
	}
	test.removeExpired()
	if _, err := os.Stat(filepath.Join(test.dataDir, "events", "relay-traffic-2026-12-01.json")); !os.IsNotExist(err) {
		t.Errorf("the day file of December 1 outlived the retention period: %v", err)
	}
	if _, err := os.Stat(filepath.Join(test.dataDir, "events", "relay-traffic-2026-12-31.json")); err != nil {
		t.Errorf("today's day file went with the expired ones: %v", err)
	}
}

func readJSON(t *testing.T, path string, value any) {
	t.Helper()
	contents, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	if err := json.Unmarshal(contents, value); err != nil {
		t.Fatal(err)
	}
}

func TestRelayLedgerSurvivesARestartWithoutCountingTwice(t *testing.T) {
	now := time.Date(2026, 12, 1, 9, 0, 0, 0, time.UTC)
	test := newRelayLedgerTest(t, now)
	test.log(coturnUsageLine(now, false, "1:host-1", 100, 0))
	test.traffic.poll(knownDevices)

	restarted := openRelayTraffic(test.dataDir, test.logDir, test.clock.Now)
	test.log(coturnUsageLine(now, false, "1:host-1", 5, 0))
	restarted.poll(knownDevices)
	if got := restarted.overview().Total; got != "105 B" {
		t.Errorf("total after a restart = %q; want 105 B", got)
	}
	for _, path := range []string{
		filepath.Join(test.dataDir, relayTrafficStateName),
		filepath.Join(test.dataDir, "events", "relay-traffic-2026-12-01.json"),
	} {
		info, err := os.Stat(path)
		if err != nil {
			t.Fatal(err)
		}
		if mode := info.Mode().Perm(); mode != 0o600 {
			t.Errorf("%s has mode %o; want 0600", path, mode)
		}
	}
	if info, err := os.Stat(filepath.Join(test.dataDir, "events")); err != nil || info.Mode().Perm() != 0o700 {
		t.Errorf("events/ = %v, %v; want a 0700 directory", info, err)
	}

	// A damaged ledger starts afresh and keeps the Go service running.
	if err := os.WriteFile(filepath.Join(test.dataDir, relayTrafficStateName), []byte("{"), 0o600); err != nil {
		t.Fatal(err)
	}
	if fresh := openRelayTraffic(test.dataDir, test.logDir, test.clock.Now); fresh.overview().Total != "0 B" {
		t.Errorf("a damaged ledger loaded as %+v", fresh.overview())
	}
}

func TestRelayLedgerKeepsCoturnsFilesWhenItCannotSave(t *testing.T) {
	now := time.Date(2026, 12, 1, 9, 0, 0, 0, time.UTC)
	test := newRelayLedgerTest(t, now)
	test.traffic.logs.truncateAfter = 1
	test.log(coturnUsageLine(now, false, "1:host-1", 100, 0))
	// events/ as a symbolic link: the day file is refused, so the ledger is not saved in full.
	if err := os.Symlink(t.TempDir(), filepath.Join(test.dataDir, "events")); err != nil {
		t.Fatal(err)
	}
	test.traffic.poll(knownDevices)
	logPath := filepath.Join(test.logDir, coturnLogName)
	if fileSize(t, logPath) == 0 {
		t.Fatal("coturn's file was emptied although the ledger could not be saved")
	}
	if err := os.Remove(filepath.Join(test.dataDir, "events")); err != nil {
		t.Fatal(err)
	}
	test.traffic.poll(knownDevices)
	if fileSize(t, logPath) != 0 {
		t.Error("coturn's file was not emptied once the ledger was saved")
	}
	if got := test.traffic.overview().Total; got != "100 B" {
		t.Errorf("total = %q; want each line counted once", got)
	}
}

func TestDayFilesHoldTotalsAndNoUsernames(t *testing.T) {
	now := time.Date(2026, 12, 1, 9, 0, 0, 0, time.UTC)
	test := newRelayLedgerTest(t, now)
	forged := "1:password=hunter2"
	test.log(coturnUsageLine(now, false, "1:host-1", 10, 0), coturnUsageLine(now, false, forged, 5, 0))
	test.traffic.poll(knownDevices)
	var day relayDayFile
	path := filepath.Join(test.dataDir, "events", "relay-traffic-2026-12-01.json")
	readJSON(t, path, &day)
	want := relayDayFile{Date: "2026-12-01", TotalBytes: 15, UnattributedBytes: 5,
		Devices: []relayDeviceBytes{{Role: roleHost, InstallationID: "host-1", Name: "Mac mini", Bytes: 10}}}
	if fmt.Sprint(day) != fmt.Sprint(want) {
		t.Errorf("day file = %+v; want %+v", day, want)
	}
	for _, file := range []string{path, filepath.Join(test.dataDir, relayTrafficStateName)} {
		contents, _ := os.ReadFile(file)
		if strings.Contains(string(contents), "hunter2") || strings.Contains(string(contents), "1:host-1") {
			t.Errorf("%s keeps a username: %s", file, contents)
		}
	}
	// The event log's day files are still the only ones it reads.
	if eventFilePattern.MatchString(filepath.Base(path)) {
		t.Error("the event log would read the relay traffic day file as events")
	}
}

func TestBytesText(t *testing.T) {
	for n, want := range map[uint64]string{
		0: "0 B", 1023: "1023 B", 1024: "1.0 KB", 1536: "1.5 KB", 5 << 20: "5.0 MB", 12_345_678_901: "11.5 GB", 3 << 40: "3.0 TB",
		1 << 52: "4096.0 TB",
	} {
		if got := bytesText(n); got != want {
			t.Errorf("bytesText(%d) = %q; want %q", n, got, want)
		}
	}
}

// relayConsoleTest is a console whose signaling issues TURN credentials and reads fake coturn files.
func newRelayConsoleTest(t *testing.T) (*consoleTest, string) {
	logDir := t.TempDir()
	c := newConfiguredConsoleTest(t, func(s *signaling, _ *accountStore) {
		s.turn = turnConfig{urls: []string{"turn:" + testRealm + ":3478"}, sharedSecret: "TURN-SHARED-SECRET-VALUE"}
	})
	c.signaling.mu.Lock()
	c.signaling.relayTraffic = openRelayTraffic(c.dataDir, logDir, c.clock.Now)
	c.signaling.mu.Unlock()
	return c, logDir
}

// startRelayedSession starts a session between host-1 and controller-1 and returns its ID and the two
// TURN usernames.
func startRelayedSession(t *testing.T, host, controller *websocket.Conn) (id, hostUsername, controllerUsername string) {
	t.Helper()
	requestSession(t, controller)
	toController := receiveType[sessionStarted](t, controller, typeSessionStarted)
	toHost := receiveType[sessionStarted](t, host, typeSessionStarted)
	return toController.SessionID, *toHost.ICEServers[0].Username, *toController.ICEServers[0].Username
}

var relayCellPattern = regexp.MustCompile(`<td data-column="relay">([^<]*)</td>`)

func relayCells(t *testing.T, page, section string) []string {
	t.Helper()
	var cells []string
	for _, match := range relayCellPattern.FindAllStringSubmatch(consoleSection(t, page, section), -1) {
		cells = append(cells, match[1])
	}
	return cells
}

func TestConsoleShowsEachSessionsRelayTrafficAndTheMonth(t *testing.T) {
	c, logDir := newRelayConsoleTest(t)
	owner := c.signInAdmin()
	host, controller := connectTestDevices(t, c.server.URL)
	id, hostUsername, controllerUsername := startRelayedSession(t, host, controller)
	if hostUsername == controllerUsername || !strings.HasSuffix(hostUsername, ":host-1") {
		t.Fatalf("usernames %q and %q do not name the devices", hostUsername, controllerUsername)
	}
	traffic := c.signaling.relayTraffic
	now := c.clock.Now()
	logName := coturnLogName

	_, page := c.get(owner, "/")
	if cells := relayCells(t, page, "sessions"); len(cells) != 1 || cells[0] != "—" {
		t.Errorf("relay traffic before coturn reports = %v; want —", cells)
	}
	if card := overviewCards(t, page)["relay"]; card.value != "0 B" {
		t.Errorf("month card before traffic = %+v", card)
	}

	// The host relays: both sides of its allocation count for it.
	appendCoturnLog(t, logDir, logName,
		coturnUsageLine(now, false, hostUsername, 2<<20, 1<<20),
		coturnUsageLine(now, true, hostUsername, 1<<20, 0),
		coturnUsageLine(now, false, "1764633600:stranger", 300, 0),
	)
	traffic.poll(c.signaling.attributeRelayUsage)
	_, page = c.get(owner, "/")
	if cells := relayCells(t, page, "sessions"); len(cells) != 1 || cells[0] != "4.0 MB" {
		t.Errorf("relay traffic of the session = %v; want 4.0 MB", cells)
	}
	card := overviewCards(t, page)["relay"]
	if card.value != bytesText(4<<20+300) || !strings.Contains(card.detail, "未归属 300 B") {
		t.Errorf("month card = %+v; want the total with 300 B unattributed", card)
	}
	top := regexp.MustCompile(`(?s)data-relay-top>.*?</div>`).FindString(page)
	if !strings.Contains(top, "<li>Mac mini <span class=\"muted\">主机</span> · <span class=\"bytes\">4.0 MB</span></li>") {
		t.Errorf("top devices = %s", top)
	}

	// The session ends; coturn's last lines come when the allocations close, and still count for it.
	send(t, controller, sessionEnded{envelope: envelope{Type: typeSessionEnded}, SessionID: id, Reason: reasonPeerEnded})
	receiveType[sessionEnded](t, host, typeSessionEnded)
	appendCoturnLog(t, logDir, logName, coturnUsageLine(now, false, controllerUsername, 0, 1<<20))
	traffic.poll(c.signaling.attributeRelayUsage)
	_, page = c.get(owner, "/")
	if cells := relayCells(t, page, "recent-sessions"); len(cells) != 1 || cells[0] != "5.0 MB" {
		t.Errorf("relay traffic of the ended session = %v; want 5.0 MB", cells)
	}
	top = regexp.MustCompile(`(?s)data-relay-top>.*?</div>`).FindString(page)
	if !strings.Contains(top, "MacBook <span class=\"muted\">控制端</span> · <span class=\"bytes\">1.0 MB</span>") {
		t.Errorf("top devices after the controller's line = %s", top)
	}
}

func TestRelayToRelayPeerTrafficIsNotCountedTwice(t *testing.T) {
	c, logDir := newRelayConsoleTest(t)
	owner := c.signInAdmin()
	host, controller := connectTestDevices(t, c.server.URL)
	id, hostUsername, controllerUsername := startRelayedSession(t, host, controller)
	send(t, controller, map[string]any{"type": typeSessionStats, "sessionId": id, "path": "relay",
		"localCandidateType": "relay", "remoteCandidateType": "relay", "rttMs": 20})
	reported := func() bool {
		c.signaling.mu.Lock()
		defer c.signaling.mu.Unlock()
		for _, current := range c.signaling.devices[deviceID{roleHost, "host-1"}].sessions {
			return current.quality != nil
		}
		return false
	}
	for deadline := time.Now().Add(5 * time.Second); !reported(); time.Sleep(10 * time.Millisecond) {
		if time.Now().After(deadline) {
			t.Fatal("the controller's report did not arrive")
		}
	}
	now := c.clock.Now()
	appendCoturnLog(t, logDir, coturnLogName,
		coturnUsageLine(now, false, hostUsername, 1000, 0),
		coturnUsageLine(now, true, hostUsername, 1000, 0),
		coturnUsageLine(now, false, controllerUsername, 0, 1000),
		coturnUsageLine(now, true, controllerUsername, 0, 1000),
	)
	c.signaling.relayTraffic.poll(c.signaling.attributeRelayUsage)
	_, page := c.get(owner, "/")
	if cells := relayCells(t, page, "sessions"); len(cells) != 1 || cells[0] != "2.0 KB" {
		t.Errorf("relay-to-relay session = %v; want only the two client sides, 2000 B", cells)
	}
	if got := overviewCards(t, page)["relay"].value; got != "2.0 KB" {
		t.Errorf("month total = %q; want 2000 B", got)
	}
}

func TestConsoleWithoutCoturnLogsSaysSo(t *testing.T) {
	c := newConsoleTest(t)
	owner := c.signInAdmin()
	_, page := c.get(owner, "/")
	card := overviewCards(t, page)["relay"]
	if card.value != "—" || card.detail != "没有读取 coturn 的用量日志" {
		t.Errorf("month card without coturn logs = %+v", card)
	}
	if strings.Contains(page, "data-relay-top") {
		t.Error("top devices are listed without coturn logs")
	}
}

func TestUsageOfDevicesWithoutAKnownSessionCountsForTheDevice(t *testing.T) {
	c, logDir := newRelayConsoleTest(t)
	connectTestDevices(t, c.server.URL)
	now := c.clock.Now()
	// A session from before a restart: the device is known, the session is not.
	appendCoturnLog(t, logDir, coturnLogName,
		coturnUsageLine(now, false, turnUsername(now.Add(-time.Hour), "host-1"), 64, 0),
		coturnUsageLine(now, false, turnUsername(now.Add(-time.Hour), "nobody"), 32, 0),
	)
	charges := []relayCharge{}
	c.signaling.relayTraffic.poll(func(usages []relayUsage) []relayCharge {
		charges = c.signaling.attributeRelayUsage(usages)
		return charges
	})
	if len(charges) != 2 || charges[0].device != (deviceID{roleHost, "host-1"}) || charges[0].name != "Mac mini" ||
		charges[1].device != (deviceID{}) {
		t.Errorf("charges = %+v; want host-1's device and one unattributed", charges)
	}
}
