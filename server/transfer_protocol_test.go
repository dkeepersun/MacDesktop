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
		Type              string `json:"type"`
		TransferID        string `json:"transferID"`
		ContentType       string `json:"contentType,omitempty"`
		ManifestByteCount int    `json:"manifestByteCount,omitempty"`
		ByteCount         *int   `json:"byteCount,omitempty"`
		NextSequence      *int   `json:"nextSequence,omitempty"`
		Revision          uint64 `json:"revision,omitempty"`
		Destination       string `json:"destination,omitempty"`
		Enabled           *bool  `json:"enabled,omitempty"`
		Reason            string `json:"reason,omitempty"`
		ReceivingFailure  string `json:"receivingFailure,omitempty"`
	}
	type fileEntry struct {
		Root       int      `json:"root"`
		Path       []string `json:"path"`
		ByteCount  *int     `json:"byteCount,omitempty"`
		Executable *bool    `json:"executable,omitempty"`
	}
	fileManifest, err := os.ReadFile("../protocol/transfer/file-manifest.json")
	if err != nil {
		t.Fatal(err)
	}
	fileManifest = bytes.TrimSpace(fileManifest)
	const id = "01234567-89AB-4CDE-8FAB-0123456789AB"
	for _, tc := range []struct{ fixture, kind string }{
		{"start", "start"},
		{"start-mixed", "start"},
		{"file-start", "fileStart"},
		{"file-drop-start", "fileStart"},
		{"file-progress", "fileProgress"},
		{"file-end", "fileEnd"},
		{"file-cancel", "fileCancel"},
		{"file-ack", "fileAck"},
		{"error-file-transfer-failed", "fileError"},
		{"error-receiving-disk-full", "fileError"},
		{"error-receiving-folder-unavailable", "fileError"},
		{"error-source-changed", "fileError"},
		{"end", "end"},
		{"cancel", "cancel"},
		{"ack", "ack"},
		{"error", "error"},
		{"error-clipboard-too-large", "error"},
		{"error-clipboard-too-many-items", "error"},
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
			case "file-start":
				var entries []fileEntry
				if err := json.Unmarshal(fileManifest, &entries); err != nil {
					t.Fatal(err)
				}
				if message.ContentType != "" || message.ByteCount == nil || *message.ByteCount != 6 ||
					message.ManifestByteCount != len(fileManifest) || message.Revision != 2 || len(entries) != 3 ||
					entries[0].Root != 0 || !slices.Equal(entries[0].Path, []string{"资料"}) || entries[0].ByteCount != nil ||
					entries[0].Executable != nil ||
					entries[1].Root != 0 || !slices.Equal(entries[1].Path, []string{"资料", "note.txt"}) ||
					entries[1].ByteCount == nil || *entries[1].ByteCount != 6 ||
					entries[1].Executable == nil || *entries[1].Executable ||
					entries[2].Root != 1 || !slices.Equal(entries[2].Path, []string{"empty.sh"}) ||
					entries[2].ByteCount == nil || *entries[2].ByteCount != 0 ||
					entries[2].Executable == nil || !*entries[2].Executable {
					t.Fatalf("invalid file start or manifest: %s %s", original, fileManifest)
				}
				encoded, err := json.Marshal(entries)
				if err != nil {
					t.Fatal(err)
				}
				assertSameJSON(t, fileManifest, encoded)
			case "file-drop-start":
				if message.Destination != "finder" || message.Revision != 0 ||
					message.ContentType != "" || message.ByteCount == nil || *message.ByteCount != 6 ||
					message.ManifestByteCount != len(fileManifest) {
					t.Fatalf("invalid file drop start: %s", original)
				}
			case "file-progress":
				if message.NextSequence == nil || *message.NextSequence != 1 {
					t.Fatalf("invalid file acknowledgement: %s", original)
				}
			case "error-file-transfer-failed":
				if message.Reason != "fileTransferFailed" {
					t.Fatalf("invalid file error payload: %s", original)
				}
			case "error-receiving-disk-full":
				if message.Reason != "fileTransferFailed" || message.ReceivingFailure != "receivingDiskFull" {
					t.Fatalf("invalid receiving disk error payload: %s", original)
				}
			case "error-receiving-folder-unavailable":
				if message.Reason != "fileTransferFailed" || message.ReceivingFailure != "receivingFolderUnavailable" {
					t.Fatalf("invalid receiving folder error payload: %s", original)
				}
			case "error-source-changed":
				if message.Reason != "sourceChanged" {
					t.Fatalf("invalid source-change error payload: %s", original)
				}
			case "clipboardSync":
				if message.Enabled == nil || *message.Enabled {
					t.Fatalf("invalid clipboardSync payload: %s", original)
				}
			case "error":
				if message.Reason != "invalidContent" {
					t.Fatalf("invalid error payload: %s", original)
				}
			case "error-clipboard-too-large":
				if message.Reason != "clipboardTooLarge" {
					t.Fatalf("invalid oversized clipboard error payload: %s", original)
				}
			case "error-clipboard-too-many-items":
				if message.Reason != "clipboardTooManyItems" {
					t.Fatalf("invalid clipboard item-limit payload: %s", original)
				}
			}
			encoded, err := json.Marshal(message)
			if err != nil {
				t.Fatal(err)
			}
			assertSameJSON(t, original, encoded)
		})
	}

	for _, tc := range []struct {
		fixture string
		kind    byte
		payload []byte
	}{
		{"chunk", 1, []byte("你好")},
		{"file-chunk", 2, append(fileManifest, "你好"...)},
	} {
		t.Run(tc.fixture, func(t *testing.T) {
			const headerSize = 21
			original, err := os.ReadFile(filepath.Join("../protocol/transfer", tc.fixture+".hex"))
			if err != nil {
				t.Fatal(err)
			}
			packet, err := hex.DecodeString(strings.TrimSpace(string(original)))
			if err != nil || len(packet) <= headerSize || len(packet) > 64*1024 {
				t.Fatalf("invalid binary chunk: %x (%v)", packet, err)
			}

			transferID := [16]byte(packet[1:17])
			sequence := binary.BigEndian.Uint32(packet[17:headerSize])
			payload := packet[headerSize:]
			if packet[0] != tc.kind ||
				hex.EncodeToString(transferID[:]) != strings.ToLower(strings.ReplaceAll(id, "-", "")) ||
				sequence != 0 || !bytes.Equal(payload, tc.payload) {
				t.Fatalf("invalid chunk fields: %x", packet)
			}
			encoded := append([]byte{tc.kind}, transferID[:]...)
			encoded = binary.BigEndian.AppendUint32(encoded, sequence)
			encoded = append(encoded, payload...)
			if !bytes.Equal(encoded, packet) {
				t.Fatalf("round trip changed %x to %x", packet, encoded)
			}
		})
	}
}
