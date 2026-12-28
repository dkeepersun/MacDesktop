package main

import (
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"testing"
	"unicode"
	"unicode/utf8"
)

func TestSignalingFixturesRoundTrip(t *testing.T) {
	fixtures, err := filepath.Glob("../protocol/signaling/*.json")
	if err != nil {
		t.Fatal(err)
	}
	expectedTypes := map[messageType]bool{
		typeRegisterHost: false, typeRegisterController: false, typeDeviceList: false,
		typeRegisterControllerTest: false,
		typeSessionRequest:         false, typeSessionStarted: false, typeSessionRejected: false,
		typeOffer: false, typeAnswer: false, typeICECandidate: false, typeSessionEnded: false, typeInputChannelReady: false,
		typeInputChannelProbe: false, typeHostState: false,
		typeCreateShareCode: false, typeDeleteShareCode: false, typeUseShareCode: false, typeRemoveSharedHost: false,
		typeShareCodeAccepted: false, typeShareCodeRejected: false, typeShareCodeRevoked: false, typeShareCode: false, typeShareCodeState: false,
		typeSessionStats: false, typeHostThumbnail: false, typeHostThumbnails: false,
	}
	for _, fixture := range fixtures {
		t.Run(filepath.Base(fixture), func(t *testing.T) {
			original, err := os.ReadFile(fixture)
			if err != nil {
				t.Fatal(err)
			}
			message, err := decodeMessage(original)
			if err != nil {
				t.Fatal(err)
			}
			output, err := json.Marshal(message)
			if err != nil {
				t.Fatal(err)
			}

			var header envelope
			if err := json.Unmarshal(original, &header); err != nil {
				t.Fatal(err)
			}
			assertSameJSON(t, original, output)
			expectedTypes[header.Type] = true
		})
	}
	for kind, present := range expectedTypes {
		if !present {
			t.Errorf("missing fixture for %s", kind)
		}
	}
}

func TestHostTimeoutInputFixtureRoundTrips(t *testing.T) {
	data, err := os.ReadFile("../protocol/input/sessionEnd-host-go-service-timeout.json")
	if err != nil {
		t.Fatal(err)
	}
	var notice struct {
		Type   string           `json:"type"`
		Reason disconnectReason `json:"reason"`
	}
	if err := json.Unmarshal(data, &notice); err != nil {
		t.Fatal(err)
	}
	if notice.Type != "sessionEnd" || notice.Reason != reasonHostGoServiceTimeout {
		t.Fatalf("unexpected host timeout notice: %+v", notice)
	}
	encoded, err := json.Marshal(notice)
	if err != nil {
		t.Fatal(err)
	}
	assertSameJSON(t, data, encoded)
}

func TestHostGoServiceWarningInputFixturesRoundTrip(t *testing.T) {
	for name, active := range map[string]bool{"active": true, "cleared": false} {
		t.Run(name, func(t *testing.T) {
			data, err := os.ReadFile("../protocol/input/hostGoServiceWarning-" + name + ".json")
			if err != nil {
				t.Fatal(err)
			}
			var warning struct {
				Type   string `json:"type"`
				Active *bool  `json:"active"`
			}
			if err := json.Unmarshal(data, &warning); err != nil {
				t.Fatal(err)
			}
			if warning.Type != "hostGoServiceWarning" || warning.Active == nil || *warning.Active != active {
				t.Fatalf("unexpected host Go service warning: %s", data)
			}
			encoded, err := json.Marshal(warning)
			if err != nil {
				t.Fatal(err)
			}
			assertSameJSON(t, data, encoded)
		})
	}
}

