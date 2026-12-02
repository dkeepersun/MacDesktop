package main

import (
	"bytes"
	"encoding/json"
	"log"
	"os"
	"regexp"
	"strings"
	"testing"
	"time"

	"github.com/coder/websocket"
)

// statsReport is a sessionStats message as a controller sends it, with only the fields a test sets.
func statsReport(sessionID string, fields map[string]any) map[string]any {
	report := map[string]any{"type": typeSessionStats, "sessionId": sessionID}
	for key, value := range fields {
		report[key] = value
	}
	return report
}

// settle waits until the Go service has handled everything the connection sent before: a request
// for a host that does not exist is answered in order.
func settle(t *testing.T, controller *websocket.Conn) {
	t.Helper()
	send(t, controller, sessionRequest{envelope: envelope{Type: typeSessionRequest}, HostInstallationID: "no-such-host"})
	receiveType[sessionRejected](t, controller, typeSessionRejected)
}

var sessionQualityCellPattern = regexp.MustCompile(`<td data-column="(path|rtt|bitrate|fps|loss|resolution)"[^>]*>([^<]*)</td>`)

// sessionQuality reads the quality columns of the only current session, or "" for 无数据.
func currentSessionQuality(t *testing.T, page string) map[string]string {
	t.Helper()
	sessions := consoleSection(t, page, "sessions")
	if strings.Contains(sessions, `<td colspan="6" data-column="quality">—（无数据）</td>`) {
		return nil
	}
	cells := make(map[string]string)
	for _, match := range sessionQualityCellPattern.FindAllStringSubmatch(sessions, -1) {
		cells[match[1]] = match[2]
	}
	if len(cells) != 6 {
		t.Fatalf("the current session shows neither its quality nor 无数据: %s", sessions)
	}
	return cells
}

func TestSessionStatsFixtureDecodes(t *testing.T) {
	data, err := os.ReadFile("../protocol/signaling/session-stats.json")
	if err != nil {
		t.Fatal(err)
	}
	message, err := decodeMessage(data)
	if err != nil {
		t.Fatal(err)
	}
	stats, ok := message.(*sessionStats)
	if !ok || stats.SessionID != "session-1" || stats.Path != "relay" || stats.LocalCandidateType != "relay" ||
		stats.RemoteCandidateType != "srflx" || *stats.RTTMs != 18.5 || *stats.BitrateKbps != 8210 || *stats.FPS != 59.8 ||
		*stats.PacketLossPercent != 0.42 || *stats.Width != 2560 || *stats.Height != 1440 || *stats.InputEchoMs != 24.25 {
		t.Fatalf("decoded %#v", message)
	}
}

func TestConsoleShowsTheQualityTheSessionsControllerReports(t *testing.T) {
	c := newConsoleTest(t)
	owner := c.signInAdmin()
	host, controller := connectTestDevices(t, c.server.URL)
	id := startSession(t, host, controller)
	_, page := c.get(owner, "/")
	for _, column := range []string{"路径", "延迟", "码率", "帧率", "丢包", "分辨率"} {
		if !strings.Contains(consoleSection(t, page, "sessions"), `<th scope="col">`+column+`</th>`) {
			t.Errorf("the session table has no %s column", column)
		}
	}
	if quality := currentSessionQuality(t, page); quality != nil {
		t.Fatalf("a session without a report shows %v", quality)
	}

	data, err := os.ReadFile("../protocol/signaling/session-stats.json")
	if err != nil {
		t.Fatal(err)
	}
	if err := controller.Write(t.Context(), websocket.MessageText, withSessionID(t, data, id)); err != nil {
		t.Fatal(err)
	}
	settle(t, controller)
	_, page = c.get(owner, "/")
	want := map[string]string{
		"path": "中继（本地 relay，远端 srflx）", "rtt": "18.5 ms", "bitrate": "8.21 Mb/s", "fps": "59.8 fps",
		"loss": "0.4%", "resolution": "2560 × 1440",
	}
	if got := currentSessionQuality(t, page); !mapsEqual(got, want) {
		t.Errorf("session quality = %v; want %v", got, want)
	}
	if detail := overviewCards(t, page)["sessions"].detail; detail != "走中继 1" {
		t.Errorf("relayed sessions = %q; want 1", detail)
	}
	// The host gets nothing: its menu reads its own WebRTC statistics.
	expectNoMessage(t, host, "host")
}

