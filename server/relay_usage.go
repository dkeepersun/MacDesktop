package main

import (
	"maps"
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
//
// coturn takes a session's username from the client's request before it checks the credential, and
// writes usage lines for sessions that never passed the check too. So a usage line's username names a
// device only when coturn wrote, for the same session number, that an ALLOCATE with that username
// succeeded:
//
//	2026-12-01T13:24:24.306+0000 INFO realm <r> user <u>: incoming packet ALLOCATE processed, success (session 000000000000000001)
//
// Session numbers start again when coturn restarts ("Coturn Version …") and a session is over with
// its "closed (2nd stage)" line, which coturn writes after the session's last usage line. Session
// numbers are predictable, so a number is not kept past what proves it is still the same session
// (DKS-583): one whose credentials expired is forgotten at every poll, and all of them are when lines
// may have gone unread (forgetAllocations), a "Coturn Version" line among them.

// Every pattern matches a whole line: the level comes right after the timestamp (and the source position
// with log-file-line), so a username a client chose, which other lines quote, cannot pass for one of
// these lines. A username is greedy: the fixed tail after it, which coturn writes, decides where it ends.
const coturnLinePrefix = `^(\S+) (?:\S+\(\d+\) )?INFO `

var (
	relayUsageLinePattern = regexp.MustCompile(coturnLinePrefix + `(peer )?usage: realm=<[^>]*>, username=<(.*)>, ` +
		`rp=(\d+), rb=(\d+), sp=(\d+), sb=(\d+) \(session (\d+)\)$`)
	coturnAllocatedPattern = regexp.MustCompile(coturnLinePrefix + `(?:origin <[^>]*> )?realm <[^>]*> user <(.*)>: ` +
		`incoming packet ALLOCATE processed, success \(session (\d+)\)$`)
	coturnClosedPattern  = regexp.MustCompile(coturnLinePrefix + `closed \(2nd stage\), user <.*\(session (\d+)\)$`)
	coturnStartedPattern = regexp.MustCompile(coturnLinePrefix + `Coturn Version `)
)

// relayUsageMarker is in every usage line; a line without it is no usage line.
const relayUsageMarker = "usage: realm=<"

// coturnTimeLayout is coturn's default log timestamp, "%FT%T.%f%z".
const coturnTimeLayout = "2006-01-02T15:04:05.000-0700"

// relayUsage is one usage line: the bytes one allocation relayed since its last line.
type relayUsage struct {
	at       time.Time
	peer     bool // the relay port's side, between coturn and the peer
	username string
	session  string // coturn's session number
	bytes    uint64 // received and sent
	// authenticated is set when coturn wrote that the session's ALLOCATE with this username succeeded.
	authenticated bool
}

type coturnLineKind int

const (
	coturnOtherLine coturnLineKind = iota
	coturnUsageLine
	coturnAllocatedLine
	coturnClosedLine
	coturnStartedLine
)

// coturnLine is one of coturn's lines that 中继流量 reads.
type coturnLine struct {
	kind     coturnLineKind
	usage    relayUsage // coturnUsageLine
	session  string     // coturnAllocatedLine, coturnClosedLine
	username string     // coturnAllocatedLine
}

// parseCoturnLine reads one of coturn's lines. malformed is set for a line that looks like a usage line
// but is not one, such as one cut short.
func parseCoturnLine(line string, now time.Time) (parsed coturnLine, malformed bool) {
	switch {
	case strings.Contains(line, relayUsageMarker):
		usage, ok, malformed := parseRelayUsage(line, now)
		if !ok {
			return coturnLine{}, malformed
		}
		return coturnLine{kind: coturnUsageLine, usage: usage}, false
	case strings.Contains(line, "incoming packet ALLOCATE processed, success"):
		if match := coturnAllocatedPattern.FindStringSubmatch(line); match != nil {
			return coturnLine{kind: coturnAllocatedLine, username: match[2], session: match[3]}, false
		}
	case strings.Contains(line, "closed (2nd stage)"):
		if match := coturnClosedPattern.FindStringSubmatch(line); match != nil {
			return coturnLine{kind: coturnClosedLine, session: match[2]}, false
		}
	case coturnStartedPattern.MatchString(line):
		return coturnLine{kind: coturnStartedLine}, false
	}
	return coturnLine{}, false
}

// parseRelayUsage reads a usage line. ok is false for coturn's other lines; malformed is set for a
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
	return relayUsage{at: at.UTC(), peer: match[2] != "", username: match[3], session: match[8], bytes: received + sent},
		true, false
}