func TestInputFixturesRoundTrip(t *testing.T) {
	type macOSKey struct {
		Kind  string `json:"kind"`
		Value uint16 `json:"value"`
	}
	type input struct {
		Type          string    `json:"type"`
		ID            uint64    `json:"eventID"`
		ModifierFlags *uint64   `json:"modifierFlags,omitempty"`
		X             *float64  `json:"x,omitempty"`
		Y             *float64  `json:"y,omitempty"`
		Button        string    `json:"button,omitempty"`
		Clicks        int       `json:"clickCount,omitempty"`
		Code          string    `json:"code,omitempty"`
		Repeat        *bool     `json:"repeat,omitempty"`
		MacOSKey      *macOSKey `json:"macOSKey,omitempty"`
		DeltaX        *float64  `json:"deltaX,omitempty"`
		DeltaY        *float64  `json:"deltaY,omitempty"`
		ScrollPhase   *uint32   `json:"scrollPhase,omitempty"`
		MomentumPhase *uint32   `json:"momentumPhase,omitempty"`
	}
	fixtures := []string{
		"input/mouseMove", "input/mouseDown", "input/mouseDown-middle", "input/mouseUp", "input/mouseUp-forward",
		"input/keyDown", "input/keyDown-repeat",
		"input/keyDown-macOSAuxiliary", "input/keyUp", "input/keyUp-macOSVirtual", "input/releaseAll",
		"input/inputEcho", "input/inputNotExecuted", "input/scroll-trackpad", "input/scroll-momentum",
		"input/scroll-wheel", "pointer/mouseMove",
	}
	for _, fixture := range fixtures {
		t.Run(fixture, func(t *testing.T) {
			channel, name, _ := strings.Cut(fixture, "/")
			data, err := os.ReadFile(filepath.Join("../protocol", fixture+".json"))
			if err != nil {
				t.Fatal(err)
			}
			var message input
			if err := json.Unmarshal(data, &message); err != nil {
				t.Fatal(err)
			}
			kind, _, _ := strings.Cut(name, "-")
			if message.Type != kind || message.ID == 0 {
				t.Fatalf("invalid input envelope: %s", data)
			}
			if channel == "pointer" {
				// Quartz's Shift flag and left Shift device bit.
				if kind != "mouseMove" || message.ModifierFlags == nil || *message.ModifierFlags != 0x20002 {
					t.Fatalf("expected a hover with left Shift flags: %s", data)
				}
			} else if message.ModifierFlags != nil {
				t.Fatalf("unexpected hover modifier snapshot in input fixture: %s", data)
			}
			switch kind {
			case "mouseMove", "mouseDown", "mouseUp":
				if message.X == nil || message.Y == nil || *message.X < 0 || *message.X > 1 || *message.Y < 0 || *message.Y > 1 {
					t.Fatalf("expected normalized mouse coordinates: %s", data)
				}
			}
			encoded, err := json.Marshal(message)
			if err != nil {
				t.Fatal(err)
			}
			var want, got map[string]any
			if err := json.Unmarshal(data, &want); err != nil {
				t.Fatal(err)
			}
			if err := json.Unmarshal(encoded, &got); err != nil {
				t.Fatal(err)
			}
			if !reflect.DeepEqual(want, got) {
				t.Fatalf("round trip changed %s to %s", data, encoded)
			}
		})
	}
}

func TestCursorFixtures(t *testing.T) {
	for _, name := range []string{"cursor-image", "cursor-reference", "cursor-part"} {
		t.Run(name, func(t *testing.T) {
			input, err := os.ReadFile("../protocol/input/" + name + ".json")
			if err != nil {
				t.Fatal(err)
			}
			var msg struct {
				Type     string   `json:"type"`
				Hash     string   `json:"hash,omitempty"`
				HotSpotX *float64 `json:"hotSpotX,omitempty"`
				HotSpotY *float64 `json:"hotSpotY,omitempty"`
				Image    []byte   `json:"image,omitempty"`
				Offset   *int     `json:"offset,omitempty"`
				Total    *int     `json:"total,omitempty"`
				Payload  []byte   `json:"payload,omitempty"`
			}
			if err := json.Unmarshal(input, &msg); err != nil {
				t.Fatal(err)
			}
			if name == "cursor-part" {
				if msg.Type != "cursorShapePart" || msg.Offset == nil || msg.Total == nil || len(msg.Payload) == 0 {
					t.Fatal("missing fragment data")
				}
			} else if msg.Type != "cursorShape" || msg.Hash == "" || msg.HotSpotX == nil || msg.HotSpotY == nil || (name == "cursor-image") != (msg.Image != nil) {
				t.Fatal("missing cursor fields")
			}
			output, err := json.Marshal(msg)
			if err != nil {
				t.Fatal(err)
			}
			assertSameJSON(t, input, output)
		})
	}
}

