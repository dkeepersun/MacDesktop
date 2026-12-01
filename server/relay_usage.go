package main

import (
	"regexp"
	"strconv"
	"strings"
	"time"
)

// 中继流量 (DKS-514) comes from coturn's usage lines. With `verbose` coturn writes a pair of them for
// each allocation every 4096 packets and once more when the allocation closes
// (turn_report_session_usage in coturn 4.19.2):
//
//	2026-12-01T13:24:24.306+0000 INFO usage: realm=<r>, username=<u>, rp=1, rb=2, sp=3, sb=4 (session 000000000000000001)
//	2026-12-01T13:24:24.306+0000 INFO peer usage: realm=<r>, username=<u>, rp=1, rb=2, sp=3, sb=4 (session 000000000000000001)
//
// The first counts what the TURN client and coturn exchange, the second what the relay port and the
// peer exchange. Each line holds what was counted since the allocation's last line, because coturn
// clears its counters after writing them, so adding up the lines gives the total.

// relayUsageLinePattern matches a whole usage line and nothing else: the level comes right after the
// timestamp (and the source position with log-file-line), so a username a client chose, which other
// lines quote, cannot pass for one. The username is greedy: the fixed tail after it decides where it ends.
var relayUsageLinePattern = regexp.MustCompile(
	`^(\S+) (?:\S+\(\d+\) )?INFO (peer )?usage: realm=<[^>]*>, username=<(.*)>, ` +
		`rp=(\d+), rb=(\d+), sp=(\d+), sb=(\d+) \(session (\d+)\)$`)

// relayUsageMarker is in every usage line; a line without it is another of coturn's lines.
const relayUsageMarker = "usage: realm=<"

// coturnTimeLayout is coturn's default log timestamp, "%FT%T.%f%z".
const coturnTimeLayout = "2006-01-02T15:04:05.000-0700"

// relayUsage is one usage line: the bytes one allocation relayed since its last line.
type relayUsage struct {
	at       time.Time
	peer     bool // the relay port's side, between coturn and the peer
	username string
	bytes    uint64 // received and sent
}

// parseRelayUsage reads a usage line. usage is false for coturn's other lines; malformed is set for a
// line that looks like a usage line but is not one, such as one cut short.
func parseRelayUsage(line string, now time.Time) (usage relayUsage, ok bool, malformed bool) {
	if !strings.Contains(line, relayUsageMarker) {
		return relayUsage{}, false, false
	}
	match := relayUsageLinePattern.FindStringSubmatch(line)
	if match == nil {
		return relayUsage{}, false, true
	}
	received, err1 := strconv.ParseUint(match[5], 10, 64)
	sent, err2 := strconv.ParseUint(match[7], 10, 64)
	if err1 != nil || err2 != nil || received > maxRelayLineBytes || sent > maxRelayLineBytes {
		return relayUsage{}, false, true
	}
	at, err := time.Parse(coturnTimeLayout, match[1])
	if err != nil {
		// A changed timestamp format still counts, on the day the line was read.
		at = now
	}
	return relayUsage{at: at.UTC(), peer: match[2] != "", username: match[3], bytes: received + sent}, true, false
}

// maxRelayLineBytes bounds one number of one line. coturn writes a line every 4096 packets, so its
// numbers stay far below this; a larger one is a damaged line, which must not swamp the month's total.
const maxRelayLineBytes = 1 << 40

// turnCredentialLifetime is how long after a session starts its TURN credentials expire (turn.go).
const turnCredentialLifetime = 12 * time.Hour

// parseTURNUsername reads the username turnConfig.iceServers issues: the expiry in Unix seconds, a
// colon and the device's installation ID.
func parseTURNUsername(username string) (expires int64, installationID string, ok bool) {
	expiresText, installationID, found := strings.Cut(username, ":")
	if !found || installationID == "" || len(expiresText) == 0 || len(expiresText) > 12 {
		return 0, "", false
	}
	expires, err := strconv.ParseInt(expiresText, 10, 64)
	if err != nil || expires <= 0 {
		return 0, "", false
	}
	return expires, installationID, true
}
