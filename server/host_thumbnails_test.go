package main

import (
	"bytes"
	"context"
	"encoding/base64"
	"errors"
	"image"
	"image/jpeg"
	"net/http/httptest"
	"os"
	"path/filepath"
	"reflect"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/coder/websocket"
)

// testThumbnail returns a host's thumbnail of a plain picture, base64 like the host sends it.
func testThumbnail(t *testing.T, width, height int, shade uint8) string {
	t.Helper()
	picture := image.NewGray(image.Rect(0, 0, width, height))
	for i := range picture.Pix {
		picture.Pix[i] = shade
	}
	var encoded bytes.Buffer
	if err := jpeg.Encode(&encoded, picture, &jpeg.Options{Quality: 60}); err != nil {
		t.Fatal(err)
	}
	return base64.StdEncoding.EncodeToString(encoded.Bytes())
}

const testCapturedAt = "2026-11-30T08:00:00Z"

// sendThumbnail sends a host's thumbnail for its own account's controllers only, as hosts do by default.
func sendThumbnail(t *testing.T, host *websocket.Conn, imageBase64 string, width, height int) {
	t.Helper()
	sendThumbnailShowingShareCodeUsers(t, host, imageBase64, width, height, false)
}

func sendThumbnailShowingShareCodeUsers(t *testing.T, host *websocket.Conn, imageBase64 string, width, height int, show bool) {
	t.Helper()
	send(t, host, map[string]any{
		"type": typeHostThumbnail, "imageBase64": imageBase64, "capturedAt": testCapturedAt,
		"width": width, "height": height, "showToShareCodeUsers": show,
	})
}

// showToShareCodeUsers changes only the host's setting 「也给分享码使用者看缩略图」.
func showToShareCodeUsers(t *testing.T, host *websocket.Conn, show bool) {
	t.Helper()
	send(t, host, map[string]any{"type": typeHostThumbnail, "showToShareCodeUsers": show})
}

func thumbnailOf(hostInstallationID, imageBase64 string, width, height int) hostThumbnailNotice {
	return hostThumbnailNotice{
		HostInstallationID: hostInstallationID, ImageBase64: imageBase64, CapturedAt: testCapturedAt,
		Width: width, Height: height,
	}
}

// receivedThumbnails reads until nothing arrives for a while and returns the thumbnails among the messages, in
// order. The read timeout closes the connection, so it is a test's last read on it.
func receivedThumbnails(t *testing.T, connection *websocket.Conn) []hostThumbnailNotice {
	t.Helper()
	var notices []hostThumbnailNotice
	for {
		ctx, cancel := context.WithTimeout(t.Context(), 300*time.Millisecond)
		_, data, err := connection.Read(ctx)
		cancel()
		if errors.Is(err, context.DeadlineExceeded) {
			return notices
		}
		if err != nil {
			t.Fatal(err)
		}
		message, err := decodeMessage(data)
		if err != nil {
			t.Fatalf("decode %s: %v", data, err)
		}
		if batch, ok := message.(*hostThumbnails); ok {
			notices = append(notices, batch.Thumbnails...)
		}
	}
}

// expectThumbnails waits for the next hostThumbnails message, skipping device lists and other notices.
func expectThumbnails(t *testing.T, connection *websocket.Conn, want ...hostThumbnailNotice) {
	t.Helper()
	got := receiveType[hostThumbnails](t, connection, typeHostThumbnails)
	if !reflect.DeepEqual(got.Thumbnails, want) {
		t.Fatalf("thumbnails = %#v; want %#v", got.Thumbnails, want)
	}
}

// thumbnailTest is a shareTest whose owner also has a second host, host-2 ("iMac"), and a controller, and where
// a third account's controller is signed in: it shares nothing with the owner.
type thumbnailTest struct {
	*shareTest
	clock      *testClock // the thumbnails' rate limit
	code       shareCode
	secondHost *websocket.Conn
	owner      *websocket.Conn
	stranger   *websocket.Conn
}

