package main

import (
	"bufio"
	"bytes"
	"context"
	"encoding/base64"
	"io"
	"log"
	"net/http"
	"net/http/cookiejar"
	"net/http/httptest"
	"net/url"
	"regexp"
	"strconv"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/coder/websocket"
)

func TestAdminRequiresAccessKey(t *testing.T) {
	const key = "configured:test-key"
	const wrongKey = "configured:test-keY"
	var logs bytes.Buffer
	previousOutput := log.Writer()
	log.SetOutput(&logs)
	t.Cleanup(func() { log.SetOutput(previousOutput) })

	server := httptest.NewServer(newSignalingHandler(key))
	t.Cleanup(server.Close)
	client := *server.Client()
	client.Timeout = 5 * time.Second

	for _, test := range []struct {
		name     string
		username string
		password string
		want     int
	}{
		{name: "missing credentials", want: http.StatusUnauthorized},
		{name: "wrong password", username: "operator", password: wrongKey, want: http.StatusUnauthorized},
		{name: "correct password", username: "operator", password: key, want: http.StatusOK},
		{name: "empty username", password: key, want: http.StatusOK},
	} {
		for _, route := range []struct {
			name string
			path string
		}{
			{name: "page", path: "/"},
			{name: "events", path: "/events"},
		} {
			t.Run(route.name+"/"+test.name, func(t *testing.T) {
				request, err := http.NewRequestWithContext(t.Context(), http.MethodGet, server.URL+route.path, nil)
				if err != nil {
					t.Fatal(err)
				}
				if test.password != "" {
					request.SetBasicAuth(test.username, test.password)
				}
				response, err := client.Do(request)
				if err != nil {
					t.Fatal(err)
				}
				defer response.Body.Close()
				if response.StatusCode != test.want {
					t.Fatalf("GET %s returned %s; want %d", route.path, response.Status, test.want)
				}
				if test.want == http.StatusUnauthorized {
					if challenge := response.Header.Get("WWW-Authenticate"); !strings.HasPrefix(challenge, `Basic realm="`) {
						t.Errorf("expected a Basic challenge; got %q", challenge)
					}
					return
				}
				if route.path == "/events" {
					if contentType := response.Header.Get("Content-Type"); contentType != "text/event-stream" {
						t.Errorf("Content-Type = %q; want text/event-stream", contentType)
					}
					readAdminRevision(t, bufio.NewReader(response.Body))
					return
				}
				body, err := io.ReadAll(response.Body)
				if err != nil {
					t.Fatal(err)
				}
				if !strings.Contains(string(body), "<h1>管理台</h1>") {
					t.Error("authenticated response did not contain the admin page")
				}
			})
		}
	}

	log.SetOutput(previousOutput)
	logsText := logs.String()
	entries := regexp.MustCompile(`(?m)^\d{4}/\d{2}/\d{2} \d{2}:\d{2}:\d{2} .*127\.0\.0\.1:\d+`).FindAllString(logsText, -1)
	if len(entries) != 4 {
		t.Errorf("expected four timestamped rejections with source addresses; found %d", len(entries))
	}
	if strings.Contains(logsText, key) || strings.Contains(logsText, wrongKey) ||
		strings.Contains(logsText, base64.StdEncoding.EncodeToString([]byte("operator:"+wrongKey))) {
		t.Error("admin access logs included credentials")
	}
}

// The admin password a test sets when it reaches the admin console of the full Go service.
const testAdminConsolePassword = "admin password"

var adminClients sync.Map // *httptest.Server → *http.Client signed in to its admin console

// adminClient returns a client signed in to the server's admin console. For the full Go service
// it signs the admin in and, the first time, replaces the initial password, as the console
// requires. The bare signaling handler still uses the access-key gate and needs no sign-in.
func adminClient(t *testing.T, server *httptest.Server) *http.Client {
	t.Helper()
	if client, ok := adminClients.Load(server); ok {
		return client.(*http.Client)
	}
	jar, _ := cookiejar.New(nil)
	client := *server.Client()
	client.Timeout = 5 * time.Second
	client.Jar = jar
	page := func() string {
		response, err := client.Get(server.URL + "/")
		if err != nil {
			t.Fatal(err)
		}
		body, _ := io.ReadAll(response.Body)
		response.Body.Close()
		return string(body)
	}
	submit := func(action string, form url.Values) int {
		request, _ := http.NewRequest(http.MethodPost, server.URL+action, strings.NewReader(form.Encode()))
		request.Header.Set("Content-Type", "application/x-www-form-urlencoded")
		request.Header.Set("Origin", server.URL)
		response, err := client.Do(request)
		if err != nil {
			t.Fatal(err)
		}
		response.Body.Close()
		return response.StatusCode
	}
	if strings.Contains(page(), `action="/admin/login"`) {
		submit("/admin/login", url.Values{"username": {adminUsername}, "password": {initialAdminPassword}})
		body := page()
		if strings.Contains(body, `action="/admin/login"`) {
			submit("/admin/login", url.Values{"username": {adminUsername}, "password": {testAdminConsolePassword}})
			body = page()
		}
		if match := csrfField.FindStringSubmatch(body); match != nil && strings.Contains(body, "先修改 admin 的密码") {
			submit("/admin/password", url.Values{"csrf": {match[1]}, "current": {initialAdminPassword},
				"password": {testAdminConsolePassword}, "confirm": {testAdminConsolePassword}})
		}
		if body := page(); !strings.Contains(body, `action="/admin/logout"`) || strings.Contains(body, "先修改 admin 的密码") {
			t.Fatal("could not sign in to the admin console")
		}
	}
	adminClients.Store(server, &client)
	t.Cleanup(func() { adminClients.Delete(server) })
	return &client
}