func TestHostVideoDiagnosticsFixture(t *testing.T) {
	for _, name := range []string{"hostVideoDiagnostics", "hostVideoDiagnostics-no-encoded-frames", "hostVideoDiagnostics-input-timing",
		"hostVideoDiagnostics-display-match"} {
		t.Run(name, func(t *testing.T) { assertHostVideoDiagnosticsFixture(t, name) })
	}
}

func assertHostVideoDiagnosticsFixture(t *testing.T, name string) {
	t.Helper()
	input, err := os.ReadFile("../protocol/input/" + name + ".json")
	if err != nil {
		t.Fatal(err)
	}
	message, err := decodeHostVideoDiagnostics(input)
	if err != nil {
		t.Fatal(err)
	}
	output, err := json.Marshal(message)
	if err != nil {
		t.Fatal(err)
	}
	assertSameJSON(t, input, output)
}

func TestRejectsMalformedHostVideoDiagnostics(t *testing.T) {
	for name, input := range map[string]string{
		"missing idle frames":                         `{"type":"hostVideoDiagnostics","encodeMilliseconds":1}`,
		"negative encode time":                        `{"type":"hostVideoDiagnostics","idleFrames":0,"encodeMilliseconds":-1}`,
		"negative limitation duration":                `{"type":"hostVideoDiagnostics","idleFrames":0,"qualityLimitationDurationsSeconds":{"cpu":-1}}`,
		"null limitation duration":                    `{"type":"hostVideoDiagnostics","idleFrames":0,"qualityLimitationDurationsSeconds":{"cpu":null}}`,
		"empty limitation reason":                     `{"type":"hostVideoDiagnostics","idleFrames":0,"qualityLimitationReason":""}`,
		"format character in duration key":            `{"type":"hostVideoDiagnostics","idleFrames":0,"qualityLimitationDurationsSeconds":{"cp\u202eu":1}}`,
		"control character in encoder implementation": `{"type":"hostVideoDiagnostics","idleFrames":0,"encoderImplementation":"unsafe\nline"}`,
		"unknown network interface":                   `{"type":"hostVideoDiagnostics","idleFrames":0,"networkInterface":"cellular"}`,
		"invalid encoder acceleration":                `{"type":"hostVideoDiagnostics","idleFrames":0,"encoderAcceleration":"unsupported"}`,
		"display match without result":                `{"type":"hostVideoDiagnostics","idleFrames":0,"displayMatch":{"width":1440}}`,
	} {
		t.Run(name, func(t *testing.T) {
			if _, err := decodeHostVideoDiagnostics([]byte(input)); err == nil {
				t.Fatal("accepted malformed host video diagnostics")
			}
		})
	}
}

type hostVideoDiagnostics struct {
	Type                              string               `json:"type"`
	CaptureFramesPerSecond            *float64             `json:"captureFramesPerSecond,omitempty"`
	IdleFrames                        *uint64              `json:"idleFrames"`
	SendFramesPerSecond               *float64             `json:"sendFramesPerSecond,omitempty"`
	EncodeMilliseconds                *float64             `json:"encodeMilliseconds,omitempty"`
	TargetBitrateBitsPerSecond        *float64             `json:"targetBitrateBitsPerSecond,omitempty"`
	BitrateBitsPerSecond              *float64             `json:"bitrateBitsPerSecond,omitempty"`
	QualityLimitationReason           *string              `json:"qualityLimitationReason,omitempty"`
	QualityLimitationDurationsSeconds *map[string]*float64 `json:"qualityLimitationDurationsSeconds,omitempty"`
	EncoderImplementation             *string              `json:"encoderImplementation,omitempty"`
	EncoderAcceleration               *string              `json:"encoderAcceleration,omitempty"`
	PowerEfficientEncoder             *bool                `json:"powerEfficientEncoder,omitempty"`
	NetworkInterface                  *string              `json:"networkInterface,omitempty"`
	InputTiming                       *hostInputTiming     `json:"inputTiming,omitempty"`
	DisplayMatch                      *hostDisplayMatch    `json:"displayMatch,omitempty"`
}