func newThumbnailTest(t *testing.T) *thumbnailTest {
	t.Helper()
	s := newShareTest(t)
	clock := &testClock{now: time.Date(2026, 11, 30, 8, 0, 0, 0, time.UTC)}
	s.signaling.mu.Lock()
	s.signaling.thumbnailClock = clock.Now
	s.signaling.mu.Unlock()
	s.account("stranger@example.com")
	test := &thumbnailTest{shareTest: s, clock: clock, code: s.createCode(s.host)}
	test.secondHost = s.connect(roleHost, "host-2", "iMac", s.signIn("owner@example.com", roleHost, "host-2", "iMac"))
	test.owner = s.connect(roleController, "controller-owner", "Owner MacBook",
		s.signIn("owner@example.com", roleController, "controller-owner", "Owner MacBook"))
	expectDevicesContaining(t, test.owner, device{Role: roleHost, InstallationID: "host-2", Name: "iMac", Online: true})
	test.stranger = s.connect(roleController, "controller-stranger", "Stranger MacBook",
		s.signIn("stranger@example.com", roleController, "controller-stranger", "Stranger MacBook"))
	expectDevicesEventually(t, test.stranger,
		device{Role: roleController, InstallationID: "controller-stranger", Name: "Stranger MacBook", Online: true})
	return test
}

func TestHostThumbnailsReachOnlyTheControllersThatSeeTheHost(t *testing.T) {
	s := newThumbnailTest(t)
	guest := s.borrow("controller-guest", s.code.Code)

	first, second := testThumbnail(t, 320, 200, 60), testThumbnail(t, 320, 180, 200)
	sendThumbnailShowingShareCodeUsers(t, s.host, first, 320, 200, true)
	expectThumbnails(t, s.owner, thumbnailOf("host-1", first, 320, 200))
	sendThumbnail(t, s.secondHost, second, 320, 180)
	expectThumbnails(t, s.owner, thumbnailOf("host-2", second, 320, 180))

	// The share code grants host-1 only: its controller never sees the owner's other host.
	if got, want := receivedThumbnails(t, guest), []hostThumbnailNotice{thumbnailOf("host-1", first, 320, 200)}; !reflect.DeepEqual(got, want) {
		t.Errorf("the share code's controller received %#v; want only host-1's thumbnail", got)
	}
	// Another account's controller gets nothing at all.
	if got := receivedThumbnails(t, s.stranger); len(got) != 0 {
		t.Errorf("another account's controller received %#v", got)
	}
}

func TestControllersGetTheThumbnailsTheySeeWhenTheyRegisterOrAddAHost(t *testing.T) {
	s := newThumbnailTest(t)
	first, second := testThumbnail(t, 320, 200, 60), testThumbnail(t, 320, 200, 200)
	sendThumbnailShowingShareCodeUsers(t, s.host, first, 320, 200, true)
	expectThumbnails(t, s.owner, thumbnailOf("host-1", first, 320, 200))
	sendThumbnail(t, s.secondHost, second, 320, 200)
	expectThumbnails(t, s.owner, thumbnailOf("host-2", second, 320, 200))

	// A controller of the owner's account gets both once it registers, after its device list.
	laptop := s.connect(roleController, "controller-laptop", "MacBook Air",
		s.signIn("owner@example.com", roleController, "controller-laptop", "MacBook Air"))
	receiveType[deviceList](t, laptop, typeDeviceList)
	expectThumbnails(t, laptop, thumbnailOf("host-1", first, 320, 200), thumbnailOf("host-2", second, 320, 200))

	// A share code controller gets only the host it adds, as soon as the code is accepted.
	guest := s.connectGuest("controller-guest")
	send(t, guest, map[string]any{"type": typeUseShareCode, "code": s.code.Code})
	receiveType[shareCodeAccepted](t, guest, typeShareCodeAccepted)
	if got, want := receivedThumbnails(t, guest), []hostThumbnailNotice{thumbnailOf("host-1", first, 320, 200)}; !reflect.DeepEqual(got, want) {
		t.Errorf("the share code's controller received %#v; want only host-1's thumbnail", got)
	}

	// Another account's controller that registers now gets none.
	late := s.connect(roleController, "controller-stranger-2", "Stranger iMac",
		s.signIn("stranger@example.com", roleController, "controller-stranger-2", "Stranger iMac"))
	if got := receivedThumbnails(t, late); len(got) != 0 {
		t.Errorf("another account's new controller received %#v", got)
	}
}

