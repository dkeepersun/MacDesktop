package main

import (
	"crypto/hmac"
	"crypto/sha1"
	"encoding/base64"
	"errors"
	"os"
	"strconv"
	"strings"
	"time"
)

// turnCredentialLifetime is how long after a session starts its TURN credentials expire. The expiry
// in the username also dates the session for 中继流量 (relay_attribution.go).
const turnCredentialLifetime = 12 * time.Hour

type turnConfig struct {
	urls         []string
	sharedSecret string
}

func loadTURNConfig() (turnConfig, error) {
	config := turnConfig{sharedSecret: os.Getenv("TURN_SHARED_SECRET")}
	for rawURL := range strings.SplitSeq(os.Getenv("TURN_URLS"), ",") {
		if url := strings.TrimSpace(rawURL); url != "" {
			config.urls = append(config.urls, url)
		}
	}
	if (len(config.urls) > 0) != (config.sharedSecret != "") {
		return turnConfig{}, errors.New("TURN_URLS and TURN_SHARED_SECRET must be configured together")
	}
	return config, nil
}

func (config turnConfig) iceServers(installationID string, issuedAt time.Time) []iceServer {
	if len(config.urls) == 0 {
		return []iceServer{}
	}
	// coturn's shared-secret authentication uses Unix seconds and HMAC-SHA1.
	expires := issuedAt.Add(turnCredentialLifetime).Unix()
	username := strconv.FormatInt(expires, 10) + ":" + installationID
	mac := hmac.New(sha1.New, []byte(config.sharedSecret))
	mac.Write([]byte(username))
	credential := base64.StdEncoding.EncodeToString(mac.Sum(nil))
	return []iceServer{{URLs: config.urls, Username: &username, Credential: &credential}}
}
