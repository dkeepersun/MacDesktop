package main

import (
	"flag"
	"log"
	"net"
	"net/http"
	"os"
	"time"
)

func main() {
	address := flag.String("listen", ":8080", "HTTP or HTTPS listen address")
	flag.Parse()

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
	log.Fatal(serveSignaling(server, listener))
}

func newSignalingServer(turn turnConfig) (*http.Server, error) {
	tlsConfig, err := loadTLSConfig()
	if err != nil {
		return nil, err
	}
	signaling := newSignaling(turn, os.Getenv("MAC_DESKTOP_ACCESS_KEY"))
	if dir := os.Getenv("MAC_DESKTOP_DATA_DIR"); dir != "" {
		if err := signaling.loadDeviceRegistry(dir); err != nil {
			return nil, err
		}
	}
	return &http.Server{
		Handler:           signaling.handler(),
		ReadHeaderTimeout: 5 * time.Second,
		TLSConfig:         tlsConfig,
	}, nil
}

func serveSignaling(server *http.Server, listener net.Listener) error {
	if server.TLSConfig != nil {
		log.Printf("signaling listening on https://%s", listener.Addr())
		return server.ServeTLS(listener, "", "")
	}
	log.Printf("signaling listening on http://%s", listener.Addr())
	return server.Serve(listener)
}