func readAdminPage(t *testing.T, server *httptest.Server) string {
	t.Helper()
	response, err := adminClient(t, server).Get(server.URL + "/")
	if err != nil {
		t.Fatal(err)
	}
	defer response.Body.Close()
	if response.StatusCode != http.StatusOK {
		t.Fatalf("GET / returned %s; want 200 OK", response.Status)
	}
	body, err := io.ReadAll(response.Body)
	if err != nil {
		t.Fatal(err)
	}
	return string(body)
}

func expectAdminRow(t *testing.T, page string, cells ...string) {
	t.Helper()
	var pattern strings.Builder
	pattern.WriteString(`<tr>\s*`)
	for _, cell := range cells {
		pattern.WriteString(`<td\b[^>]*>\s*` + regexp.QuoteMeta(cell) + `\s*</td>\s*`)
	}
	// The account console adds columns after these (last seen, actions).
	pattern.WriteString(`(?:<td\b[^>]*>(?:[^<]|<(?:/?(?:form|input|button|span)\b)[^>]*>)*</td>\s*)*</tr>`)
	if !regexp.MustCompile(pattern.String()).MatchString(page) {
		t.Errorf("admin page is missing row %q", cells)
	}
}

func newAdminTestDevices(t *testing.T) (*httptest.Server, *websocket.Conn, *websocket.Conn) {
	t.Helper()
	server := httptest.NewServer(newSignalingHandler(""))
	t.Cleanup(server.Close)
	host, controller := connectTestDevices(t, server.URL)
	return server, host, controller
}

func TestAdminListsRegisteredDevices(t *testing.T) {
	server, host, controller := newAdminTestDevices(t)
	page := readAdminPage(t, server)
	expectAdminRow(t, page, "Mac mini", "主机", "在线")
	expectAdminRow(t, page, "MacBook", "控制端", "在线")

	if err := host.CloseNow(); err != nil {
		t.Fatal(err)
	}
	expectDeviceList(t, controller,
		device{Role: roleController, InstallationID: "controller-1", Name: "MacBook", Online: true},
		device{Role: roleHost, InstallationID: "host-1", Name: "Mac mini", Online: false},
	)
	page = readAdminPage(t, server)
	expectAdminRow(t, page, "Mac mini", "主机", "离线")
	expectAdminRow(t, page, "MacBook", "控制端", "在线")
}

func TestAdminListsCurrentSessions(t *testing.T) {
	server, host, controller := newAdminTestDevices(t)
	before := time.Now().Truncate(time.Millisecond)
	id := startSession(t, host, controller)
	after := time.Now()
	time.Sleep(time.Second)

	rows := adminSessionRows(t, readAdminPage(t, server))
	if len(rows) != 1 {
		t.Fatalf("admin page has %d matching session rows; want 1", len(rows))
	}
	if started := rows[0].startedAt; started.Before(before) || started.After(after) {
		t.Errorf("displayed start time %v is outside the session request [%v, %v]", started, before, after)
	}
	if rows[0].elapsedSeconds < 1 {
		t.Errorf("displayed elapsed time = %d seconds; want at least 1", rows[0].elapsedSeconds)
	}

	ended := sessionEnded{envelope: envelope{Type: typeSessionEnded}, SessionID: id, Reason: reasonPeerEnded}
	send(t, controller, ended)
	expect(t, host, ended)
	page := readAdminPage(t, server)
	if len(adminSessionRows(t, page)) != 0 || !strings.Contains(page, "当前没有会话。") {
		t.Error("admin page still displays a session after it ended")
	}
}

type adminSessionRow struct {
	startedAt      time.Time
	elapsedSeconds int
}