func mapsEqual(a, b map[string]string) bool {
	if len(a) != len(b) {
		return false
	}
	for key, value := range a {
		if b[key] != value {
			return false
		}
	}
	return true
}

func TestOnlyTheSessionsControllerReportsItsQuality(t *testing.T) {
	c := newConsoleTest(t)
	owner := c.signInAdmin()
	host, controller := connectTestDevices(t, c.server.URL)
	other := dialPeer(t, c.server)
	registerPeer(t, other, typeRegisterController, "controller-2", "iMac")
	receive[deviceList](t, other)
	receive[deviceList](t, controller)
	id := startSession(t, host, controller)

	// The host of the session, a controller of the same account outside it, and a report for a session
	// that does not exist are all dropped, and nobody is disconnected.
	send(t, host, statsReport(id, map[string]any{"path": "relay", "rttMs": 1}))
	sendHostState(t, host, "inSession")
	receive[deviceList](t, controller)
	send(t, other, statsReport(id, map[string]any{"path": "relay", "rttMs": 2}))
	settle(t, other)
	send(t, controller, statsReport("another-session", map[string]any{"path": "relay", "rttMs": 3}))
	settle(t, controller)
	_, page := c.get(owner, "/")
	if quality := currentSessionQuality(t, page); quality != nil {
		t.Fatalf("someone else's report shows as the session's quality: %v", quality)
	}

	send(t, controller, statsReport(id, map[string]any{"path": "direct", "rttMs": 4}))
	settle(t, controller)
	_, page = c.get(owner, "/")
	if quality := currentSessionQuality(t, page); quality["path"] != "直连" || quality["rtt"] != "4 ms" {
		t.Fatalf("the controller's own report shows %v", quality)
	}
}

func TestQualityReportsOfASessionNoLongerAllowedEndIt(t *testing.T) {
	c := newConsoleTest(t)
	c.signaling.mu.Lock()
	c.signaling.shareCodes = c.store
	c.signaling.mu.Unlock()
	host, controller := connectTestDevices(t, c.server.URL)
	expectShareCodeState(t, host)
	id := startSession(t, host, controller)
	// The controller signs in to another account behind the Go service's back: it no longer sees the
	// host, so the session must not stand (DKS-520).
	c.signaling.mu.Lock()
	c.signaling.devices[deviceID{role: roleController, installationID: "controller-1"}].accountID = "another-account"
	c.signaling.mu.Unlock()
	send(t, controller, statsReport(id, map[string]any{"path": "relay", "rttMs": 5}))
	ended := receiveType[sessionEnded](t, host, typeSessionEnded)
	if ended.SessionID != id {
		t.Fatalf("host was told %+v", ended)
	}
	c.signaling.mu.Lock()
	defer c.signaling.mu.Unlock()
	for _, recent := range c.signaling.recentSessions {
		if recent.Quality != nil {
			t.Errorf("a report for a session that may not stand was kept: %+v", recent.Quality)
		}
	}
}

func TestOutOfRangeQualityValuesAreDropped(t *testing.T) {
	var logs bytes.Buffer
	previousOutput := log.Writer()
	log.SetOutput(&logs)
	t.Cleanup(func() { log.SetOutput(previousOutput) })

	c := newConsoleTest(t)
	owner := c.signInAdmin()
	host, controller := connectTestDevices(t, c.server.URL)
	id := startSession(t, host, controller)
	send(t, controller, statsReport(id, map[string]any{
		"path": "satellite", "localCandidateType": "relay", "rttMs": -1, "bitrateKbps": 1e12, "fps": 100000,
		"packetLossPercent": 101, "width": 0, "height": 100000, "inputEchoMs": "fast",
	}))
	settle(t, controller)
	_, page := c.get(owner, "/")
	// Nothing is left of the report, so the session still has none (DKS-528).
	if got := currentSessionQuality(t, page); got != nil {
		t.Errorf("a report whose values were all dropped shows as %v", got)
	}

	// The values in range of the next report are kept, those out of range dropped.
	c.clock.advance(minSessionStatsInterval)
	send(t, controller, statsReport(id, map[string]any{
		"path": "direct", "localCandidateType": "host", "rttMs": 0, "bitrateKbps": 0, "fps": 1000,
		"packetLossPercent": 100, "width": 16384, "height": -1080,
	}))
	settle(t, controller)
	_, page = c.get(owner, "/")
	want := map[string]string{"path": "直连", "rtt": "0 ms", "bitrate": "0 Mb/s", "fps": "1000 fps", "loss": "100.0%", "resolution": "—"}
	if got := currentSessionQuality(t, page); !mapsEqual(got, want) {
		t.Errorf("values in range show as %v; want %v", got, want)
	}
	log.SetOutput(previousOutput)
	if !strings.Contains(logs.String(), "dropped 9 session quality values from controller controller-1") {
		t.Errorf("the dropped values were not logged:\n%s", logs.String())
	}
}

