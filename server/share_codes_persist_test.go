package main

import (
	"bytes"
	"os"
	"path/filepath"
	"testing"
	"time"
)

// ADR 0006, 2026-12 supplement (DKS-499, DKS-584): the Go service writes share-codes.json first and
// changes the codes in memory only once the file is written, so when the write fails both still hold
// the codes they held before.

// shareCodeFileTest is a shareTest whose share codes are saved to share-codes.json in dataDir, and
// whose event log is kept in eventsDir.
type shareCodeFileTest struct {
	*shareTest
	dataDir   string
	eventsDir string
}

func newShareCodeFileTest(t *testing.T) *shareCodeFileTest {
	t.Helper()
	dataDir, eventsDir := t.TempDir(), t.TempDir()
	s := newConfiguredShareTest(t, func(signaling *signaling, accounts *accountStore) {
		if err := accounts.openShareCodes(dataDir); err != nil {
			t.Fatal(err)
		}
		signaling.events = startEventLog(eventsDir, eventQueueSize, time.Now)
		t.Cleanup(signaling.events.close)
	})
	return &shareCodeFileTest{shareTest: s, dataDir: dataDir, eventsDir: eventsDir}
}

// savedCodes returns share-codes.json as it is on disk.
func (s *shareCodeFileTest) savedCodes() []byte {
	s.t.Helper()
	saved, err := os.ReadFile(filepath.Join(s.dataDir, shareCodeFilename))
	if err != nil {
		s.t.Fatal(err)
	}
	return saved
}

// failWrites makes the data directory read-only, so share-codes.json can no longer be replaced.
func (s *shareCodeFileTest) failWrites() {
	s.t.Helper()
	if err := os.Chmod(s.dataDir, 0o500); err != nil {
		s.t.Fatal(err)
	}
	// Registered after t.TempDir, so it runs before the directory is removed.
	s.t.Cleanup(func() { os.Chmod(s.dataDir, 0o700) })
	if probe, err := os.CreateTemp(s.dataDir, "probe-*"); err == nil {
		probe.Close()
		os.Remove(probe.Name())
		s.t.Skip("the read-only data directory still accepts files (running as root?)")
	}
}

// expectFailedEvent waits for the event log to hold a failed kind event of host-1 that says the share
// code was not saved, and checks that no event of that kind succeeded.
func (s *shareCodeFileTest) expectFailedEvent(kind eventType) {
	s.t.Helper()
	deadline := time.Now().Add(5 * time.Second)
	for {
		flushEvents(s.t, s.signaling.events)
		recorded := decodeEvents(s.t, eventLines(s.t, s.eventsDir))
		failed, found := findEvent(recorded, kind, func(e event) bool { return e.Result == resultFailed })
		if found {
			if failed.Reason != shareCodeNotSaved || failed.Device != "Mac mini" || failed.Account != "owner@example.com" {
				s.t.Fatalf("the failure was recorded as %+v", failed)
			}
			if succeeded, ok := findEvent(recorded, kind, func(e event) bool { return e.Result == resultOK }); ok {
				s.t.Fatalf("a %s event succeeded too: %+v", kind, succeeded)
			}
			return
		}
		if time.Now().After(deadline) {
			s.t.Fatalf("no failed %s event was recorded; recorded %+v", kind, recorded)
		}
		time.Sleep(10 * time.Millisecond)
	}
}

func TestAShareCodeThatCannotBeSavedIsNotReplaced(t *testing.T) {
	s := newShareCodeFileTest(t)
	old := s.createCode(s.host)
	guest := s.borrow("guest-1", old.Code)
	saved := s.savedCodes()
	s.failWrites()

	send(t, s.host, map[string]any{"type": typeCreateShareCode})
	if state := receiveType[shareCodeState](t, s.host, typeShareCodeState); !state.Failed || state.CodeID != old.CodeID {
		t.Fatalf("the host was told %#v; want the old code %q, failed", state, old.CodeID)
	}
	if id := s.accounts.shareCodeID("host-1", digest(s.hostCredential)); id != old.CodeID {
		t.Fatalf("the code in memory is %q; want the old %q", id, old.CodeID)
	}
	if now := s.savedCodes(); !bytes.Equal(now, saved) {
		t.Fatalf("share-codes.json changed:\n%s\nwas:\n%s", now, saved)
	}
	s.expectFailedEvent(eventShareCodeReplaced)
	// The guest that added the host with the old code keeps it, and the old code still adds it.
	s.startGuestSession(guest, s.host)
	s.borrow("guest-2", old.Code)
}

func TestAShareCodeThatCannotBeDeletedStaysButItsGuestsLoseTheHost(t *testing.T) {
	s := newShareCodeFileTest(t)
	code := s.createCode(s.host)
	guest := s.borrow("guest-1", code.Code)
	saved := s.savedCodes()
	s.failWrites()

	// The host signs out.
	send(t, s.host, map[string]any{"type": typeDeleteShareCode})
	expectRevoked(t, guest, "guest-1", shareHostSignedOutReason)
	s.expectFailedEvent(eventShareCodeRevoked)
	if id := s.accounts.shareCodeID("host-1", digest(s.hostCredential)); id != code.CodeID {
		t.Fatalf("the code in memory is %q; want %q, which stays", id, code.CodeID)
	}
	if now := s.savedCodes(); !bytes.Equal(now, saved) {
		t.Fatalf("share-codes.json changed:\n%s\nwas:\n%s", now, saved)
	}
	// The code works only with the credential the host gave up: once it signs in again, it is refused.
	s.signIn("owner@example.com", roleHost, "host-1", "Mac mini")
	s.expectRejected(guest, code.Code, shareCodeRejectedReason)
}
