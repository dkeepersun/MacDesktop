package main

import (
	"bytes"
	"encoding/json"
	"fmt"
	"regexp"
	"slices"
)

type messageType string

const (
	typeRegisterHost           messageType = "registerHost"
	typeRegisterController     messageType = "registerController"
	typeRegisterControllerTest messageType = "registerControllerTest"
	typeDeviceList             messageType = "deviceList"
	typeSessionRequest         messageType = "sessionRequest"
	typeSessionStarted         messageType = "sessionStarted"
	typeInputChannelReady      messageType = "inputChannelReady"
	typeInputChannelProbe      messageType = "inputChannelProbe"
	typeSessionRejected        messageType = "sessionRejected"
	typeOffer                  messageType = "offer"
	typeAnswer                 messageType = "answer"
	typeICECandidate           messageType = "iceCandidate"
	typeSessionEnded           messageType = "sessionEnded"
	typeHostState              messageType = "hostState"
	// Share codes (DKS-488): a host asks for a new code, gets it back, and learns after registering
	// which code is current.
	typeCreateShareCode messageType = "createShareCode"
	typeDeleteShareCode messageType = "deleteShareCode"
	typeShareCode       messageType = "shareCode"
	typeShareCodeState  messageType = "shareCodeState"
	// A signed-in controller adds a host of another account with its share code, and can give it up
	// again; the Go service answers, and tells it when the grant is revoked (DKS-508).
	typeUseShareCode      messageType = "useShareCode"
	typeRemoveSharedHost  messageType = "removeSharedHost"
	typeShareCodeAccepted messageType = "shareCodeAccepted"
	typeShareCodeRejected messageType = "shareCodeRejected"
	typeShareCodeRevoked  messageType = "shareCodeRevoked"
	// A controller reports how its session goes every 10 seconds, for the admin console (DKS-512).
	typeSessionStats messageType = "sessionStats"
)

type disconnectReason string

const (
	reasonPeerEnded                  disconnectReason = "peerEnded"
	reasonHostDisconnected           disconnectReason = "hostDisconnected"
	reasonHostEndedSession           disconnectReason = "hostEndedSession"
	reasonControllerDisconnected     disconnectReason = "controllerDisconnected"
	reasonNetworkInterrupted         disconnectReason = "networkInterrupted"
	reasonNetworkPathChanged         disconnectReason = "networkPathChanged"
	reasonSharedDisplayChanged       disconnectReason = "sharedDisplayChanged"
	reasonHostBusy                   disconnectReason = "hostBusy"
	reasonHostScreenRecordingMissing disconnectReason = "hostScreenRecordingMissing"
	reasonHostAccessibilityMissing   disconnectReason = "hostAccessibilityMissing"
	reasonHostPermissionsMissing     disconnectReason = "hostPermissionsMissing"
	// Direct and relayed paths both failed before the input channel opened (DKS-273):
	// no TURN server was issued, or one was and still no relayed path worked.
	reasonRelayNotConfigured disconnectReason = "relayNotConfigured"
	reasonRelayUnreachable   disconnectReason = "relayUnreachable"
)

// serviceProtocolVersion goes out in every session start. Apps send the relay reasons (DKS-273)
// only to a Go service that announces relayReasonsProtocolVersion or later, and Go turns them back
// into networkInterrupted for devices that registered with an older protocol.
const (
	serviceProtocolVersion      = 2
	relayReasonsProtocolVersion = 2
)

// interrupted reports the reasons Go treats as a network interruption: a provisional end that
// a later explicit reason can replace. The relay reasons only say why the network failed.
func (reason disconnectReason) interrupted() bool {
	switch reason {
	case reasonNetworkInterrupted, reasonRelayNotConfigured, reasonRelayUnreachable:
		return true
	default:
		return false
	}
}

