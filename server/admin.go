package main

import (
	"crypto/rand"
	"embed"
	"fmt"
	"html/template"
	"log"
	"net/http"
	"time"
)

//go:embed admin.html
var adminFiles embed.FS

var adminTemplate = template.Must(template.ParseFS(adminFiles, "admin.html"))

type adminPage struct {
	Devices  []device
	Sessions []adminSession
	Revision string
}

type adminSession struct {
	ControllerName string
	HostName       string
	// StartedAt is zero when a restarted Go service restored the session without its duration.
	StartedAt      time.Time
	ElapsedSeconds *int64
}

func (s *signaling) requireAdminAccessKey(next http.HandlerFunc) http.HandlerFunc {
	if s.accessKeyDigest == nil {
		return next
	}
	return func(w http.ResponseWriter, r *http.Request) {
		_, password, ok := r.BasicAuth()
		if !ok || !s.acceptsAccessKey(password) {
			log.Printf("admin access denied from %s", r.RemoteAddr)
			w.Header().Set("WWW-Authenticate", `Basic realm="Mac Desktop Admin"`)
			http.Error(w, "Unauthorized", http.StatusUnauthorized)
			return
		}
		next(w, r)
	}
}

func (s *signaling) serveAdmin(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Content-Type", "text/html; charset=utf-8")
	w.Header().Set("Cache-Control", "no-store")
	if err := adminTemplate.Execute(w, s.adminSnapshot()); err != nil {
		log.Printf("render admin console: %v", err)
	}
}

func (s *signaling) adminSnapshot() adminPage {
	s.mu.Lock()
	defer s.mu.Unlock()

	page := adminPage{Devices: s.deviceList(), Revision: s.revision}
	now := time.Now()
	for _, host := range page.Devices {
		if host.Role != roleHost {
			continue
		}
		hostID := deviceID{role: host.Role, installationID: host.InstallationID}
		for _, current := range s.devices[hostID].sessions {
			item := adminSession{
				ControllerName: s.devices[current.controller].name, HostName: host.Name, StartedAt: current.shownStart,
			}
			if !current.shownStart.IsZero() {
				elapsed := int64(now.Sub(current.shownStart) / time.Second)
				item.ElapsedSeconds = &elapsed
			}
			page.Sessions = append(page.Sessions, item)
		}
	}
	return page
}

// notifyAdmin wakes waiting streams after a state change. The caller holds s.mu.
func (s *signaling) notifyAdmin() {
	s.revision = rand.Text()
	close(s.changed)
	s.changed = make(chan struct{})
}

func (s *signaling) serveAdminEvents(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Content-Type", "text/event-stream")
	w.Header().Set("Cache-Control", "no-store")
	response := http.NewResponseController(w)
	for {
		s.mu.Lock()
		revision, changed := s.revision, s.changed
		s.mu.Unlock()

		if _, err := fmt.Fprintf(w, "data: %s\n\n", revision); err != nil {
			return
		}
		if err := response.Flush(); err != nil {
			return
		}

		select {
		case <-r.Context().Done():
			return
		case <-changed:
		}
	}
}
