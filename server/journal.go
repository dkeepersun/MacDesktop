package main

import (
	"io"
	"log"
	"net/netip"
	"regexp"
	"strings"
)

// The Go service logs to stderr, which systemd keeps in the journal on EC2 (deploy/mac-desktop.service)
// and launchd in the LaunchAgent's log file on a Mac. Those lines never name a visitor's IP address or
// port (DKS-647). The service's own log calls do not pass one (journal_test.go checks every call), and
// main sends the standard logger through redactAddresses for what they cannot control: the standard
// library's errors (a failed TLS handshake, a panic in a handler, HTTP/2 errors, all from the
// http.Server's ErrorLog) and a network error printed with %v, which names both ends of the connection.
// The admin console's event log keeps recording where a device connects from; it is not written here.

// addressPlaceholder stands where an address was.
const addressPlaceholder = "<address>"

// maxAddressText is longer than any address as the log prints it: a bracketed IPv6 address with a zone
// and a port, with the colons and dots around it.
const maxAddressText = 96

// addressCandidates finds what may be an address: a bracketed IPv6 address with an optional port, an
// IPv4 address with an optional port, or a run of hex digits, colons and dots holding a colon, which
// may be an IPv6 address. Each is checked with netip, so times such as 12:34:56 stay.
var addressCandidates = regexp.MustCompile(
	`\[[0-9A-Fa-f:.]+(?:%[0-9A-Za-z_.-]+)?\](?::[0-9]+)?` +
		`|\b[0-9]{1,3}(?:\.[0-9]{1,3}){3}(?::[0-9]+)?\b` +
		`|[0-9A-Fa-f:]*:[0-9A-Fa-f:.]*`)

var ipv4Candidates = regexp.MustCompile(`\b[0-9]{1,3}(?:\.[0-9]{1,3}){3}(?::[0-9]+)?\b`)

// addressRedactor writes each log line with its addresses replaced. The log package writes a line with
// one Write, so an address is never split across two.
type addressRedactor struct {
	next io.Writer
}

func (r addressRedactor) Write(line []byte) (int, error) {
	if _, err := r.next.Write(redactAddresses(line)); err != nil {
		return 0, err
	}
	return len(line), nil
}

// logToJournal sends the standard logger, which the http.Server's ErrorLog is too, to w without addresses.
func logToJournal(w io.Writer) {
	log.SetOutput(addressRedactor{next: w})
}

// logListeningAddress logs where the Go service listens. That address is its own, not a visitor's, and
// scripts/install-macos-server.sh and the restart tests read its port back, so it is not redacted.
func logListeningAddress(format string, args ...any) {
	output := log.Writer()
	if redactor, ok := output.(addressRedactor); ok {
		output = redactor.next
	}
	log.New(output, log.Prefix(), log.Flags()).Printf(format, args...)
}

func redactAddresses(line []byte) []byte {
	return addressCandidates.ReplaceAllFunc(line, func(candidate []byte) []byte {
		return []byte(redactCandidate(string(candidate)))
	})
}

// redactCandidate replaces candidate, or the address within it once colons and dots around it are left
// out, unless it is the unspecified address (0.0.0.0 or ::), which only a listener has.
func redactCandidate(candidate string) string {
	// Only a short run can be one address; a longer one, perhaps a client's message type, is only searched
	// for IPv4 addresses, so a megabyte of colons costs no more than reading it.
	leading, trailing := -1, -1
	if len(candidate) <= maxAddressText {
		leading = len(candidate) - len(strings.TrimLeft(candidate, ":."))
		trailing = len(candidate) - len(strings.TrimRight(candidate, ":."))
	}
	for start := 0; start <= leading; start++ {
		for end := len(candidate); end > start && end >= len(candidate)-trailing; end-- {
			address, ok := parseAddress(candidate[start:end])
			if !ok {
				continue
			}
			if address.IsUnspecified() {
				return candidate
			}
			return candidate[:start] + addressPlaceholder + candidate[end:]
		}
	}
	// A run such as dead:198.51.100.2:5 is no address as a whole but may hold an IPv4 address.
	return ipv4Candidates.ReplaceAllStringFunc(candidate, func(ipv4 string) string {
		if address, ok := parseAddress(ipv4); ok && !address.IsUnspecified() {
			return addressPlaceholder
		}
		return ipv4
	})
}

// parseAddress reads an IP address with or without a port, an IPv6 one with a port in brackets.
func parseAddress(text string) (netip.Addr, bool) {
	if addressPort, err := netip.ParseAddrPort(text); err == nil {
		return addressPort.Addr(), true
	}
	text = strings.TrimSuffix(strings.TrimPrefix(text, "["), "]")
	address, err := netip.ParseAddr(text)
	return address, err == nil
}