func TestQualityReportsMoreOftenThanEveryTwoSecondsAreDropped(t *testing.T) {
	c := newConsoleTest(t)
	owner := c.signInAdmin()
	host, controller := connectTestDevices(t, c.server.URL)
	id := startSession(t, host, controller)
	send(t, controller, statsReport(id, map[string]any{"rttMs": 10}))
	settle(t, controller)
	c.clock.advance(minSessionStatsInterval - time.Millisecond)
	send(t, controller, statsReport(id, map[string]any{"rttMs": 99}))
	settle(t, controller)
	_, page := c.get(owner, "/")
	if rtt := currentSessionQuality(t, page)["rtt"]; rtt != "10 ms" {
		t.Fatalf("a report within 2 seconds replaced the last: %s", rtt)
	}

	c.clock.advance(time.Millisecond)
	send(t, controller, statsReport(id, map[string]any{"rttMs": 30}))
	settle(t, controller)
	_, page = c.get(owner, "/")
	if rtt := currentSessionQuality(t, page)["rtt"]; rtt != "30 ms" {
		t.Fatalf("a report 2 seconds later shows %s", rtt)
	}
}

func TestQualityNotReportedForThirtySecondsShowsNoData(t *testing.T) {
	c := newConsoleTest(t)
	owner := c.signInAdmin()
	host, controller := connectTestDevices(t, c.server.URL)
	id := startSession(t, host, controller)
	send(t, controller, statsReport(id, map[string]any{"path": "relay", "rttMs": 18}))
	settle(t, controller)

	c.clock.advance(sessionQualityFreshFor)
	_, page := c.get(owner, "/")
	if rtt := currentSessionQuality(t, page)["rtt"]; rtt != "18 ms" {
		t.Fatalf("a report 30 seconds old shows %q", rtt)
	}
	// The page turns the row to 无数据 itself when the report gets too old before the next reload.
	if !regexp.MustCompile(`<tr data-quality-stale-in="0">`).MatchString(consoleSection(t, page, "sessions")) {
		t.Errorf("the row does not say when its report gets too old: %s", consoleSection(t, page, "sessions"))
	}
	c.clock.advance(time.Second)
	_, page = c.get(owner, "/")
	if quality := currentSessionQuality(t, page); quality != nil {
		t.Fatalf("a report 31 seconds old shows %v", quality)
	}
	// Nothing tells how the session goes now, so neither does the overview.
	if detail := overviewCards(t, page)["sessions"].detail; detail != "走中继 —" {
		t.Errorf("relayed sessions with an old report = %q", detail)
	}
}

func TestEndedSessionsKeepTheirLastQualityAndAverageLatency(t *testing.T) {
	c := newConsoleTest(t)
	owner := c.signInAdmin()
	host, controller := connectTestDevices(t, c.server.URL)
	id := startSession(t, host, controller)
	for i, rtt := range []float64{10, 20, 36} {
		if i > 0 {
			c.clock.advance(10 * time.Second)
		}
		fields := map[string]any{"path": "direct", "rttMs": rtt, "bitrateKbps": 12000, "fps": 60, "packetLossPercent": 0,
			"width": 1920, "height": 1080}
		if i == 1 {
			delete(fields, "rttMs") // a report without a latency does not count toward the average
		}
		send(t, controller, statsReport(id, fields))
		settle(t, controller)
	}
	send(t, controller, sessionEnded{envelope: envelope{Type: typeSessionEnded}, SessionID: id, Reason: reasonPeerEnded})
	receive[sessionEnded](t, host)
	// The next session ends without any report.
	id = startSession(t, host, controller)
	send(t, controller, sessionEnded{envelope: envelope{Type: typeSessionEnded}, SessionID: id, Reason: reasonPeerEnded})
	receive[sessionEnded](t, host)

	// However long ago, the last report stays.
	c.clock.advance(time.Hour)
	_, page := c.get(owner, "/")
	recent := consoleSection(t, page, "recent-sessions")
	for _, column := range []string{"最后统计", "平均延迟"} {
		if !strings.Contains(recent, `<th scope="col">`+column+`</th>`) {
			t.Errorf("recent sessions have no %s column", column)
		}
	}
	rows := regexp.MustCompile(`<td data-column="last-quality">([^<]*)</td>\s*<td data-column="average-rtt">([^<]*)</td>`).
		FindAllStringSubmatch(recent, -1)
	if len(rows) != 2 {
		t.Fatalf("recent sessions show %d quality cells: %s", len(rows), recent)
	}
	if rows[0][1] != "—" || rows[0][2] != "—" {
		t.Errorf("a session without reports shows %q, %q", rows[0][1], rows[0][2])
	}
	if want := "直连 · 36 ms · 12 Mb/s · 60 fps · 丢包 0.0% · 1920 × 1080"; rows[1][1] != want {
		t.Errorf("last quality = %q; want %q", rows[1][1], want)
	}
	if rows[1][2] != "23 ms" {
		t.Errorf("average latency = %q; want 23 ms", rows[1][2])
	}
}

