package main

import (
	"bytes"
	"encoding/json"
	"fmt"
	"strconv"
	"strings"
	"unicode/utf8"
)

type messageType string

const (
	typeRegisterHost       messageType = "registerHost"
	typeRegisterController messageType = "registerController"
	typeDeviceList         messageType = "deviceList"
	typeSessionRequest     messageType = "sessionRequest"
	typeSessionStarted     messageType = "sessionStarted"
	typeSessionRejected    messageType = "sessionRejected"
	typeOffer              messageType = "offer"
	typeAnswer             messageType = "answer"
	typeICECandidate       messageType = "iceCandidate"
	typeSessionEnded       messageType = "sessionEnded"
)

type disconnectReason string

const (
	reasonPeerEnded                  disconnectReason = "peerEnded"
	reasonHostDisconnected           disconnectReason = "hostDisconnected"
	reasonControllerDisconnected     disconnectReason = "controllerDisconnected"
	reasonNetworkInterrupted         disconnectReason = "networkInterrupted"
	reasonSharedDisplayChanged       disconnectReason = "sharedDisplayChanged"
	reasonHostBusy                   disconnectReason = "hostBusy"
	reasonHostScreenRecordingMissing disconnectReason = "hostScreenRecordingMissing"
	reasonHostAccessibilityMissing   disconnectReason = "hostAccessibilityMissing"
	reasonHostPermissionsMissing     disconnectReason = "hostPermissionsMissing"
)

func (reason *disconnectReason) UnmarshalJSON(data []byte) error {
	var value string
	if err := json.Unmarshal(data, &value); err != nil {
		return err
	}
	switch candidate := disconnectReason(value); candidate {
	case reasonPeerEnded, reasonHostDisconnected, reasonControllerDisconnected,
		reasonNetworkInterrupted, reasonSharedDisplayChanged, reasonHostBusy,
		reasonHostPermissionsMissing, reasonHostScreenRecordingMissing, reasonHostAccessibilityMissing:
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
	AccessKey      string `json:"accessKey,omitempty"`
}

type device struct {
	Role           deviceRole `json:"role"`
	Name           string     `json:"name"`
	InstallationID string     `json:"installationId"`
	Online         bool       `json:"online"`
}

type deviceList struct {
	envelope
	Devices []device `json:"devices"`
}

type sessionRequest struct {
	envelope
	HostInstallationID string `json:"hostInstallationId"`
}

type iceServer struct {
	URLs       []string `json:"urls"`
	Username   *string  `json:"username,omitempty"`
	Credential *string  `json:"credential,omitempty"`
}

type sessionStarted struct {
	envelope
	SessionID      string      `json:"sessionId"`
	ICEServers     []iceServer `json:"iceServers"`
	ControllerName string      `json:"controllerName,omitempty"`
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

func decodeMessage(data []byte) (any, error) {
	var header envelope
	if err := json.Unmarshal(data, &header); err != nil {
		return nil, err
	}
	decoder := json.NewDecoder(bytes.NewReader(data))
	decoder.UseNumber()
	if err := validateJSONStringsAndKeys(decoder, data); err != nil {
		return nil, err
	}

	var message any
	switch header.Type {
	case typeRegisterHost, typeRegisterController:
		message = new(registration)
	case typeDeviceList:
		message = new(deviceList)
	case typeSessionRequest:
		message = new(sessionRequest)
	case typeSessionStarted:
		message = new(sessionStarted)
	case typeSessionRejected:
		message = new(sessionRejected)
	case typeOffer, typeAnswer, typeICECandidate:
		return decodeNegotiationMessage(data, header)
	case typeSessionEnded:
		message = new(sessionEnded)
	default:
		return nil, fmt.Errorf("unknown message type %q", header.Type)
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

// The header decode has checked the JSON syntax and nesting depth. Read the
// original tokens to detect duplicate keys and unpaired surrogate escapes.
func validateJSONStringsAndKeys(decoder *json.Decoder, data []byte) error {
	token, err := readSignalingJSONToken(decoder, data)
	if err != nil {
		return err
	}
	switch token {
	case json.Delim('{'):
		keys := make(map[string]struct{})
		for decoder.More() {
			key, err := readSignalingJSONToken(decoder, data)
			if err != nil {
				return err
			}
			name := key.(string)
			if _, exists := keys[name]; exists {
				return fmt.Errorf("duplicate JSON object key %q", name)
			}
			keys[name] = struct{}{}
			if err := validateJSONStringsAndKeys(decoder, data); err != nil {
				return err
			}
		}
	case json.Delim('['):
		for decoder.More() {
			if err := validateJSONStringsAndKeys(decoder, data); err != nil {
				return err
			}
		}
	default:
		return nil
	}
	_, err = decoder.Token()
	return err
}

func readSignalingJSONToken(decoder *json.Decoder, data []byte) (json.Token, error) {
	start := decoder.InputOffset()
	token, err := decoder.Token()
	if err != nil {
		return nil, err
	}
	// encoding/json substitutes U+FFFD for an unpaired surrogate, so inspect
	// the raw spelling before treating a replacement character as literal.
	if value, ok := token.(string); ok && strings.ContainsRune(value, utf8.RuneError) {
		if hasUnpairedJSONSurrogate(data[start:decoder.InputOffset()]) {
			return nil, fmt.Errorf("unpaired JSON surrogate escape")
		}
	}
	return token, nil
}

func hasUnpairedJSONSurrogate(raw []byte) bool {
	// Token has validated the escape lengths and hexadecimal digits.
	for i := 0; i < len(raw); i++ {
		if raw[i] != '\\' {
			continue
		}
		i++
		if raw[i] != 'u' {
			continue
		}
		code, _ := strconv.ParseUint(string(raw[i+1:i+5]), 16, 16)
		i += 4
		if code < 0xd800 || code > 0xdfff {
			continue
		}
		if code >= 0xdc00 || len(raw)-i < 7 || string(raw[i+1:i+3]) != "\\u" {
			return true
		}
		low, _ := strconv.ParseUint(string(raw[i+3:i+7]), 16, 16)
		if low < 0xdc00 || low > 0xdfff {
			return true
		}
		i += 6
	}
	return false
}