// maxRelayLineBytes bounds one number of one line. coturn writes a line every 4096 packets, so its
// numbers stay far below this; a larger one is a damaged line, which must not swamp the month's total.
const maxRelayLineBytes = 1 << 40

// parseTURNUsername reads the username turnConfig.iceServers issues: the expiry in Unix seconds, a
// colon and the device's installation ID.
func parseTURNUsername(username string) (expires int64, installationID string, ok bool) {
	expiresText, installationID, found := strings.Cut(username, ":")
	// Unix seconds take 10 digits until the year 2286; 12 leaves room without parsing anything longer.
	if !found || installationID == "" || len(expiresText) == 0 || len(expiresText) > 12 {
		return 0, "", false
	}
	expires, err := strconv.ParseInt(expiresText, 10, 64)
	if err != nil || expires <= 0 {
		return 0, "", false
	}
	return expires, installationID, true
}

// relayAllocation is a coturn session whose ALLOCATE succeeded with a username the Go service issued.
type relayAllocation struct {
	InstallationID string `json:"installationId"`
	Expires        int64  `json:"expires"`
}

func (a relayAllocation) username() string {
	return strconv.FormatInt(a.Expires, 10) + ":" + a.InstallationID
}

const (
	// maxRelayAllocations bounds the sessions remembered. Only clients with valid credentials add one.
	maxRelayAllocations = 4096
	// relayAllocationGrace is how long after its credentials expire a session is still remembered:
	// coturn refuses to refresh it with them, so its allocation ends within its lifetime.
	relayAllocationGrace = time.Hour
)

// expired reports whether the allocation's credentials expired more than relayAllocationGrace ago.
func (a relayAllocation) expired(now time.Time) bool {
	return time.Unix(a.Expires, 0).Add(relayAllocationGrace).Before(now)
}

// forgetExpiredAllocations forgets the sessions whose credentials expired more than relayAllocationGrace
// ago: coturn has ended them, so their numbers may be other sessions' now.
func forgetExpiredAllocations(allocations map[string]relayAllocation, now time.Time) {
	maps.DeleteFunc(allocations, func(_ string, allocation relayAllocation) bool { return allocation.expired(now) })
}

// forgetAllocations forgets every session, when lines of coturn's log went unread: the file was
// replaced or emptied by someone else, or skipped in part. coturn may have restarted in them and
// numbered its sessions from the start again. A session that signed in before is 未归属 from then on.
func forgetAllocations(allocations map[string]relayAllocation) {
	clear(allocations)
}

// authenticateUsage reads lines in order, keeps allocations up to date, and returns the usage lines,
// each marked authenticated when its session's ALLOCATE succeeded with its username. It first forgets
// the sessions whose credentials expired, so it does at every poll.
func authenticateUsage(lines []coturnLine, allocations map[string]relayAllocation, now time.Time) []relayUsage {
	forgetExpiredAllocations(allocations, now)
	var usages []relayUsage
	for _, line := range lines {
		switch line.kind {
		case coturnStartedLine:
			clear(allocations)
		case coturnAllocatedLine:
			if expires, installationID, ok := parseTURNUsername(line.username); ok {
				rememberAllocation(allocations, line.session, relayAllocation{InstallationID: installationID, Expires: expires}, now)
			}
		case coturnClosedLine:
			delete(allocations, line.session)
		case coturnUsageLine:
			usage := line.usage
			allocation, ok := allocations[usage.session]
			usage.authenticated = ok && allocation.username() == usage.username
			usages = append(usages, usage)
		}
	}
	return usages
}

// rememberAllocation adds a session. When full, it first forgets the sessions whose credentials
// expired, and when still full the one whose credentials expire first.
func rememberAllocation(allocations map[string]relayAllocation, session string, allocation relayAllocation, now time.Time) {
	if _, known := allocations[session]; !known && len(allocations) >= maxRelayAllocations {
		forgetExpiredAllocations(allocations, now)
	}
	if _, known := allocations[session]; !known && len(allocations) >= maxRelayAllocations {
		oldest, oldestExpires := "", int64(0)
		for key, kept := range allocations {
			if oldest == "" || kept.Expires < oldestExpires {
				oldest, oldestExpires = key, kept.Expires
			}
		}
		delete(allocations, oldest)
	}
	allocations[session] = allocation
}