func TestOverviewCountsTheRelayedSessions(t *testing.T) {
	c := newConsoleTest(t)
	owner := c.signInAdmin()
	_, page := c.get(owner, "/")
	if detail := overviewCards(t, page)["sessions"].detail; detail != "走中继 0" {
		t.Errorf("relayed sessions without sessions = %q", detail)
	}

	host, controller := connectTestDevices(t, c.server.URL)
	second := dialPeer(t, c.server)
	registerPeer(t, second, typeRegisterHost, "host-2", "iMac")
	receive[deviceList](t, controller)
	otherController := dialPeer(t, c.server)
	registerPeer(t, otherController, typeRegisterController, "controller-2", "Studio")
	receive[deviceList](t, otherController)
	receive[deviceList](t, controller)
	relayed := startSession(t, host, controller)
	send(t, otherController, sessionRequest{envelope: envelope{Type: typeSessionRequest}, HostInstallationID: "host-2"})
	direct := receiveType[sessionStarted](t, otherController, typeSessionStarted).SessionID
	// Without a report, how the sessions go is unknown.
	_, page = c.get(owner, "/")
	if detail := overviewCards(t, page)["sessions"].detail; detail != "走中继 —" {
		t.Errorf("relayed sessions without reports = %q", detail)
	}

	send(t, controller, statsReport(relayed, map[string]any{"path": "relay"}))
	settle(t, controller)
	send(t, otherController, statsReport(direct, map[string]any{"path": "direct"}))
	settle(t, otherController)
	_, page = c.get(owner, "/")
	if card := overviewCards(t, page)["sessions"]; card.value != "2" || card.detail != "走中继 1" {
		t.Errorf("sessions card = %+v; want 2, 1 relayed", card)
	}
}

func TestEveryQualityReportUpdatesTheConsole(t *testing.T) {
	c := newConsoleTest(t)
	host, controller := connectTestDevices(t, c.server.URL)
	id := startSession(t, host, controller)
	before := c.signaling.adminSnapshot().Revision
	send(t, controller, statsReport(id, map[string]any{"rttMs": 12}))
	settle(t, controller)
	if c.signaling.adminSnapshot().Revision == before {
		t.Error("a quality report does not reload the console")
	}
}

func TestSessionStatsWithFieldsOfTheWrongTypeKeepTheConnection(t *testing.T) {
	message, err := decodeMessage([]byte(`{"type":"sessionStats","sessionId":"s","path":7,"rttMs":"18","width":2560.5,"fps":60}`))
	if err != nil {
		t.Fatal(err)
	}
	stats := message.(*sessionStats)
	if stats.SessionID != "s" || stats.Path != "" || stats.RTTMs != nil || stats.Width != nil || *stats.FPS != 60 {
		t.Fatalf("decoded %#v", stats)
	}
	if output, _ := json.Marshal(stats); !strings.Contains(string(output), `"fps":60`) {
		t.Fatalf("encoded %s", output)
	}
}

// sessionQualityOf is what the Go service keeps about the quality of a current session of controller-1.
func sessionQualityOf(t *testing.T, s *signaling, id string) *sessionQuality {
	t.Helper()
	s.mu.Lock()
	defer s.mu.Unlock()
	current := s.devices[deviceID{role: roleController, installationID: "controller-1"}].sessions[id]
	if current == nil {
		t.Fatalf("no current session %s", id)
	}
	if current.quality == nil {
		return nil
	}
	quality := *current.quality
	return &quality
}

