package main

import (
	"bytes"
	"encoding/binary"
	"encoding/hex"
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestTransferFixturesRoundTrip(t *testing.T) {
	type control struct {
		Type        string `json:"type"`
		TransferID  string `json:"transferID"`
		ContentType string `json:"contentType,omitempty"`
		ByteCount   *int   `json:"byteCount,omitempty"`
		Revision    uint64 `json:"revision,omitempty"`
		Enabled     *bool  `json:"enabled,omitempty"`
		Reason      string `json:"reason,omitempty"`
	}
	const id = "01234567-89AB-4CDE-8FAB-0123456789AB"
	for _, kind := range []string{"start", "end", "cancel", "ack", "error", "clipboardSync"} {
		t.Run(kind, func(t *testing.T) {
			original, err := os.ReadFile(filepath.Join("../protocol/transfer", kind+".json"))
			if err != nil {
				t.Fatal(err)
			}
			var message control
			if err := json.Unmarshal(original, &message); err != nil {
				t.Fatal(err)
			}
			if message.Type != kind || message.TransferID != id {
				t.Fatalf("invalid transfer envelope: %s", original)
			}
			switch kind {
			case "start":
				if message.ContentType != "text/plain" || message.ByteCount == nil ||
					*message.ByteCount != len("你好") || message.Revision != 1 {
					t.Fatalf("invalid start payload: %s", original)
				}
			case "clipboardSync":
				if message.Enabled == nil || *message.Enabled {
					t.Fatalf("invalid clipboardSync payload: %s", original)
				}
			case "error":
				if message.Reason != "invalidContent" {
					t.Fatalf("invalid error payload: %s", original)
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
