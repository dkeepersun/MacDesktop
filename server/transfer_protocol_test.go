package main

import (
	"bytes"
	"encoding/binary"
	"encoding/hex"
	"encoding/json"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
)

func TestTransferFixturesRoundTrip(t *testing.T) {
	type representation struct {
		Format    string `json:"format"`
		ByteCount int    `json:"byteCount"`
	}
	type control struct {
		Type               string `json:"type"`
		TransferID         string `json:"transferID"`
		ContentType        string `json:"contentType,omitempty"`
		ManifestByteCount  int    `json:"manifestByteCount,omitempty"`
		ByteCount          *int   `json:"byteCount,omitempty"`
		Revision           uint64 `json:"revision,omitempty"`
		AcknowledgedChunks uint64 `json:"acknowledgedChunks,omitempty"`
		Enabled            *bool  `json:"enabled,omitempty"`
		Reason             string `json:"reason,omitempty"`
	}
	const id = "01234567-89AB-4CDE-8FAB-0123456789AB"
	for _, tc := range []struct{ fixture, kind string }{
		{"start", "start"},
		{"start-mixed", "start"},
		{"end", "end"},
		{"cancel", "cancel"},
		{"ack", "ack"},
		{"ack-manifest", "ack"},
		{"error", "error"},
		{"error-clipboard-too-large", "error"},
		{"error-clipboard-retry", "error"},
		{"clipboardSync", "clipboardSync"},
	} {
		t.Run(tc.fixture, func(t *testing.T) {
			original, err := os.ReadFile(filepath.Join("../protocol/transfer", tc.fixture+".json"))
			if err != nil {
				t.Fatal(err)
			}
			var message control
			if err := json.Unmarshal(original, &message); err != nil {
				t.Fatal(err)
			}
			if message.Type != tc.kind || message.TransferID != id {
				t.Fatalf("invalid transfer envelope: %s", original)
			}
			switch tc.fixture {
			case "start":
				if message.ContentType != "text/plain" || message.ByteCount == nil ||
					*message.ByteCount != len("你好") || message.Revision != 1 {
					t.Fatalf("invalid start payload: %s", original)
				}
			case "start-mixed":
				manifestJSON, err := os.ReadFile("../protocol/transfer/clipboard-manifest.json")
				if err != nil {
					t.Fatal(err)
				}
				manifestJSON = bytes.TrimSpace(manifestJSON)
				var manifest [][]representation
				if err := json.Unmarshal(manifestJSON, &manifest); err != nil {
					t.Fatal(err)
				}
				want := [][]representation{
					{{"text/html", len("<b>你好</b>")}, {"text/plain", len("你好")}},
					{{"image/png", 5}},
				}
				if message.ContentType != "" || message.ByteCount == nil || *message.ByteCount != 24 ||
					message.Revision != 1 || message.ManifestByteCount != len(manifestJSON) ||
					len(manifest) != len(want) || !slices.Equal(manifest[0], want[0]) || !slices.Equal(manifest[1], want[1]) {
					t.Fatalf("invalid mixed clipboard start or manifest: %s %s", original, manifestJSON)
				}
				encoded, err := json.Marshal(manifest)
				if err != nil {
					t.Fatal(err)
				}
				assertSameJSON(t, manifestJSON, encoded)
			case "clipboardSync":
				if message.Enabled == nil || *message.Enabled {
					t.Fatalf("invalid clipboardSync payload: %s", original)
				}
			case "ack-manifest":
				if message.AcknowledgedChunks != 32 {
					t.Fatalf("invalid manifest acknowledgment: %s", original)
				}
			case "error":
				if message.Reason != "invalidContent" {
					t.Fatalf("invalid error payload: %s", original)
				}
			case "error-clipboard-too-large":
				if message.Reason != "clipboardTooLarge" {
					t.Fatalf("invalid oversized clipboard error payload: %s", original)
				}
			case "error-clipboard-retry":
				if message.Reason != "clipboardRetry" {
					t.Fatalf("invalid clipboard retry payload: %s", original)
				}
			}
			encoded, err := json.Marshal(message)
			if err != nil {
				t.Fatal(err)
			}
			assertSameJSON(t, original, encoded)
		})
	}

	t.Run("binary chunk", func(t *testing.T) {
		const headerSize = 20
		original, err := os.ReadFile("../protocol/transfer/chunk.hex")
		if err != nil {
			t.Fatal(err)
		}
		packet, err := hex.DecodeString(strings.TrimSpace(string(original)))
		if err != nil || len(packet) <= headerSize || len(packet) > 64*1024 {
			t.Fatalf("invalid binary chunk: %x (%v)", packet, err)
		}

		transferID := [16]byte(packet[:16])
		sequence := binary.BigEndian.Uint32(packet[16:headerSize])
		payload := packet[headerSize:]
		if hex.EncodeToString(transferID[:]) != strings.ToLower(strings.ReplaceAll(id, "-", "")) ||
			sequence != 0 || string(payload) != "你好" {
			t.Fatalf("invalid chunk fields: %x", packet)
		}
		encoded := binary.BigEndian.AppendUint32(transferID[:], sequence)
		encoded = append(encoded, payload...)
		if !bytes.Equal(encoded, packet) {
			t.Fatalf("round trip changed %x to %x", packet, encoded)
		}
	})
}