// DKS-515 人工裁定: share code users see the thumbnail only while the host's 「也给分享码使用者看缩略图」 is on.
func TestShareCodeUsersSeeTheThumbnailOnlyWhileTheHostLetsThem(t *testing.T) {
	s := newThumbnailTest(t)
	guest := s.borrow("controller-guest", s.code.Code)
	watcher := s.borrow("controller-guest-3", s.code.Code)
	cleared := hostThumbnailNotice{HostInstallationID: "host-1", Cleared: true}

	// Off, as hosts start: the owner's controller gets the picture, the share code's do not, whether they
	// added the host before it or after.
	first := testThumbnail(t, 320, 200, 60)
	sendThumbnail(t, s.host, first, 320, 200)
	expectThumbnails(t, s.owner, thumbnailOf("host-1", first, 320, 200))
	late := s.borrow("controller-guest-2", s.code.Code)
	lateWatcher := s.borrow("controller-guest-4", s.code.Code)
	for _, connection := range []*websocket.Conn{watcher, lateWatcher} {
		if got := receivedThumbnails(t, connection); len(got) != 0 {
			t.Fatalf("a share code controller received %#v while the host does not let it", got)
		}
	}

	// Turned on: both share code controllers get the picture the host has, the owner's nothing new.
	showToShareCodeUsers(t, s.host, true)
	expectThumbnails(t, guest, thumbnailOf("host-1", first, 320, 200))
	expectThumbnails(t, late, thumbnailOf("host-1", first, 320, 200))

	// Off again: they are told at once to drop it; the owner's controller keeps it.
	showToShareCodeUsers(t, s.host, false)
	expectThumbnails(t, guest, cleared)
	expectThumbnails(t, late, cleared)

	// The next picture reaches the owner's controller only.
	s.clock.advance(minHostThumbnailInterval)
	second := testThumbnail(t, 320, 200, 120)
	sendThumbnail(t, s.host, second, 320, 200)
	expectThumbnails(t, s.owner, thumbnailOf("host-1", second, 320, 200))
	if got := receivedThumbnails(t, guest); len(got) != 0 {
		t.Errorf("the share code's controller received %#v while the host does not let it", got)
	}
	if got := receivedThumbnails(t, s.owner); len(got) != 0 {
		t.Errorf("the owner's controller received %#v when the share code setting changed", got)
	}
}

func TestAHostThatLocksItsScreenTakesBackItsThumbnail(t *testing.T) {
	s := newThumbnailTest(t)
	guest := s.borrow("controller-guest", s.code.Code)
	picture := testThumbnail(t, 320, 200, 60)
	sendThumbnailShowingShareCodeUsers(t, s.host, picture, 320, 200, true)
	expectThumbnails(t, s.owner, thumbnailOf("host-1", picture, 320, 200))
	expectThumbnails(t, guest, thumbnailOf("host-1", picture, 320, 200))

	sendHostState(t, s.host, "screenLocked")
	cleared := hostThumbnailNotice{HostInstallationID: "host-1", Cleared: true}
	expectThumbnails(t, s.owner, cleared)
	expectThumbnails(t, guest, cleared)
	// A picture while it reports the lock is not kept, and a controller added meanwhile gets nothing from before.
	s.clock.advance(minHostThumbnailInterval)
	sendThumbnailShowingShareCodeUsers(t, s.host, testThumbnail(t, 320, 200, 90), 320, 200, true)
	late := s.connectGuest("controller-guest-2")
	send(t, late, map[string]any{"type": typeUseShareCode, "code": s.code.Code})
	receiveType[shareCodeAccepted](t, late, typeShareCodeAccepted)
	if got := receivedThumbnails(t, late); len(got) != 0 {
		t.Errorf("a controller added while the host is locked received %#v", got)
	}
	if got := receivedThumbnails(t, s.owner); len(got) != 0 {
		t.Errorf("the owner's controller received %#v while the host is locked", got)
	}
}

