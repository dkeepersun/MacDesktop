package main

import (
	"bytes"
	"crypto/tls"
	"crypto/x509"
	"encoding/pem"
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

	certificate, err := loadTLSCertificate(certPath, keyPath)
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
			renewed, err := loadTLSCertificate(certPath, keyPath)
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

func loadTLSCertificate(certPath, keyPath string) (*tls.Certificate, error) {
	certPEM, err := os.ReadFile(certPath)
	if err != nil {
		return nil, fmt.Errorf("load TLS certificate %q: %w", certPath, err)
	}
	keyPEM, err := os.ReadFile(keyPath)
	if err != nil {
		return nil, fmt.Errorf("load TLS private key %q: %w", keyPath, err)
	}

	var leafPEM []byte
	var chain [][]byte
	remaining := bytes.TrimSpace(certPEM)
	for index := 1; ; index++ {
		block, rest := pem.Decode(remaining)
		encoded := remaining[:len(remaining)-len(rest)]
		// pem.Decode can skip a malformed block and return a later one.
		if block == nil || block.Type != "CERTIFICATE" ||
			!bytes.HasPrefix(encoded, []byte("-----BEGIN CERTIFICATE-----")) ||
			bytes.Contains(encoded, []byte("\n-----BEGIN ")) {
			return nil, fmt.Errorf("load TLS certificate %q: chain certificate %d: malformed PEM block", certPath, index)
		}
		if index == 1 {
			leafPEM = encoded
		} else {
			if _, err := x509.ParseCertificate(block.Bytes); err != nil {
				return nil, fmt.Errorf("load TLS certificate %q: chain certificate %d: %w", certPath, index, err)
			}
			chain = append(chain, block.Bytes)
		}
		remaining = bytes.TrimSpace(rest)
		if len(remaining) == 0 {
			break
		}
	}

	certificate, err := tls.X509KeyPair(leafPEM, keyPEM)
	if err != nil {
		return nil, fmt.Errorf("load TLS certificate %q and private key %q: %w", certPath, keyPath, err)
	}
	certificate.Certificate = append(certificate.Certificate, chain...)
	return &certificate, nil
}
