package main

import (
	"crypto/tls"
	"go/ast"
	"go/parser"
	"go/token"
	"log"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strings"
	"sync"
	"testing"
	"time"
)

// visitorAddressPattern finds an IPv4 or bracketed IPv6 address with a port, the way the standard
// library prints a connection's remote address. DKS-255's acceptance check runs the IPv4 half of it
// over the journal on EC2.
var visitorAddressPattern = regexp.MustCompile(`([0-9]{1,3}\.){3}[0-9]{1,3}:[0-9]+|\[[0-9A-Fa-f:.%\w]*\]:[0-9]+`)

// captureJournal sends the standard logger through logToJournal, as main does, into a buffer the test reads.
func captureJournal(t *testing.T) func() string {
	t.Helper()
	var mu sync.Mutex
	var logs strings.Builder
	previous := log.Writer()
	logToJournal(writerFunc(func(p []byte) (int, error) {
		mu.Lock()
		defer mu.Unlock()
		return logs.Write(p)
	}))
	t.Cleanup(func() { log.SetOutput(previous) })
	return func() string {
		mu.Lock()
		defer mu.Unlock()
		return logs.String()
	}
}

func waitForLog(t *testing.T, logs func() string, want string) string {
	t.Helper()
	deadline := time.Now().Add(5 * time.Second)
	for !strings.Contains(logs(), want) {
		if time.Now().After(deadline) {
			t.Fatalf("no %q in the log:\n%s", want, logs())
		}
		time.Sleep(10 * time.Millisecond)
	}
	return logs()
}

// assertNoVisitorAddress fails if a line names a connection's address. The line saying where the Go
// service itself listens is the only one allowed an address: it is not a visitor's.
func assertNoVisitorAddress(t *testing.T, logs string, visitor net.Addr) {
	t.Helper()
	host, port, _ := net.SplitHostPort(visitor.String())
	for line := range strings.Lines(logs) {
		if strings.Contains(line, "signaling listening on ") {
			continue
		}
		if visitorAddressPattern.MatchString(line) || strings.Contains(line, host) || strings.Contains(line, ":"+port) {
			t.Errorf("the log names the visitor's address %s: %q", visitor, line)
		}
	}
}

func TestTLSHandshakeErrorIsLoggedWithoutTheVisitorAddress(t *testing.T) {
	cert, key := selfSignedKeyPair(t, 1)
	configureTLSFiles(t, cert, key)
	logs := captureJournal(t)
	address := startGoService(t)

	// A client that does not trust the certificate gives up on the handshake, as scanners on EC2 do.
	connection, err := net.Dial("tcp", address)
	if err != nil {
		t.Fatal(err)
	}
	defer connection.Close()
	if err := tls.Client(connection, &tls.Config{ServerName: "localhost"}).Handshake(); err == nil {
		t.Fatal("a handshake with an untrusted certificate succeeded")
	}
	assertNoVisitorAddress(t, waitForLog(t, logs, "TLS handshake error"), connection.LocalAddr())
}

func TestPanicServingIsLoggedWithoutTheVisitorAddress(t *testing.T) {
	t.Setenv("TLS_CERT_FILE", "")
	t.Setenv("TLS_KEY_FILE", "")
	t.Setenv("TLS_TRUST_ROOTS_FILE", "")
	t.Setenv("MAC_DESKTOP_DATA_DIR", "")
	logs := captureJournal(t)
	server, err := newSignalingServer(turnConfig{})
	if err != nil {
		t.Fatal(err)
	}
	server.Handler = http.HandlerFunc(func(http.ResponseWriter, *http.Request) { panic("handler failed") })
	listener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	go serveSignaling(server, listener)
	t.Cleanup(func() { server.Close() })

	connection, err := net.Dial("tcp", listener.Addr().String())
	if err != nil {
		t.Fatal(err)
	}
	defer connection.Close()
	if _, err := connection.Write([]byte("GET / HTTP/1.1\r\nHost: test\r\n\r\n")); err != nil {
		t.Fatal(err)
	}
	assertNoVisitorAddress(t, waitForLog(t, logs, "handler failed"), connection.LocalAddr())
}

func TestRedactAddresses(t *testing.T) {
	for _, test := range []struct{ line, want string }{
		{"http: TLS handshake error from 203.0.113.7:51234: remote error: tls: bad certificate",
			"http: TLS handshake error from <address>: remote error: tls: bad certificate"},
		{"http: TLS handshake error from [2001:db8::7]:51234: EOF", "http: TLS handshake error from <address>: EOF"},
		{"from [fe80::1%en0]:8080 and [::ffff:203.0.113.7]:5", "from <address> and <address>"},
		{"write tcp 10.0.0.10:9443->198.51.100.2:60000: write: broken pipe",
			"write tcp <address>-><address>: write: broken pipe"},
		{"http2: server connection error from 2001:db8::7: x", "http2: server connection error from <address>: x"},
		{"bare 203.0.113.7 and ::ffff:203.0.113.7.", "bare <address> and <address>."},
		{"address:203.0.113.7 address:2001:db8::/64 dead:198.51.100.2:5", "address:<address> address:<address>/64 dead:<address>"},
		// The Go service's own listening address names no visitor; the installers read its port back.
		{"signaling listening on https://[::]:9443", "signaling listening on https://[::]:9443"},
		{"signaling listening on http://0.0.0.0:8080", "signaling listening on http://0.0.0.0:8080"},
		// Times, versions and identifiers that only look like addresses stay as they are.
		{"2026/12/04 12:34:56 relay traffic: saved at 12:34:56.789 +0000 UTC", "2026/12/04 12:34:56 relay traffic: saved at 12:34:56.789 +0000 UTC"},
		{"App 0.2.1 on macOS 15.1.1, host 6F9619FF-8B86-D011-B42D-00C04FC964FF", "App 0.2.1 on macOS 15.1.1, host 6F9619FF-8B86-D011-B42D-00C04FC964FF"},
		{"fingerprint ab:cd:ef:01:23:45", "fingerprint ab:cd:ef:01:23:45"},
	} {
		if got := string(redactAddresses([]byte(test.line))); got != test.want {
			t.Errorf("redactAddresses(%q)\n got %q\nwant %q", test.line, got, test.want)
		}
	}
}

