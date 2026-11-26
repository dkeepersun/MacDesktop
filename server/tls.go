package main

import (
	"crypto/tls"
	"crypto/x509"
	"errors"
	"fmt"
	"log"
	"os"
	"sync"
)

func loadTLSConfig() (*tls.Config, error) {
	certPath := os.Getenv("TLS_CERT_FILE")
	keyPath := os.Getenv("TLS_KEY_FILE")
	if certPath == "" && keyPath == "" {
		return nil, nil
	}
	if certPath == "" || keyPath == "" {
		return nil, errors.New("TLS_CERT_FILE and TLS_KEY_FILE must be configured together")
	}

	loadCertificate := func() (*tls.Certificate, error) {
		certificate, err := tls.LoadX509KeyPair(certPath, keyPath)
		if err != nil {
			return nil, fmt.Errorf("load TLS certificate %q and private key %q: %w", certPath, keyPath, err)
		}
		// LoadX509KeyPair verifies the leaf. Clients also parse the rest of the chain.
		for index, der := range certificate.Certificate[1:] {
			if _, err := x509.ParseCertificate(der); err != nil {
				return nil, fmt.Errorf("load TLS certificate %q: chain certificate %d: %w", certPath, index+2, err)
			}
		}
		return &certificate, nil
	}
	certificate, err := loadCertificate()
	if err != nil {
		return nil, err
	}

	var mu sync.Mutex
	var lastError string
	return &tls.Config{
		// A resumed TLS session can skip certificate selection.
		SessionTicketsDisabled: true,
		GetCertificate: func(*tls.ClientHelloInfo) (*tls.Certificate, error) {
			mu.Lock()
			defer mu.Unlock()

			// A renewal can replace the files separately. Keep serving the last
			// matching pair until both new files are readable and match.
			renewed, err := loadCertificate()
			if err == nil {
				certificate = renewed
				lastError = ""
			} else if reason := err.Error(); reason != lastError {
				log.Printf("TLS certificate reload failed; keeping the previous certificate: %s", reason)
				lastError = reason
			}
			return certificate, nil
		},
	}, nil
}
