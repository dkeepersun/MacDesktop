package main

import (
	"context"
	"errors"
	"flag"
	"log"
	"net"
	"net/http"
	"os"
	"os/signal"
	"syscall"
	"time"
)

func main() {
	address := flag.String("listen", ":8080", "HTTP or HTTPS listen address")
	flag.Parse()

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
	served := make(chan error, 1)
	go func() { served <- serveSignaling(server, listener) }()
	select {
	case err := <-served:
		log.Fatal(err)
	case <-ctx.Done():
		stop()
		saveErr := server.signaling.saveDeviceRegistryOnShutdown()
		closeErr := server.Close()
		serveErr := <-served
		if errors.Is(serveErr, http.ErrServerClosed) {
			serveErr = nil
		}
		if err := errors.Join(saveErr, closeErr, serveErr); err != nil {
			log.Fatal(err)
		}
	}
}

type signalingServer struct {
	*http.Server
	signaling *signaling
	accounts  *accountStore
}

func newSignalingServer(turn turnConfig) (*signalingServer, error) {
	tlsConfig, err := loadTLSConfig()
	if err != nil {
		return nil, err
	}
	minimumVersion, err := loadVersionRequirement()
	if err != nil {
		return nil, err
	}
	signaling := newSignaling(turn, os.Getenv("MAC_DESKTOP_ACCESS_KEY"))
	signaling.minimumVersion = minimumVersion
	accounts := newMemoryAccountStore()
	accounts.setupCode = os.Getenv("MAC_DESKTOP_ACCESS_KEY")
	if dir := os.Getenv("MAC_DESKTOP_DATA_DIR"); dir != "" {
		if err := signaling.loadDeviceRegistry(dir); err != nil {
			return nil, err
		}
		if accounts, err = openAccountStore(dir); err != nil {
			return nil, err
		}
	}
	signaling.accounts = accounts
	handler := http.NewServeMux()
	handler.Handle("/api/accounts/", newAccountsHandler(accounts))
	newAdminConsole(signaling, accounts).register(handler)
	handler.Handle("/", signaling.handler())
	return &signalingServer{
		Server: &http.Server{
			Handler:           handler,
			ReadHeaderTimeout: 5 * time.Second,
			TLSConfig:         tlsConfig,
		},
		signaling: signaling,
		accounts:  accounts,
	}, nil
}

func serveSignaling(server *signalingServer, listener net.Listener) error {
	if server.TLSConfig != nil {
		log.Printf("signaling listening on https://%s", listener.Addr())
		return server.ServeTLS(listener, "", "")
	}
	log.Printf("signaling listening on http://%s", listener.Addr())
	return server.Serve(listener)
}