func (reason *disconnectReason) UnmarshalJSON(data []byte) error {
	var value string
	if err := json.Unmarshal(data, &value); err != nil {
		return err
	}
	switch candidate := disconnectReason(value); candidate {
	case reasonPeerEnded, reasonHostDisconnected, reasonHostEndedSession, reasonControllerDisconnected,
		reasonNetworkInterrupted, reasonNetworkPathChanged, reasonSharedDisplayChanged, reasonHostBusy,
		reasonHostPermissionsMissing, reasonHostScreenRecordingMissing, reasonHostAccessibilityMissing,
		reasonRelayNotConfigured, reasonRelayUnreachable:
		*reason = candidate
		return nil
	default:
		return fmt.Errorf("unknown disconnect reason %q", value)
	}
}

type deviceRole string

const (
	roleHost       deviceRole = "host"
	roleController deviceRole = "controller"
)

type envelope struct {
	Type          messageType `json:"type"`
	Authorization *string     `json:"authorization,omitempty"`
}

type registration struct {
	envelope
	Name           string `json:"name"`
	InstallationID string `json:"installationId"`
	// Issued by an account sign-in (POST /api/accounts/login). Registrations need it since D-10;
	// the accessKey that older Apps send next to it is ignored.
	DeviceCredential string `json:"deviceCredential,omitempty"`
	// A host that offers share codes says so, and is then told about its code after registering.
	SupportsShareCodes bool           `json:"supportsShareCodes,omitempty"`
	SessionResume      *sessionResume `json:"sessionResume,omitempty"`
	// Registrations without a version predate DKS-257 and count as protocol 0.
	ProtocolVersion int    `json:"protocolVersion,omitempty"`
	AppVersion      string `json:"appVersion,omitempty"`
	// The macOS version, as ProcessInfo.operatingSystemVersionString words it (DKS-511). Apps before
	// it send none; the admin console then shows —.
	OSVersion string `json:"osVersion,omitempty"`
}

// An empty object opts in. A report identifies an open or recently ended session.
type sessionResume struct {
	SessionID          string            `json:"sessionId,omitempty"`
	PeerInstallationID string            `json:"peerInstallationId,omitempty"`
	ElapsedSeconds     *int64            `json:"elapsedSeconds,omitempty"`
	EndReason          *disconnectReason `json:"endReason,omitempty"`
}

type device struct {
	Role           deviceRole `json:"role"`
	Name           string     `json:"name"`
	InstallationID string     `json:"installationId"`
	Online         bool       `json:"online"`
	// Only for an online host that reports its state (DKS-276); apps that predate it ignore both fields.
	Status  []string   `json:"status,omitempty"`
	InUseBy *deviceRef `json:"inUseBy,omitempty"`
	// A host of another account that a share code grants this controller (DKS-508).
	Shared bool `json:"shared,omitempty"`
}

// deviceRef names the controller in a session with a host.
type deviceRef struct {
	Name           string `json:"name"`
	InstallationID string `json:"installationId"`
}

// hostState is what a host reports about itself when it registers and when that changes (DKS-276):
// status codes such as "screenLocked". Codes this Go service does not know pass through to the
// controllers, which ignore the ones they do not know.
type hostState struct {
	envelope
	Status []string `json:"status"`
}

const maxHostStatusCodes = 16

// Go reads two codes itself: only inSession makes a host entry name its controller, and screenLocked drops its
// screen thumbnail (DKS-515).
const (
	hostStatusInSession    = "inSession"
	hostStatusScreenLocked = "screenLocked"
)

var hostStatusCodePattern = regexp.MustCompile(`^[A-Za-z][A-Za-z0-9]{0,63}$`)

// normalizedStatus keeps the first codes that are short identifiers, without duplicates. The state is
// only a hint, so a newer host's codes this service cannot pass on are dropped instead of closing it.
func (state *hostState) normalizedStatus() (codes []string, dropped int) {
	for _, code := range state.Status {
		switch {
		case !hostStatusCodePattern.MatchString(code) || len(codes) == maxHostStatusCodes:
			dropped++
		case !slices.Contains(codes, code):
			codes = append(codes, code)
		}
	}
	return codes, dropped
}