func TestAShareCodeControllerStopsGettingThumbnailsWhenTheCodeIsReplaced(t *testing.T) {
	s := newThumbnailTest(t)
	guest := s.borrow("controller-guest", s.code.Code)
	s.createCode(s.host)
	expectRevoked(t, guest, "controller-guest", shareCodeReplacedReason)

	sendThumbnailShowingShareCodeUsers(t, s.host, testThumbnail(t, 320, 200, 60), 320, 200, true)
	receiveType[hostThumbnails](t, s.owner, typeHostThumbnails)
	if got := receivedThumbnails(t, guest); len(got) != 0 {
		t.Errorf("a controller whose share code was replaced received %#v", got)
	}
}

func TestClearingAThumbnailReachesTheControllers(t *testing.T) {
	s := newThumbnailTest(t)
	guest := s.borrow("controller-guest", s.code.Code)
	picture := testThumbnail(t, 320, 200, 60)
	sendThumbnailShowingShareCodeUsers(t, s.host, picture, 320, 200, true)
	expectThumbnails(t, s.owner, thumbnailOf("host-1", picture, 320, 200))
	expectThumbnails(t, guest, thumbnailOf("host-1", picture, 320, 200))

	// The host turned thumbnails off: the controllers drop it at once, and new ones never get it.
	send(t, s.host, map[string]any{"type": typeHostThumbnail, "cleared": true, "showToShareCodeUsers": true})
	cleared := hostThumbnailNotice{HostInstallationID: "host-1", Cleared: true}
	expectThumbnails(t, s.owner, cleared)
	expectThumbnails(t, guest, cleared)
	laptop := s.connect(roleController, "controller-laptop", "MacBook Air",
		s.signIn("owner@example.com", roleController, "controller-laptop", "MacBook Air"))
	if got := receivedThumbnails(t, laptop); len(got) != 0 {
		t.Errorf("a controller registering after the clear received %#v", got)
	}
}

// thumbnailSignaling is a test signaling service whose thumbnail rate limit runs on clock.
func thumbnailSignaling(t *testing.T) (*signaling, *testClock, *httptest.Server) {
	t.Helper()
	s := newTestSignaling(turnConfig{})
	clock := &testClock{now: time.Date(2026, 11, 30, 8, 0, 0, 0, time.UTC)}
	s.thumbnailClock = clock.Now
	server := httptest.NewServer(s.handler())
	t.Cleanup(server.Close)
	return s, clock, server
}

// hostBarrier returns once the Go service has handled what host-1 sent before: its state report with code reaches
// the controller.
func hostBarrier(t *testing.T, host, controller *websocket.Conn, code string) {
	t.Helper()
	sendHostState(t, host, code)
	expectDevicesEventually(t, controller,
		device{Role: roleController, InstallationID: "controller-1", Name: "MacBook", Online: true},
		device{Role: roleHost, InstallationID: "host-1", Name: "Mac mini", Online: true, Status: []string{code}})
}

