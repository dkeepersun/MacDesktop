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
	address := flag.String("listen", ":8080", "HTTP listen address")
	flag.Parse()

	turn, err := loadTURNConfig()
	if err != nil {
		log.Fatal(err)
	}
	listener, err := net.Listen("tcp", *address)
	if err != nil {
		log.Fatal(err)
	}
	server := &http.Server{
		Handler:           newSignalingHandlerWithTURN(turn, os.Getenv("MAC_DESKTOP_ACCESS_KEY")),
		ReadHeaderTimeout: 5 * time.Second,
	}
	log.Printf("signaling listening on %s", listener.Addr())
	log.Fatal(server.Serve(listener))
}