// createShareCode asks the Go service to replace the sending host's share code (DKS-488).
type createShareCode struct {
	envelope
}

// deleteShareCode deletes the sending host's share code: the host sends it as it signs out.
type deleteShareCode struct {
	envelope
}

// shareCode answers createShareCode, to that host only: the Go service keeps only a digest.
type shareCode struct {
	envelope
	Code   string `json:"code"`
	CodeID string `json:"codeId"`
}

// shareCodeState tells a host, after it registers, which of its share codes is current, so it
// forgets a code it keeps that was replaced or stopped working, and that the Go service offers share
// codes at all. CodeID is omitted when it has none.
type shareCodeState struct {
	envelope
	CodeID string `json:"codeId,omitempty"`
	// Failed answers a createShareCode that did not work; CodeID is then the code that stays.
	Failed bool `json:"failed,omitempty"`
}

// useShareCode asks for the host of a share code, from a signed-in controller (DKS-508).
type useShareCode struct {
	envelope
	Code string `json:"code"`
}

// removeSharedHost gives up a shared host, from the controller that borrows it.
type removeSharedHost struct {
	envelope
	HostInstallationID string `json:"hostInstallationId"`
}

// shareCodeAccepted answers useShareCode with the host the code grants.
type shareCodeAccepted struct {
	envelope
	Code               string `json:"code"`
	HostInstallationID string `json:"hostInstallationId"`
}

// shareCodeRejected answers useShareCode with the prompt to show. Temporary marks a refusal the code
// itself is not the cause of (too many wrong codes, too many controllers on the host): the controller
// keeps the code then (DKS-520).
type shareCodeRejected struct {
	envelope
	Code      string `json:"code"`
	Reason    string `json:"reason"`
	Temporary bool   `json:"temporary,omitempty"`
}

// shareCodeRevoked tells a controller it lost a shared host, and why.
type shareCodeRevoked struct {
	envelope
	HostInstallationID string `json:"hostInstallationId"`
	Reason             string `json:"reason"`
}

type deviceList struct {
	envelope
	Devices []device `json:"devices"`
}

type sessionRequest struct {
	envelope
	HostInstallationID string `json:"hostInstallationId"`
	Reconnecting       bool   `json:"reconnecting,omitempty"`
}

type iceServer struct {
	URLs       []string `json:"urls"`
	Username   *string  `json:"username,omitempty"`
	Credential *string  `json:"credential,omitempty"`
}

type sessionStarted struct {
	envelope
	SessionID                string      `json:"sessionId"`
	ICEServers               []iceServer `json:"iceServers"`
	ControllerName           string      `json:"controllerName,omitempty"`
	ControllerInstallationID string      `json:"controllerInstallationId,omitempty"`
	Reconnecting             bool        `json:"reconnecting,omitempty"`
	ConfirmInputChannel      bool        `json:"confirmInputChannel,omitempty"`
	ProtocolVersion          int         `json:"protocolVersion,omitempty"`
}

type inputChannelReady struct {
	envelope
	SessionID string `json:"sessionId"`
	Open      *bool  `json:"open,omitempty"`
}

type inputChannelProbe struct {
	envelope
	SessionID string `json:"sessionId"`
}

type sessionRejected struct {
	envelope
	Reason disconnectReason `json:"reason"`
}

type sessionDescription struct {
	envelope
	SessionID string `json:"sessionId"`
	SDP       string `json:"sdp"`
}

type candidate struct {
	Candidate     string  `json:"candidate"`
	SDPMid        *string `json:"sdpMid,omitempty"`
	SDPMLineIndex *int    `json:"sdpMLineIndex,omitempty"`
}

func (c *candidate) UnmarshalJSON(data []byte) error {
	var fields struct {
		SDPMid        *string `json:"sdpMid"`
		SDPMLineIndex *int    `json:"sdpMLineIndex"`
	}
	if err := json.Unmarshal(data, &fields); err != nil {
		return err
	}
	var value string
	if err := unmarshalRequiredField(data, "candidate", &value); err != nil {
		return err
	}
	*c = candidate{Candidate: value, SDPMid: fields.SDPMid, SDPMLineIndex: fields.SDPMLineIndex}
	return nil
}

