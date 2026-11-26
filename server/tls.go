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
	"time"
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

			// A renewal can replace the files separately. Publish the new pair
			// only after loading and validating both files.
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
	var chain []*x509.Certificate
	remaining := bytes.TrimSpace(certPEM)
	for index := 1; ; index++ {
		block, rest := pem.Decode(remaining)
		consumedPEM := remaining[:len(remaining)-len(rest)]
		// pem.Decode can skip a malformed block and return a later one.
		if block == nil || block.Type != "CERTIFICATE" ||
			!bytes.HasPrefix(consumedPEM, []byte("-----BEGIN CERTIFICATE-----")) ||
			bytes.Contains(consumedPEM, []byte("\n-----BEGIN ")) {
			return nil, fmt.Errorf("load TLS certificate %q: chain certificate %d: malformed PEM block", certPath, index)
		}
		if index == 1 {
			leafPEM = consumedPEM
		}
		parsed, err := x509.ParseCertificate(block.Bytes)
		if err != nil {
			return nil, fmt.Errorf("load TLS certificate %q: chain certificate %d: %w", certPath, index, err)
		}
		chain = append(chain, parsed)
		remaining = bytes.TrimSpace(rest)
		if len(remaining) == 0 {
			break
		}
	}

	certificate, err := tls.X509KeyPair(leafPEM, keyPEM)
	if err != nil {
		return nil, fmt.Errorf("load TLS certificate %q and private key %q: %w", certPath, keyPath, err)
	}
	for index, issuer := range chain[1:] {
		child := chain[index]
		if !bytes.Equal(child.RawIssuer, issuer.RawSubject) {
			return nil, fmt.Errorf("load TLS certificate %q: chain certificate %d: issuer does not match subject of certificate %d", certPath, index+1, index+2)
		}
		if err := child.CheckSignatureFrom(issuer); err != nil {
			return nil, fmt.Errorf("load TLS certificate %q: chain certificate %d: cannot verify signature from certificate %d: %w", certPath, index+1, index+2, err)
		}
		certificate.Certificate = append(certificate.Certificate, issuer.Raw)
	}

	last := chain[len(chain)-1]
	// An omitted issuer may have the same name after a CA key rollover.
	hasDifferentIssuerKey := len(last.AuthorityKeyId) > 0 && len(last.SubjectKeyId) > 0 &&
		!bytes.Equal(last.AuthorityKeyId, last.SubjectKeyId)
	if bytes.Equal(last.RawIssuer, last.RawSubject) && !hasDifferentIssuerKey {
		if err := last.CheckSignature(last.SignatureAlgorithm, last.RawTBSCertificate, last.Signature); err != nil {
			return nil, fmt.Errorf("load TLS certificate %q: chain certificate %d: invalid self-signature: %w", certPath, len(chain), err)
		}
	}

	leaf := chain[0]
	now := time.Now()
	var reason string
	switch {
	case now.Before(leaf.NotBefore):
		reason = "not yet valid"
	case now.After(leaf.NotAfter):
		reason = "expired"
	}
	if reason != "" {
		return nil, fmt.Errorf("load TLS certificate %q: leaf certificate is %s (NotBefore %s, NotAfter %s)",
			certPath, reason, leaf.NotBefore.Format(time.RFC3339), leaf.NotAfter.Format(time.RFC3339))
	}
	return &certificate, nil
}
