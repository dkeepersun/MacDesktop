package main

import (
	"fmt"
	"log"
	"os"
	"regexp"
	"strconv"
	"strings"
	"unicode"

	"github.com/coder/websocket"
)

// upgradeRequired closes a registration whose protocol version is below the Go service's minimum,
// and one without a device credential (signInRequiredReason, D-10): every App since DKS-257 stops on it.
const upgradeRequired websocket.StatusCode = 4006

const maxAppVersionBytes = 64

// maxOSVersionBytes bounds the OS version a registration reports; "Version 26.1 (Build 25B78)" is 26.
const maxOSVersionBytes = 64

// The minimum App version is shown to people as 「请升级到 x.y 或更高版本」.
var minimumAppVersionPattern = regexp.MustCompile(`^[0-9][0-9A-Za-z.+-]{0,31}$`)

type versionRequirement struct {
	protocol int    // 0 also accepts registrations that predate protocol versions
	app      string // the first App version that speaks protocol
}

func loadVersionRequirement() (versionRequirement, error) {
	var requirement versionRequirement
	if raw := os.Getenv("MAC_DESKTOP_MIN_PROTOCOL_VERSION"); raw != "" {
		value, err := strconv.Atoi(raw)
		if err != nil || value < 0 {
			return versionRequirement{}, fmt.Errorf("MAC_DESKTOP_MIN_PROTOCOL_VERSION must be a non-negative integer, got %q", raw)
		}
		requirement.protocol = value
	}
	if requirement.protocol == 0 {
		return requirement, nil
	}
	requirement.app = os.Getenv("MAC_DESKTOP_MIN_APP_VERSION")
	if !minimumAppVersionPattern.MatchString(requirement.app) {
		return versionRequirement{}, fmt.Errorf(
			"MAC_DESKTOP_MIN_APP_VERSION must name the first App version that speaks protocol %d, "+
				"such as 0.2 (digits, letters, '.', '+' or '-', at most 32 characters)", requirement.protocol)
	}
	return requirement, nil
}

func (requirement versionRequirement) rejects(message *registration) bool {
	// A negative version is malformed. Registration validation closes it with 1008.
	return message.ProtocolVersion >= 0 && message.ProtocolVersion < requirement.protocol
}

// closeReason is the prompt itself: Apps that predate DKS-257 show a close reason's text as is.
// Newer Apps read the version back from it. It fits the 123-byte WebSocket limit because the
// App version is at most 32 bytes.
func (requirement versionRequirement) closeReason() string {
	return "请升级到 " + requirement.app + " 或更高版本"
}

func validRegistrationVersion(message *registration) bool {
	return message.ProtocolVersion >= 0 && len(message.AppVersion) <= maxAppVersionBytes &&
		!strings.ContainsFunc(message.AppVersion, unicode.IsControl)
}

// shownOSVersion is the OS version of a registration as the admin console may show it. It is only a
// hint, so one that is too long or holds control or formatting characters (such as a bidi override)
// is dropped rather than closing the connection.
func shownOSVersion(message *registration) string {
	version := message.OSVersion
	if len(version) > maxOSVersionBytes || strings.ContainsFunc(version, func(r rune) bool {
		return unicode.IsControl(r) || unicode.Is(unicode.Cf, r)
	}) {
		log.Printf("dropped the OS version of %s %s: it cannot be shown", registrationRole(message.Type), message.InstallationID)
		return ""
	}
	return version
}