type iceCandidate struct {
	envelope
	SessionID string    `json:"sessionId"`
	Candidate candidate `json:"candidate"`
}

type sessionEnded struct {
	envelope
	SessionID string           `json:"sessionId"`
	Reason    disconnectReason `json:"reason"`
}

// sessionStats summarizes what the controller's statistics overlay shows about a session (DKS-512).
// Every field but the session is optional. LocalCandidateType and RemoteCandidateType come with a
// relayed path only: "host", "srflx", "prflx" or "relay".
type sessionStats struct {
	envelope
	SessionID           string   `json:"sessionId"`
	Path                string   `json:"path,omitempty"` // "direct" or "relay"
	LocalCandidateType  string   `json:"localCandidateType,omitempty"`
	RemoteCandidateType string   `json:"remoteCandidateType,omitempty"`
	RTTMs               *float64 `json:"rttMs,omitempty"`
	BitrateKbps         *float64 `json:"bitrateKbps,omitempty"`
	FPS                 *float64 `json:"fps,omitempty"`
	PacketLossPercent   *float64 `json:"packetLossPercent,omitempty"`
	Width               *int     `json:"width,omitempty"`
	Height              *int     `json:"height,omitempty"`
	InputEchoMs         *float64 `json:"inputEchoMs,omitempty"`
	malformed           int      // fields left out because their value had the wrong type
}

// UnmarshalJSON leaves out a field whose value has the wrong type instead of failing: the report is
// only a hint, and a newer controller's report must not cost it its signaling connection.
func (stats *sessionStats) UnmarshalJSON(data []byte) error {
	var fields map[string]json.RawMessage
	if err := json.Unmarshal(data, &fields); err != nil {
		return err
	}
	*stats = sessionStats{}
	// Map lookup matches the protocol key exactly. Struct field matching also accepts other casing.
	stats.malformed = readField(fields, "type", &stats.Type) + readField(fields, "authorization", &stats.Authorization) +
		readField(fields, "sessionId", &stats.SessionID) + readField(fields, "path", &stats.Path) +
		readField(fields, "localCandidateType", &stats.LocalCandidateType) +
		readField(fields, "remoteCandidateType", &stats.RemoteCandidateType) +
		readField(fields, "rttMs", &stats.RTTMs) + readField(fields, "bitrateKbps", &stats.BitrateKbps) +
		readField(fields, "fps", &stats.FPS) + readField(fields, "packetLossPercent", &stats.PacketLossPercent) +
		readField(fields, "width", &stats.Width) + readField(fields, "height", &stats.Height) +
		readField(fields, "inputEchoMs", &stats.InputEchoMs)
	return nil
}

// readField decodes the field name into destination, and leaves it empty and returns 1 when the value
// has the wrong type.
func readField[T any](fields map[string]json.RawMessage, name string, destination *T) int {
	raw, ok := fields[name]
	if !ok {
		return 0
	}
	var value T
	if err := json.Unmarshal(raw, &value); err != nil {
		return 1
	}
	*destination = value
	return 0
}

// unknownMessage is well-formed JSON with a type this Go service does not know yet,
// such as one a newer App sends.
type unknownMessage struct {
	envelope
}

