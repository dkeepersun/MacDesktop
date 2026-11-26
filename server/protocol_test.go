package main

import (
	"encoding/json"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"testing"
)

func TestSignalingFixturesRoundTrip(t *testing.T) {
	fixtures, err := filepath.Glob("../protocol/signaling/*.json")
	if err != nil {
		t.Fatal(err)
	}
	expectedTypes := map[messageType]bool{
		typeRegisterHost: false, typeRegisterController: false, typeDeviceList: false,
		typeSessionRequest: false, typeSessionStarted: false, typeSessionRejected: false,
		typeOffer: false, typeAnswer: false, typeICECandidate: false, typeSessionEnded: false,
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

func TestInputFixturesRoundTrip(t *testing.T) {
	type macOSKey struct {
		Kind  string `json:"kind"`
		Value uint16 `json:"value"`
	}
	type echoTiming struct {
		SentAtNanoseconds  uint64 `json:"sentAtNanoseconds"`
		AuthenticationCode []byte `json:"authenticationCode"`
	}
	type input struct {
		Type          string      `json:"type"`
		ID            uint64      `json:"eventID"`
		X             *float64    `json:"x,omitempty"`
		Y             *float64    `json:"y,omitempty"`
		Button        string      `json:"button,omitempty"`
		Clicks        int         `json:"clickCount,omitempty"`
		Code          string      `json:"code,omitempty"`
		Repeat        *bool       `json:"repeat,omitempty"`
		MacOSKey      *macOSKey   `json:"macOSKey,omitempty"`
		DeltaX        *float64    `json:"deltaX,omitempty"`
		DeltaY        *float64    `json:"deltaY,omitempty"`
		ScrollPhase   *uint32     `json:"scrollPhase,omitempty"`
		MomentumPhase *uint32     `json:"momentumPhase,omitempty"`
		EchoTiming    *echoTiming `json:"echoTiming,omitempty"`
	}
	fixtures := []string{
		"mouseMove", "mouseDown", "mouseUp", "keyDown", "keyDown-repeat", "keyDown-macOSAuxiliary",
		"keyUp", "keyUp-macOSVirtual", "releaseAll", "mouseMove-timed", "inputEcho", "inputEcho-timed",
		"scroll-trackpad", "scroll-momentum", "scroll-wheel",
	}
	for _, fixture := range fixtures {
		t.Run(fixture, func(t *testing.T) {
			data, err := os.ReadFile(filepath.Join("../protocol/input", fixture+".json"))
			if err != nil {
				t.Fatal(err)
			}
			var message input
			if err := json.Unmarshal(data, &message); err != nil {
				t.Fatal(err)
			}
			kind, _, _ := strings.Cut(fixture, "-")
			if message.Type != kind || message.ID == 0 {
				t.Fatalf("invalid input envelope: %s", data)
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
