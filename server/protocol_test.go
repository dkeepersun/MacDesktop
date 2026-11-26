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
			var want, got any
			if err := json.Unmarshal(original, &header); err != nil {
				t.Fatal(err)
			}
			if err := json.Unmarshal(original, &want); err != nil {
				t.Fatal(err)
			}
			if err := json.Unmarshal(output, &got); err != nil {
				t.Fatal(err)
			}
			if !reflect.DeepEqual(got, want) {
				t.Fatalf("round trip changed JSON:\nwant %s\ngot  %s", original, output)
			}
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
	type input struct {
		Type     string    `json:"type"`
		ID       uint64    `json:"eventID"`
		X        *float64  `json:"x,omitempty"`
		Y        *float64  `json:"y,omitempty"`
		Button   string    `json:"button,omitempty"`
		Clicks   int       `json:"clickCount,omitempty"`
		Code     string    `json:"code,omitempty"`
		Repeat   *bool     `json:"repeat,omitempty"`
		MacOSKey *macOSKey `json:"macOSKey,omitempty"`
	}
	fixtures := []string{
		"mouseMove", "mouseDown", "mouseUp", "keyDown", "keyDown-repeat", "keyDown-macOSAuxiliary",
		"keyUp", "keyUp-macOSVirtual", "releaseAll", "inputEcho",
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