func decodeMessage(data []byte) (any, error) {
	// Unmarshal checks the entire frame's syntax and nesting depth before the token scan.
	var header envelope
	if err := json.Unmarshal(data, &header); err != nil {
		return nil, err
	}
	if err := validateUniqueJSONKeys(data); err != nil {
		return nil, err
	}

	var message any
	switch header.Type {
	case typeRegisterHost, typeRegisterController, typeRegisterControllerTest:
		message = new(registration)
	case typeDeviceList:
		message = new(deviceList)
	case typeSessionRequest:
		message = new(sessionRequest)
	case typeSessionStarted:
		message = new(sessionStarted)
	case typeInputChannelReady:
		message = new(inputChannelReady)
	case typeInputChannelProbe:
		message = new(inputChannelProbe)
	case typeSessionRejected:
		message = new(sessionRejected)
	case typeOffer, typeAnswer, typeICECandidate:
		return decodeNegotiationMessage(data, header)
	case typeSessionEnded:
		message = new(sessionEnded)
	case typeHostState:
		message = new(hostState)
	case typeCreateShareCode:
		message = new(createShareCode)
	case typeDeleteShareCode:
		message = new(deleteShareCode)
	case typeShareCode:
		message = new(shareCode)
	case typeShareCodeState:
		message = new(shareCodeState)
	case typeUseShareCode:
		message = new(useShareCode)
	case typeRemoveSharedHost:
		message = new(removeSharedHost)
	case typeShareCodeAccepted:
		message = new(shareCodeAccepted)
	case typeShareCodeRejected:
		message = new(shareCodeRejected)
	case typeShareCodeRevoked:
		message = new(shareCodeRevoked)
	case typeSessionStats:
		message = new(sessionStats)
	case typeHostThumbnail:
		message = new(hostThumbnail)
	case typeHostThumbnails:
		message = new(hostThumbnails)
	case "":
		return nil, fmt.Errorf("missing message type")
	default:
		return &unknownMessage{envelope: header}, nil
	}
	if err := json.Unmarshal(data, message); err != nil {
		return nil, err
	}
	return message, nil
}

func decodeNegotiationMessage(data []byte, header envelope) (any, error) {
	var fields struct {
		SessionID string `json:"sessionId"`
	}
	if err := json.Unmarshal(data, &fields); err != nil {
		return nil, err
	}

	if header.Type == typeICECandidate {
		message := &iceCandidate{envelope: header, SessionID: fields.SessionID}
		if err := unmarshalRequiredField(data, "candidate", &message.Candidate); err != nil {
			return nil, err
		}
		return message, nil
	}
	message := &sessionDescription{envelope: header, SessionID: fields.SessionID}
	if err := unmarshalRequiredField(data, "sdp", &message.SDP); err != nil {
		return nil, err
	}
	return message, nil
}

func unmarshalRequiredField(data []byte, name string, destination any) error {
	// Map lookup matches the protocol key exactly. Struct field matching also accepts other casing.
	var fields map[string]*json.RawMessage
	if err := json.Unmarshal(data, &fields); err != nil {
		return err
	}
	field := fields[name]
	if field == nil {
		return fmt.Errorf("missing or null %s", name)
	}
	return json.Unmarshal(*field, destination)
}

func validateUniqueJSONKeys(data []byte) error {
	decoder := json.NewDecoder(bytes.NewReader(data))
	decoder.UseNumber()
	// The decoder handles JSON syntax. Each open object has its own key set
	// and each open array has a nil entry.
	var containers []map[string]struct{}
	for {
		if len(containers) > 0 {
			if !decoder.More() {
				if _, err := decoder.Token(); err != nil {
					return err
				}
				containers = containers[:len(containers)-1]
				if len(containers) == 0 {
					break
				}
				continue
			}
			if keys := containers[len(containers)-1]; keys != nil {
				token, err := decoder.Token()
				if err != nil {
					return err
				}
				name, ok := token.(string)
				if !ok {
					return fmt.Errorf("expected JSON object key")
				}
				if _, exists := keys[name]; exists {
					return fmt.Errorf("duplicate JSON object key %q", name)
				}
				keys[name] = struct{}{}
			}
		}

		value, err := decoder.Token()
		if err != nil {
			return err
		}
		switch value {
		case json.Delim('{'):
			containers = append(containers, make(map[string]struct{}))
		case json.Delim('['):
			containers = append(containers, nil)
		}
		if len(containers) == 0 {
			break
		}
	}

	return nil
}
