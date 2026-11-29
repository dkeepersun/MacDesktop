package main

import (
	"encoding/json"
	"fmt"
	"os"
	"regexp"
	"strconv"
	"strings"
	"unicode"

	"github.com/coder/websocket"
)

// upgradeRequired closes a registration whose protocol version is below the Go service's minimum.
// The close reason is a JSON object with minimumProtocolVersion and minimumAppVersion.
const upgradeRequired websocket.StatusCode = 4006

const maxAppVersionBytes = 64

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

// closeReason fits the 123-byte WebSocket limit because the App version is at most 32 bytes.
func (requirement versionRequirement) closeReason() string {
	reason, _ := json.Marshal(struct {
		MinimumProtocolVersion int    `json:"minimumProtocolVersion"`
		MinimumAppVersion      string `json:"minimumAppVersion"`
	}{requirement.protocol, requirement.app})
	return string(reason)
}

func validRegistrationVersion(message *registration) bool {
	return message.ProtocolVersion >= 0 && len(message.AppVersion) <= maxAppVersionBytes &&
		!strings.ContainsFunc(message.AppVersion, unicode.IsControl)
}