func TestQualityReportsAreKeptWithoutTheirAuthorization(t *testing.T) {
	c := newConsoleTest(t)
	host, controller := connectTestDevices(t, c.server.URL)
	id := startSession(t, host, controller)
	send(t, controller, statsReport(id, map[string]any{"authorization": "secret", "path": "direct", "rttMs": 12}))
	settle(t, controller)
	quality := sessionQualityOf(t, c.signaling, id)
	if quality == nil || quality.last.RTTMs == nil || *quality.last.RTTMs != 12 {
		t.Fatalf("the report was not kept: %+v", quality)
	}
	if quality.last.envelope != (envelope{}) {
		t.Errorf("the current session keeps the report's envelope %+v", quality.last.envelope)
	}

	send(t, controller, sessionEnded{envelope: envelope{Type: typeSessionEnded}, SessionID: id, Reason: reasonPeerEnded})
	receive[sessionEnded](t, host)
	c.signaling.mu.Lock()
	defer c.signaling.mu.Unlock()
	recent := c.signaling.recentSessions
	if len(recent) != 1 || recent[0].Quality == nil {
		t.Fatalf("recent sessions = %+v", recent)
	}
	if recent[0].Quality.last.envelope != (envelope{}) {
		t.Errorf("recent sessions keep the report's envelope %+v", recent[0].Quality.last.envelope)
	}
}

func TestQualityReportsWithoutAnyValueAreIgnored(t *testing.T) {
	c := newConsoleTest(t)
	owner := c.signInAdmin()
	host, controller := connectTestDevices(t, c.server.URL)
	id := startSession(t, host, controller)
	good := map[string]any{"path": "direct", "rttMs": 20, "bitrateKbps": 12000, "fps": 60, "packetLossPercent": 0,
		"width": 1920, "height": 1080}
	send(t, controller, statsReport(id, good))
	settle(t, controller)
	want := map[string]string{
		"path": "直连", "rtt": "20 ms", "bitrate": "12 Mb/s", "fps": "60 fps", "loss": "0.0%", "resolution": "1920 × 1080",
	}

	// A report whose every value is dropped, and one without any value, change nothing: not the
	// report shown, not when it came, and the console does not reload.
	for _, fields := range []map[string]any{
		{"path": "satellite", "rttMs": -1, "fps": "fast", "width": 0},
		{},
	} {
		c.clock.advance(minSessionStatsInterval)
		before := c.signaling.adminSnapshot().Revision
		send(t, controller, statsReport(id, fields))
		settle(t, controller)
		if c.signaling.adminSnapshot().Revision != before {
			t.Errorf("the report %v reloads the console", fields)
		}
		_, page := c.get(owner, "/")
		if got := currentSessionQuality(t, page); !mapsEqual(got, want) {
			t.Errorf("after the report %v, session quality = %v; want %v", fields, got, want)
		}
	}
	if quality := sessionQualityOf(t, c.signaling, id); quality.rttReports != 1 {
		t.Errorf("latency reports = %d; want 1", quality.rttReports)
	}

	// The good report is still the one that dates the quality: 30 seconds after it, 无数据.
	c.clock.advance(sessionQualityFreshFor - 2*minSessionStatsInterval + time.Second)
	_, page := c.get(owner, "/")
	if quality := currentSessionQuality(t, page); quality != nil {
		t.Errorf("31 seconds after the last report with values, the session shows %v", quality)
	}

	// An ignored report does not hold back the next one either.
	send(t, controller, statsReport(id, map[string]any{}))
	settle(t, controller)
	send(t, controller, statsReport(id, map[string]any{"rttMs": 40}))
	settle(t, controller)
	_, page = c.get(owner, "/")
	if rtt := currentSessionQuality(t, page)["rtt"]; rtt != "40 ms" {
		t.Errorf("the report after an ignored one shows %q", rtt)
	}

	send(t, controller, sessionEnded{envelope: envelope{Type: typeSessionEnded}, SessionID: id, Reason: reasonPeerEnded})
	receive[sessionEnded](t, host)
	c.clock.advance(minSessionStatsInterval)
	_, page = c.get(owner, "/")
	last := regexp.MustCompile(`<td data-column="last-quality">([^<]*)</td>`).FindStringSubmatch(consoleSection(t, page, "recent-sessions"))
	if last == nil || last[1] != "— · 40 ms · — · — · 丢包 — · —" {
		t.Errorf("recent sessions show %v", last)
	}
}