func TestThumbnailsThatAreTooLargeMalformedOrTooFrequentAreDropped(t *testing.T) {
	_, clock, server := thumbnailSignaling(t)
	host, controller := connectTestDevices(t, server.URL)

	// Noise does not compress: 300 × 300 of it is well over 64 KB.
	noise := image.NewGray(image.Rect(0, 0, 300, 300))
	for i := range noise.Pix {
		noise.Pix[i] = uint8(i * 7919 % 251)
	}
	var large bytes.Buffer
	if err := jpeg.Encode(&large, noise, &jpeg.Options{Quality: 100}); err != nil {
		t.Fatal(err)
	}
	if large.Len() <= maxHostThumbnailBytes {
		t.Fatalf("the large picture is only %d bytes", large.Len())
	}
	sendThumbnail(t, host, base64.StdEncoding.EncodeToString(large.Bytes()), 300, 300)
	sendThumbnail(t, host, "not base64!", 320, 200)
	sendThumbnail(t, host, base64.StdEncoding.EncodeToString([]byte("GIF89a not a JPEG")), 320, 200)
	sendThumbnail(t, host, testThumbnail(t, 320, 200, 10), 640, 400) // its size is not the picture's
	sendThumbnail(t, host, testThumbnail(t, 2048, 20, 10), 2048, 20)
	send(t, host, map[string]any{
		"type": typeHostThumbnail, "imageBase64": testThumbnail(t, 320, 200, 10), "capturedAt": "yesterday",
		"width": 320, "height": 200,
	})

	// None of them closes the host's connection or counts against the rate limit.
	first := testThumbnail(t, 320, 200, 60)
	sendThumbnail(t, host, first, 320, 200)
	expectThumbnails(t, controller, thumbnailOf("host-1", first, 320, 200))

	// A second picture within 20 seconds is dropped; after them, the next one goes through.
	clock.advance(minHostThumbnailInterval - time.Second)
	sendThumbnail(t, host, testThumbnail(t, 320, 200, 120), 320, 200)
	hostBarrier(t, host, controller, "received")
	clock.advance(time.Second)
	third := testThumbnail(t, 320, 200, 200)
	sendThumbnail(t, host, third, 320, 200)
	// Clearing it does not reset the limit either.
	send(t, host, map[string]any{"type": typeHostThumbnail, "cleared": true})
	sendThumbnail(t, host, testThumbnail(t, 320, 200, 240), 320, 200)
	want := []hostThumbnailNotice{thumbnailOf("host-1", third, 320, 200), {HostInstallationID: "host-1", Cleared: true}}
	if got := receivedThumbnails(t, controller); !reflect.DeepEqual(got, want) {
		t.Fatalf("thumbnails = %#v; want only the one 20 seconds after the first, then its clearing", got)
	}
}

func TestAThumbnailFromAControllerClosesWithPolicyViolation(t *testing.T) {
	server := httptest.NewServer(newSignalingHandler())
	t.Cleanup(server.Close)
	_, controller := connectTestDevices(t, server.URL)
	sendThumbnail(t, controller, testThumbnail(t, 320, 200, 60), 320, 200)
	expectClose(t, controller, websocket.StatusPolicyViolation, 5*time.Second)
}

func TestThumbnailsStayInMemoryAndGoWithTheHost(t *testing.T) {
	dir := t.TempDir()
	s, _, server := thumbnailSignaling(t)
	if err := s.loadDeviceRegistry(dir); err != nil {
		t.Fatal(err)
	}
	// Stop signaling first, so no disconnect writes into the directory while it is removed.
	t.Cleanup(func() { s.saveDeviceRegistryOnShutdown() })
	host, controller := connectTestDevices(t, server.URL)
	picture := testThumbnail(t, 320, 200, 60)
	sendThumbnail(t, host, picture, 320, 200)
	expectThumbnails(t, controller, thumbnailOf("host-1", picture, 320, 200))

	// Another registration saves the device registry again: still nothing of the picture on disk.
	second := dialPeer(t, server)
	registerPeer(t, second, typeRegisterController, "controller-2", "MacBook Air")
	receiveType[deviceList](t, second, typeDeviceList)
	expectThumbnails(t, second, thumbnailOf("host-1", picture, 320, 200))
	raw, err := base64.StdEncoding.DecodeString(picture)
	if err != nil {
		t.Fatal(err)
	}
	err = filepath.WalkDir(dir, func(path string, entry os.DirEntry, err error) error {
		if err != nil || entry.IsDir() {
			return err
		}
		data, err := os.ReadFile(path)
		if err != nil {
			return err
		}
		if bytes.Contains(data, []byte(picture)) || bytes.Contains(data, raw[:64]) {
			t.Errorf("%s holds the thumbnail", path)
		}
		return nil
	})
	if err != nil {
		t.Fatal(err)
	}

	// The host goes offline: its thumbnail goes with it, so a controller registering now gets none.
	host.Close(websocket.StatusNormalClosure, "")
	expectDevicesEventually(t, controller,
		device{Role: roleController, InstallationID: "controller-1", Name: "MacBook", Online: true},
		device{Role: roleController, InstallationID: "controller-2", Name: "MacBook Air", Online: true},
		device{Role: roleHost, InstallationID: "host-1", Name: "Mac mini", Online: false})
	third := dialPeer(t, server)
	registerPeer(t, third, typeRegisterController, "controller-3", "iMac")
	if got := receivedThumbnails(t, third); len(got) != 0 {
		t.Errorf("a controller registering after the host went offline received %#v", got)
	}
}

