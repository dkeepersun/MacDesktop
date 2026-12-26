package main

import (
	"bufio"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"testing"
	"time"
)

func TestSignalingHTTPTimeouts(t *testing.T) {
	configureTestRegistry(t)
	server, err := newSignalingServer(turnConfig{})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(server.signaling.events.close)

	if got := server.ReadTimeout; got != 15*time.Second {
		t.Errorf("HTTP request read timeout = %s; want 15s", got)
	}
	if got := server.IdleTimeout; got != 2*time.Minute {
		t.Errorf("HTTP keep-alive idle timeout = %s; want 2m", got)
	}
	if got := server.WriteTimeout; got != 0 {
		t.Errorf("HTTP response write timeout = %s; want 0 for SSE and CSV", got)
	}

	// Observe the production listener with scaled timeouts to keep the test short.
	server.ReadTimeout /= 10
	server.IdleTimeout /= 120
	listener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	served := make(chan error, 1)
	go func() { served <- serveSignaling(server, listener) }()
	t.Cleanup(func() {
		server.Close()
		if err := <-served; !errors.Is(err, http.ErrServerClosed) {
			t.Errorf("serve HTTP: %v", err)
		}
	})

	dial := func(t *testing.T) (net.Conn, *bufio.Reader) {
		t.Helper()
		connection, err := net.Dial("tcp", listener.Addr().String())
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { connection.Close() })
		if err := connection.SetDeadline(time.Now().Add(5 * time.Second)); err != nil {
			t.Fatal(err)
		}
		return connection, bufio.NewReader(connection)
	}

	t.Run("unfinished login body", func(t *testing.T) {
		connection, reader := dial(t)
		_, err := fmt.Fprintf(connection, "POST /api/accounts/login HTTP/1.1\r\nHost: %s\r\nContent-Type: application/json\r\nContent-Length: 100\r\n\r\n{", listener.Addr())
		if err != nil {
			t.Fatal(err)
		}
		response, err := http.ReadResponse(reader, nil)
		if err != nil {
			t.Fatalf("read error response for timed out login: %v", err)
		}
		defer response.Body.Close()
		if response.StatusCode != http.StatusBadRequest {
			t.Fatalf("timed out login returned %s; want 400", response.Status)
		}
	})

	t.Run("idle keep-alive", func(t *testing.T) {
		connection, reader := dial(t)
		if _, err := fmt.Fprintf(connection, "GET / HTTP/1.1\r\nHost: %s\r\n\r\n", listener.Addr()); err != nil {
			t.Fatal(err)
		}
		response, err := http.ReadResponse(reader, nil)
		if err != nil {
			t.Fatal(err)
		}
		defer response.Body.Close()
		if response.StatusCode != http.StatusOK || response.Close {
			t.Fatalf("GET / returned %s, connection close = %t; want a keep-alive response", response.Status, response.Close)
		}
		if _, err := io.Copy(io.Discard, response.Body); err != nil {
			t.Fatal(err)
		}
		if _, err := reader.ReadByte(); err != io.EOF {
			t.Fatalf("idle peer did not close the TCP connection: %v", err)
		}
	})
}
