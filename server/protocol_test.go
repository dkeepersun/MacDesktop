package main

import (
	"crypto/sha256"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"reflect"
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
			assertJSONRoundTrip(t, original, output)
			expectedTypes[header.Type] = true
		})
	}
	for kind, present := range expectedTypes {
		if !present {
			t.Errorf("missing fixture for %s", kind)
		}
	}
}

func TestCursorFixtures(t *testing.T) {
	var hash string
	for _, name := range []string{"cursor-image", "cursor-reference"} {
		data, err := os.ReadFile("../protocol/input/" + name + ".json")
		if err != nil {
			t.Fatal(err)
		}
		var message struct {
			Type     string  `json:"type"`
			Hash     string  `json:"hash"`
			HotSpotX float64 `json:"hotSpotX"`
			HotSpotY float64 `json:"hotSpotY"`
			Image    []byte  `json:"image,omitempty"`
		}
		if err := json.Unmarshal(data, &message); err != nil {
			t.Fatal(err)
		}
		if message.Type != "cursorShape" || (message.Image != nil) != (name == "cursor-image") {
			t.Fatalf("unexpected cursor fixture %s", name)
		}
		if message.Image != nil {
			hash = fmt.Sprintf("%x", sha256.Sum256(message.Image))
		}
		if message.Hash != hash {
			t.Fatalf("%s references a different image", name)
		}
		output, err := json.Marshal(message)
		if err != nil {
			t.Fatal(err)
		}
		assertJSONRoundTrip(t, data, output)
	}
}

func assertJSONRoundTrip(t *testing.T, original, output []byte) {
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