// A client chooses some of what is logged, such as an unknown message type; a long run that looks like
// part of an address must not make logging it slow.
func TestRedactAddressesTakesLinearTime(t *testing.T) {
	line := "ignored unknown signaling message type \"" + strings.Repeat(":", 1<<20) + "203.0.113.7\""
	started := time.Now()
	got := string(redactAddresses([]byte(line)))
	if elapsed := time.Since(started); elapsed > 2*time.Second {
		t.Fatalf("redacting a 1 MiB line took %v", elapsed)
	}
	if want := strings.Replace(line, "203.0.113.7", addressPlaceholder, 1); got != want {
		t.Fatal("the IPv4 address after a long run of colons was not redacted")
	}
}

// Every log call in the Go service is checked here, so a later change cannot bring the visitor's
// address back into the journal (DKS-647). The admin console's event log records where a device
// connects from on purpose; it is not written with these calls.
func TestServiceLogsNeverNameTheVisitorAddress(t *testing.T) {
	files, err := filepath.Glob("*.go")
	if err != nil {
		t.Fatal(err)
	}
	set := token.NewFileSet()
	checked := 0
	for _, name := range files {
		if strings.HasSuffix(name, "_test.go") {
			continue
		}
		source, err := os.ReadFile(name)
		if err != nil {
			t.Fatal(err)
		}
		file, err := parser.ParseFile(set, name, source, 0)
		if err != nil {
			t.Fatal(err)
		}
		for _, finding := range logCallsNamingAnAddress(set, file) {
			t.Errorf("%s logs a visitor's address", finding)
		}
		checked++
	}
	if checked == 0 {
		t.Fatal("found no source files to check")
	}
}

// The check itself finds each way an address reaches a log call.
func TestLogCallCheckFindsAddresses(t *testing.T) {
	const source = `package main
func f(r *http.Request, p *peer, c net.Conn, logger *log.Logger) {
	log.Printf("from %s", r.RemoteAddr)
	logger.Println(c.RemoteAddr())
	log.Fatalf("%v", p.address)
	logEventProblem("%v", p.source)
	fmt.Fprintf(os.Stderr, "%s", clientAddress(r))
	log.Print(sourceAddress(r).IP)
	log.Printf("installation %q", p.id.installationID)
	fmt.Fprintf(w, "%s", p.source)
	logListeningAddress("%s", r.RemoteAddr)
	println(p.address)
}`
	set := token.NewFileSet()
	file, err := parser.ParseFile(set, "example.go", source, 0)
	if err != nil {
		t.Fatal(err)
	}
	var lines []int
	for _, finding := range logCallsNamingAnAddress(set, file) {
		lines = append(lines, finding.Line)
	}
	if want := []int{3, 4, 5, 6, 7, 8, 11, 12}; !slices.Equal(lines, want) {
		t.Fatalf("found log calls naming an address on lines %v; want %v", lines, want)
	}
}

var (
	// Functions that write a log line. logListeningAddress is not redacted, so it above all must not get one.
	logFunctions = map[string]bool{
		"Print": true, "Printf": true, "Println": true, "Fatal": true, "Fatalf": true, "Fatalln": true,
		"Panic": true, "Panicf": true, "Panicln": true, "Output": true, "logEventProblem": true,
		"logListeningAddress": true, "Fprint": true, "Fprintf": true, "Fprintln": true,
		"print": true, "println": true,
	}
	// Where a connection's address is kept: net/http and net, and the peer's fields in signaling.go.
	addressFields    = map[string]bool{"RemoteAddr": true, "remoteAddr": true, "address": true, "source": true}
	addressFunctions = map[string]bool{"clientAddress": true, "sourceAddress": true}
)

func logCallsNamingAnAddress(set *token.FileSet, file *ast.File) []token.Position {
	var findings []token.Position
	ast.Inspect(file, func(node ast.Node) bool {
		call, ok := node.(*ast.CallExpr)
		if !ok || !logFunctions[calledName(call.Fun)] {
			return true
		}
		// fmt.Fprint* is a log line only on stderr or stdout; to an http.ResponseWriter it is a page.
		if strings.HasPrefix(calledName(call.Fun), "Fprint") && !writesToStandardStreams(call) {
			return true
		}
		for _, argument := range call.Args {
			named := false
			ast.Inspect(argument, func(node ast.Node) bool {
				switch node := node.(type) {
				case *ast.SelectorExpr:
					named = named || addressFields[node.Sel.Name]
				case *ast.CallExpr:
					named = named || addressFunctions[calledName(node.Fun)]
				}
				return !named
			})
			if named {
				findings = append(findings, set.Position(call.Pos()))
				break
			}
		}
		return true
	})
	return findings
}

func writesToStandardStreams(call *ast.CallExpr) bool {
	if len(call.Args) == 0 {
		return false
	}
	stream, ok := call.Args[0].(*ast.SelectorExpr)
	return ok && (stream.Sel.Name == "Stderr" || stream.Sel.Name == "Stdout")
}

func calledName(function ast.Expr) string {
	switch function := function.(type) {
	case *ast.Ident:
		return function.Name
	case *ast.SelectorExpr:
		return function.Sel.Name
	}
	return ""
}
