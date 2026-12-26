package main

import (
	"context"
	"errors"
	"flag"
	"fmt"
	"log"
	"net"
	"net/http"
	"os"
	"os/signal"
	"syscall"
	"time"
)

// Set by the release packaging with -ldflags "-X main.version=... -X main.build=...".
var (
	version = "dev"
	build   = "unknown"
)

func main() {
	// Before anything logs: no line in the journal names a visitor's address (journal.go).
	logToJournal(os.Stderr)
	address := flag.String("listen", ":8080", "HTTP or HTTPS listen address")
	showVersion := flag.Bool("version", false, "print the version and build number, then exit")
	flag.Parse()
	if *showVersion {
		fmt.Printf("%s (%s)\n", version, build)
		return
	}

	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()

	turn, err := loadTURNConfig()
	if err != nil {
		log.Fatal(err)
	}
	server, err := newSignalingServer(turn)
	if err != nil {
		log.Fatal(err)
	}
	listener, err := net.Listen("tcp", *address)
	if err != nil {
		log.Fatal(err)
	}
	events := server.signaling.events
	recordServiceStarted(events)
	relayDone := server.startRelayTraffic(ctx)
	served := make(chan error, 1)
	go func() { served <- serveSignaling(server, listener) }()
	select {
	case err := <-served:
		recordServiceStopped(events, false)
		events.close()
		log.Fatal(err)
	case <-ctx.Done():
		stop()
		<-relayDone
		recordServiceStopped(events, true)
		saveErr := server.signaling.saveDeviceRegistryOnShutdown()
		closeErr := server.Close()
		events.close()
		serveErr := <-served
		if errors.Is(serveErr, http.ErrServerClosed) {
			serveErr = nil
		}
		if err := errors.Join(saveErr, closeErr, serveErr); err != nil {
			log.Fatal(err)
		}
	}
}

func recordServiceStarted(events *eventLog) {
	events.record(event{Type: eventServiceStarted, Reason: "版本 " + serviceVersion()})
}

// recordServiceStopped records the Go service stopping, asked to or because it could not serve.
func recordServiceStopped(events *eventLog, asked bool) {
	if asked {
		events.record(event{Type: eventServiceStopped, Reason: "收到停止信号"})
	} else {
		events.record(event{Type: eventServiceStopped, Result: resultFailed, Reason: "没能继续提供服务"})
	}
}

type signalingServer struct {
	*http.Server
	signaling *signaling
	accounts  *accountStore
}

func newSignalingServer(turn turnConfig) (*signalingServer, error) {
	tlsConfig, certificateExpiry, err := loadTLSConfig()
	if err != nil {
		return nil, err
	}
	minimumVersion, err := loadVersionRequirement()
	if err != nil {
		return nil, err
	}
	signaling := newSignaling(turn)
	signaling.minimumVersion = minimumVersion
	accounts := newMemoryAccountStore()
	if dir := os.Getenv("MAC_DESKTOP_DATA_DIR"); dir != "" {
		if err := signaling.loadDeviceRegistry(dir); err != nil {
			return nil, err
		}
		if accounts, err = openAccountStore(dir); err != nil {
			return nil, err
		}
	}
	signaling.accounts = accounts
	signaling.shareCodes = accounts
	// coturn's usage lines (DKS-514); deploy/mac-desktop.service sets the directory.
	if logDir := os.Getenv("MAC_DESKTOP_TURN_LOG_DIR"); logDir != "" {
		signaling.relayTraffic = openRelayTraffic(os.Getenv("MAC_DESKTOP_DATA_DIR"), logDir, time.Now)
	}
	handler := http.NewServeMux()
	signaling.events = newEventLog(os.Getenv("MAC_DESKTOP_DATA_DIR"))
	signaling.events.alerted = signaling.notifyAdminOfAlert
	handler.Handle("/api/accounts/", newAccountsHandler(accounts, signaling.events))
	console := newAdminConsole(signaling, accounts)
	console.certificateExpiry = certificateExpiry
	console.register(handler)
	handler.Handle("/", signaling.handler())
	return &signalingServer{
		Server: &http.Server{
			Handler:           handler,
			ReadHeaderTimeout: 5 * time.Second,
			ReadTimeout:       15 * time.Second,
			IdleTimeout:       2 * time.Minute,
			WriteTimeout:      0, // SSE and CSV exports can take arbitrarily long.
			TLSConfig:         tlsConfig,
			// The standard logger, which logToJournal sends to the journal without addresses: a failed TLS
			// handshake, a panic in a handler and an HTTP/2 error name the visitor's address (DKS-647).
			ErrorLog: log.Default(),
		},
		signaling: signaling,
		accounts:  accounts,
	}, nil
}

// startRelayTraffic reads coturn's usage lines until ctx ends; the returned channel closes once it stopped.
func (server *signalingServer) startRelayTraffic(ctx context.Context) <-chan struct{} {
	done := make(chan struct{})
	traffic := server.signaling.relayTraffic
	if traffic == nil {
		close(done)
		return done
	}
	go func() {
		defer close(done)
		traffic.run(ctx, relayPollInterval, server.signaling.attributeRelayUsage)
	}()
	return done
}

func serveSignaling(server *signalingServer, listener net.Listener) error {
	if server.TLSConfig != nil {
		logListeningAddress("signaling listening on https://%s", listener.Addr())
		return server.ServeTLS(listener, "", "")
	}
	logListeningAddress("signaling listening on http://%s", listener.Addr())
	return server.Serve(listener)
}