var adminSessionRowPattern = regexp.MustCompile(`<tr>\s*<td>MacBook</td>\s*<td>Mac mini</td>\s*` +
	`<td>\s*<time datetime="([^"]+)" data-started>[^<]+</time>\s*</td>\s*` +
	`<td>\s*<time\b[^>]*>(\d+) 秒</time>\s*</td>\s*</tr>`)

// adminSessionRows reads the current sessions of MacBook with Mac mini: when each started, and for how long.
func adminSessionRows(t *testing.T, page string) []adminSessionRow {
	t.Helper()
	var rows []adminSessionRow
	for _, match := range adminSessionRowPattern.FindAllStringSubmatch(page, -1) {
		started, err := time.Parse(time.RFC3339Nano, match[1])
		if err != nil {
			t.Fatalf("session start %q: %v", match[1], err)
		}
		seconds, err := strconv.Atoi(match[2])
		if err != nil {
			t.Fatal(err)
		}
		rows = append(rows, adminSessionRow{startedAt: started, elapsedSeconds: seconds})
	}
	return rows
}

func TestAdminSessionKeepsItsStartAcrossAnAutomaticReconnect(t *testing.T) {
	server, host, controller := newAdminTestDevices(t)
	original := startSession(t, host, controller)
	rows := adminSessionRows(t, readAdminPage(t, server))
	if len(rows) != 1 {
		t.Fatalf("admin page has %d session rows; want 1", len(rows))
	}
	originalStart := rows[0].startedAt
	time.Sleep(20 * time.Millisecond)

	ended := sessionEnded{envelope: envelope{Type: typeSessionEnded}, SessionID: original, Reason: reasonNetworkInterrupted}
	send(t, controller, ended)
	expect(t, host, ended)
	send(t, controller, sessionRequest{
		envelope: envelope{Type: typeSessionRequest}, HostInstallationID: "host-1", Reconnecting: true,
	})
	replacement := receive[sessionStarted](t, controller)
	expect(t, host, replacement)
	if rows := adminSessionRows(t, readAdminPage(t, server)); len(rows) != 1 || !rows[0].startedAt.Equal(originalStart) {
		t.Fatalf("automatic reconnect shows %+v; want the original start %v", rows, originalStart)
	}

	// After a session that ended normally, even a request marked as a reconnect is a new session,
	// as on the host's menu.
	ended.SessionID, ended.Reason = replacement.SessionID, reasonPeerEnded
	send(t, controller, ended)
	expect(t, host, ended)
	send(t, controller, sessionRequest{
		envelope: envelope{Type: typeSessionRequest}, HostInstallationID: "host-1", Reconnecting: true,
	})
	expect(t, host, receive[sessionStarted](t, controller))
	if rows := adminSessionRows(t, readAdminPage(t, server)); len(rows) != 1 || !rows[0].startedAt.After(originalStart) {
		t.Fatalf("new session shows %+v; want a start after %v", rows, originalStart)
	}
}

func TestConsoleShowsWhenEachSessionStarted(t *testing.T) {
	c := newConsoleTest(t)
	owner := c.signInAdmin()
	host, controller := connectTestDevices(t, c.server.URL)
	before := time.Now().Truncate(time.Millisecond)
	startSession(t, host, controller)
	after := time.Now()

	_, page := c.get(owner, "/")
	if !strings.Contains(page, `<th scope="col">开始时间</th>`) {
		t.Fatal("the session table has no start time column")
	}
	rows := adminSessionRows(t, page)
	if len(rows) != 1 || rows[0].startedAt.Before(before) || rows[0].startedAt.After(after) {
		t.Fatalf("console sessions = %+v; want one that started in [%v, %v]", rows, before, after)
	}
}

func openAdminUpdates(t *testing.T, server *httptest.Server) *bufio.Reader {
	t.Helper()
	ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
	t.Cleanup(cancel)
	request, err := http.NewRequestWithContext(ctx, http.MethodGet, server.URL+"/events", nil)
	if err != nil {
		t.Fatal(err)
	}
	response, err := adminClient(t, server).Do(request)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { response.Body.Close() })
	if response.StatusCode != http.StatusOK || response.Header.Get("Content-Type") != "text/event-stream" {
		t.Fatalf("GET /events returned %s (%s); want an SSE stream", response.Status, response.Header.Get("Content-Type"))
	}
	return bufio.NewReader(response.Body)
}

func readAdminRevision(t *testing.T, stream *bufio.Reader) string {
	t.Helper()
	line, err := stream.ReadString('\n')
	if err != nil {
		t.Fatalf("read SSE update: %v", err)
	}
	data, ok := strings.CutPrefix(strings.TrimSpace(line), "data: ")
	end, err := stream.ReadString('\n')
	if !ok || data == "" || err != nil || end != "\n" {
		t.Fatalf("invalid SSE update: %q %q (%v)", line, end, err)
	}
	return data
}