func TestAHostThatRegistersAgainClearsItsOldThumbnail(t *testing.T) {
	_, _, server := thumbnailSignaling(t)
	host, controller := connectTestDevices(t, server.URL)
	picture := testThumbnail(t, 320, 200, 60)
	sendThumbnail(t, host, picture, 320, 200)
	expectThumbnails(t, controller, thumbnailOf("host-1", picture, 320, 200))

	// The new connection replaces the old one at once, without going offline in between.
	replacement := dialPeer(t, server)
	registerPeer(t, replacement, typeRegisterHost, "host-1", "Mac mini")
	expectThumbnails(t, controller, hostThumbnailNotice{HostInstallationID: "host-1", Cleared: true})
	// The new connection's first picture is not held back by the old one's.
	next := testThumbnail(t, 320, 200, 120)
	sendThumbnail(t, replacement, next, 320, 200)
	expectThumbnails(t, controller, thumbnailOf("host-1", next, 320, 200))
}

func TestTheAdminConsoleShowsNoThumbnail(t *testing.T) {
	c := newConsoleTest(t)
	owner := c.signInAdmin()
	host, controller := connectTestDevices(t, c.server.URL)
	picture := testThumbnail(t, 320, 200, 60)
	sendThumbnail(t, host, picture, 320, 200)
	expectThumbnails(t, controller, thumbnailOf("host-1", picture, 320, 200))
	_, page := c.get(owner, "/")
	if strings.Contains(page, picture[:32]) || strings.Contains(page, "imageBase64") {
		t.Fatal("the admin console shows the host's thumbnail")
	}
}

func TestHostThumbnailFixturesDecode(t *testing.T) {
	read := func(name string) any {
		t.Helper()
		data, err := os.ReadFile("../protocol/signaling/" + name)
		if err != nil {
			t.Fatal(err)
		}
		message, err := decodeMessage(data)
		if err != nil {
			t.Fatal(err)
		}
		return message
	}
	thumbnail, ok := read("host-thumbnail.json").(*hostThumbnail)
	if !ok || thumbnail.Cleared || thumbnail.Width != 320 || thumbnail.Height != 200 || thumbnail.CapturedAt != testCapturedAt ||
		!thumbnail.ShowToShareCodeUsers {
		t.Fatalf("decoded %#v", thumbnail)
	}
	if _, err := thumbnail.notice("host-1"); err != nil {
		t.Fatalf("the fixture's picture is not a valid thumbnail: %v", err)
	}
	if cleared, ok := read("host-thumbnail-cleared.json").(*hostThumbnail); !ok || !cleared.Cleared || cleared.ShowToShareCodeUsers {
		t.Fatalf("decoded %#v", cleared)
	}
	if setting, ok := read("host-thumbnail-share-code-users.json").(*hostThumbnail); !ok || setting.Cleared ||
		setting.ImageBase64 != "" || !setting.ShowToShareCodeUsers {
		t.Fatalf("decoded %#v", setting)
	}
	batch, ok := read("host-thumbnails.json").(*hostThumbnails)
	if !ok || len(batch.Thumbnails) != 2 || batch.Thumbnails[0].ImageBase64 != thumbnail.ImageBase64 ||
		!slices.Equal([]bool{batch.Thumbnails[0].Cleared, batch.Thumbnails[1].Cleared}, []bool{false, true}) {
		t.Fatalf("decoded %#v", batch)
	}
}