// The host's answer to a controller asking it to match its full screen (DKS-269).
type hostDisplayMatch struct {
	Result *string `json:"result"`
	Width  *int    `json:"width,omitempty"`
	Height *int    `json:"height,omitempty"`
	HiDPI  *bool   `json:"hiDPI,omitempty"`
}

type hostInputTiming struct {
	Echoes              *int     `json:"echoes"`
	QueueMilliseconds   *float64 `json:"queueMilliseconds,omitempty"`
	InjectMilliseconds  *float64 `json:"injectMilliseconds"`
	EchoMilliseconds    *float64 `json:"echoMilliseconds"`
	MaximumMilliseconds *float64 `json:"maximumMilliseconds"`
}

// The input channel is peer-to-peer. Go validates its shared fixtures here.
func decodeHostVideoDiagnostics(input []byte) (hostVideoDiagnostics, error) {
	var message hostVideoDiagnostics
	if len(input) > 1024 || !utf8.Valid(input) {
		return message, errors.New("invalid host video diagnostics frame")
	}
	if err := json.Unmarshal(input, &message); err != nil {
		return message, err
	}
	if message.Type != "hostVideoDiagnostics" || message.IdleFrames == nil {
		return message, errors.New("missing host video diagnostics fields")
	}
	for _, value := range []*float64{
		message.CaptureFramesPerSecond, message.SendFramesPerSecond, message.EncodeMilliseconds,
		message.TargetBitrateBitsPerSecond, message.BitrateBitsPerSecond,
	} {
		if value != nil && *value < 0 {
			return message, errors.New("negative host video diagnostic")
		}
	}
	for _, value := range []*string{message.QualityLimitationReason, message.EncoderImplementation} {
		if value != nil && !validDiagnosticString(*value) {
			return message, errors.New("invalid host video diagnostic string")
		}
	}
	if durations := message.QualityLimitationDurationsSeconds; durations != nil {
		for reason, duration := range *durations {
			if !validDiagnosticString(reason) || duration == nil || *duration < 0 {
				return message, errors.New("invalid quality limitation duration")
			}
		}
	}
	if iface := message.NetworkInterface; iface != nil && *iface != "wifi" && *iface != "ethernet" {
		return message, errors.New("unknown video network interface")
	}
	if acceleration := message.EncoderAcceleration; acceleration != nil {
		switch *acceleration {
		case "hardware", "software", "unknown":
		default:
			return message, errors.New("invalid encoder acceleration")
		}
	}
	if match := message.DisplayMatch; match != nil && (match.Result == nil || !validDiagnosticString(*match.Result)) {
		return message, errors.New("missing display match result")
	}
	if timing := message.InputTiming; timing != nil {
		if timing.Echoes == nil || *timing.Echoes <= 0 || timing.InjectMilliseconds == nil ||
			timing.EchoMilliseconds == nil || timing.MaximumMilliseconds == nil {
			return message, errors.New("missing host input timing fields")
		}
		for _, value := range []*float64{
			timing.QueueMilliseconds, timing.InjectMilliseconds, timing.EchoMilliseconds, timing.MaximumMilliseconds,
		} {
			if value != nil && *value < 0 {
				return message, errors.New("negative host input timing")
			}
		}
	}
	return message, nil
}

func validDiagnosticString(value string) bool {
	return value != "" && strings.IndexFunc(value, func(r rune) bool {
		return unicode.IsControl(r) || unicode.Is(unicode.Cf, r)
	}) == -1
}

func assertSameJSON(t *testing.T, original, output []byte) {
	t.Helper()
	var want, got any
	if err := json.Unmarshal(original, &want); err != nil {
		t.Fatal(err)
	}
	if err := json.Unmarshal(output, &got); err != nil {
		t.Fatal(err)
	}
	if !reflect.DeepEqual(got, want) {
		t.Fatalf("round trip changed JSON:\nwant %s\ngot  %s", original, output)
	}
}