func expectAdminUpdate(t *testing.T, server *httptest.Server, stream *bufio.Reader, revision string) (string, string) {
	t.Helper()
	next := readAdminRevision(t, stream)
	if next == revision {
		t.Fatalf("expected a new SSE revision after %q", revision)
	}
	page := readAdminPage(t, server)
	return next, page
}

func TestAdminUpdatesOnDeviceAndSessionChanges(t *testing.T) {
	server := httptest.NewServer(newSignalingHandler(""))
	t.Cleanup(server.Close)
	host := dialPeer(t, server)
	controller := dialPeer(t, server)
	stream := openAdminUpdates(t, server)
	revision := readAdminRevision(t, stream)

	registerPeer(t, controller, typeRegisterController, "controller-1", "MacBook")
	revision, page := expectAdminUpdate(t, server, stream, revision)
	expectAdminRow(t, page, "MacBook", "控制端", "在线")
	controllerDevice := device{Role: roleController, InstallationID: "controller-1", Name: "MacBook", Online: true}
	expectDeviceList(t, controller, controllerDevice)

	registerPeer(t, host, typeRegisterHost, "host-1", "Mac mini")
	revision, page = expectAdminUpdate(t, server, stream, revision)
	expectAdminRow(t, page, "Mac mini", "主机", "在线")
	hostDevice := device{Role: roleHost, InstallationID: "host-1", Name: "Mac mini", Online: true}
	expectDeviceList(t, controller, controllerDevice, hostDevice)

	id := startSession(t, host, controller)
	revision, page = expectAdminUpdate(t, server, stream, revision)
	if strings.Contains(page, "当前没有会话。") || !strings.Contains(page, "<time ") {
		t.Error("session start update did not show an active session")
	}

	ended := sessionEnded{envelope: envelope{Type: typeSessionEnded}, SessionID: id, Reason: reasonPeerEnded}
	send(t, controller, ended)
	expect(t, host, ended)
	revision, page = expectAdminUpdate(t, server, stream, revision)
	if !strings.Contains(page, "当前没有会话。") {
		t.Error("session end update did not remove the session")
	}

	startSession(t, host, controller)
	revision, _ = expectAdminUpdate(t, server, stream, revision)
	if err := host.CloseNow(); err != nil {
		t.Fatal(err)
	}
	revision, page = expectAdminUpdate(t, server, stream, revision)
	expectAdminRow(t, page, "Mac mini", "主机", "离线")
	if !strings.Contains(page, "当前没有会话。") {
		t.Error("host disconnect update did not remove its session")
	}

	if err := controller.CloseNow(); err != nil {
		t.Fatal(err)
	}
	_, page = expectAdminUpdate(t, server, stream, revision)
	expectAdminRow(t, page, "MacBook", "控制端", "离线")
}

func TestAdminUpdateAfterServiceRestart(t *testing.T) {
	configureTestRegistry(t)
	oldService := startRegistryTestServer(t)
	host, controller := connectTestDevices(t, oldService.URL)
	startSession(t, host, controller)
	oldPage := readAdminPage(t, oldService)
	expectAdminRow(t, oldPage, "Mac mini", "主机", "在线")
	expectAdminRow(t, oldPage, "MacBook", "控制端", "在线")
	sessionPair := regexp.MustCompile(`<td>MacBook</td>\s*<td>Mac mini</td>`)
	if !sessionPair.MatchString(oldPage) {
		t.Fatal("admin did not show the active session before restart")
	}

	newService := startRegistryTestServer(t)
	stream := openAdminUpdates(t, newService)
	newRevision := readAdminRevision(t, stream)
	newPage := readAdminPage(t, newService)
	expectAdminRow(t, newPage, "Mac mini", "主机", "离线")
	expectAdminRow(t, newPage, "MacBook", "控制端", "离线")
	if sessionPair.MatchString(newPage) || !strings.Contains(newPage, "当前没有会话。") {
		t.Error("admin did not clear the active session after restart")
	}
	// A page and its initial SSE event share a revision unless the state changed.
	if !strings.Contains(newPage, `data-revision="`+newRevision+`"`) {
		t.Fatal("the page and the SSE stream of the same service disagree")
	}
	if strings.Contains(oldPage, `data-revision="`+newRevision+`"`) {
		t.Fatal("a browser reconnecting to a restarted service would keep its old page")
	}
	returningHost := dialPeer(t, newService)
	registerPeer(t, returningHost, typeRegisterHost, "host-1", "Mac mini")
	_, page := expectAdminUpdate(t, newService, stream, newRevision)
	expectAdminRow(t, page, "Mac mini", "主机", "在线")
	expectAdminRow(t, page, "MacBook", "控制端", "离线")
}
