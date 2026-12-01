package main

import (
	"bytes"
	"encoding/base64"
	"errors"
	"fmt"
	"image/jpeg"
	"log"
	"slices"
	"strings"
	"time"
)

// Screen thumbnails on the controllers' host cards (DKS-515). While no session runs, a host sends a small JPEG of
// its main display about once a minute with hostThumbnail, or {cleared: true} once its user turns thumbnails off.
// The Go service keeps each host's latest one in memory only, never on disk and never on the admin console, drops
// it when the host goes offline, registers again or reports its screen locked, and passes it on with
// hostThumbnails to the controllers that see the host (controllerSeesHost) and may see its screen
// (thumbnailVisible): its account's always, a share code's only while the host's showToShareCodeUsers is on.

const (
	typeHostThumbnail  messageType = "hostThumbnail"
	typeHostThumbnails messageType = "hostThumbnails"
)

const (
	// maxHostThumbnailBytes bounds a thumbnail's JPEG; the host aims for 30 KB.
	maxHostThumbnailBytes = 64 << 10
	// maxHostThumbnailSide bounds its width and height; the host sends about 320 pixels wide.
	maxHostThumbnailSide = 1024
	// minHostThumbnailInterval drops a host's thumbnails that come sooner after the last one kept. Hosts wait 22
	// seconds, so network delay does not get one dropped.
	minHostThumbnailInterval = 20 * time.Second
	// maxThumbnailBatchBytes splits what a registering controller gets into messages of about this size.
	maxThumbnailBatchBytes = 256 << 10
)

// hostThumbnail is a host's picture of its main display, or with Cleared, word that it shows none. Every one says
// whether the host's user lets share code users see it too (DKS-515 人工裁定); one with neither a picture nor
// Cleared only changes that setting. A missing ShowToShareCodeUsers counts as off, so every kind of hostThumbnail,
// including any added later, must carry it: one without it turns the setting off and clears the share code users'
// cards.
type hostThumbnail struct {
	envelope
	ImageBase64          string `json:"imageBase64,omitempty"`
	CapturedAt           string `json:"capturedAt,omitempty"` // RFC 3339, by the host's clock
	Width                int    `json:"width,omitempty"`
	Height               int    `json:"height,omitempty"`
	Cleared              bool   `json:"cleared,omitempty"`
	ShowToShareCodeUsers bool   `json:"showToShareCodeUsers"`
}

// hostThumbnailNotice is one host's thumbnail, or that it has none any more, as a controller gets it.
type hostThumbnailNotice struct {
	HostInstallationID string `json:"hostInstallationId"`
	ImageBase64        string `json:"imageBase64,omitempty"`
	CapturedAt         string `json:"capturedAt,omitempty"`
	Width              int    `json:"width,omitempty"`
	Height             int    `json:"height,omitempty"`
	Cleared            bool   `json:"cleared,omitempty"`
}

// hostThumbnails carries the thumbnails of one or more hosts to a controller.
type hostThumbnails struct {
	envelope
	Thumbnails []hostThumbnailNotice `json:"thumbnails"`
}

// notice checks the host's thumbnail and returns it as controllers get it: a JPEG of at most
// maxHostThumbnailBytes, the size it says, and a capture time.
func (message *hostThumbnail) notice(hostInstallationID string) (hostThumbnailNotice, error) {
	if base64.StdEncoding.DecodedLen(len(message.ImageBase64)) > maxHostThumbnailBytes+2 {
		return hostThumbnailNotice{}, errors.New("larger than 64 KB")
	}
	picture, err := base64.StdEncoding.DecodeString(message.ImageBase64)
	if err != nil || len(picture) == 0 {
		return hostThumbnailNotice{}, errors.New("not base64")
	}
	if len(picture) > maxHostThumbnailBytes {
		return hostThumbnailNotice{}, errors.New("larger than 64 KB")
	}
	config, err := jpeg.DecodeConfig(bytes.NewReader(picture))
	if err != nil {
		return hostThumbnailNotice{}, errors.New("not a JPEG")
	}
	if config.Width > maxHostThumbnailSide || config.Height > maxHostThumbnailSide {
		return hostThumbnailNotice{}, fmt.Errorf("%d × %d is too large", config.Width, config.Height)
	}
	if config.Width != message.Width || config.Height != message.Height {
		return hostThumbnailNotice{}, fmt.Errorf("%d × %d JPEG sent as %d × %d", config.Width, config.Height, message.Width, message.Height)
	}
	if _, err := time.Parse(time.RFC3339, message.CapturedAt); err != nil {
		return hostThumbnailNotice{}, errors.New("no capture time")
	}
	return hostThumbnailNotice{
		HostInstallationID: hostInstallationID, ImageBase64: message.ImageBase64, CapturedAt: message.CapturedAt,
		Width: config.Width, Height: config.Height,
	}, nil
}

// receiveHostThumbnail applies the host's share code setting, then keeps its thumbnail and passes it on, or
// clears it. A thumbnail it cannot use, one within minHostThumbnailInterval of the last one kept, or one while the
// host reports its screen locked is dropped with a log line and the host stays connected: thumbnails are only a
// hint. The caller holds s.mu.
func (s *signaling) receiveHostThumbnail(id deviceID, entry *registeredDevice, message *hostThumbnail) {
	s.setThumbnailShareCodeUsers(id, entry, message.ShowToShareCodeUsers)
	switch {
	case message.Cleared:
		s.clearHostThumbnail(id, entry)
		return
	case message.ImageBase64 == "":
		return // only the setting changed
	case slices.Contains(entry.status, hostStatusScreenLocked):
		log.Printf("dropped a thumbnail from host %s: its screen is locked", id.installationID)
		return
	}
	now := s.thumbnailClock()
	if !entry.thumbnailAt.IsZero() && now.Sub(entry.thumbnailAt) < minHostThumbnailInterval {
		log.Printf("dropped a thumbnail from host %s: less than %v after the last one", id.installationID, minHostThumbnailInterval)
		return
	}
	notice, err := message.notice(id.installationID)
	if err != nil {
		log.Printf("dropped a thumbnail from host %s: %v", id.installationID, err)
		return
	}
	entry.thumbnail, entry.thumbnailAt = &notice, now
	s.sendThumbnailToControllers(id, notice, false)
}

// clearHostThumbnail forgets a host's thumbnail and tells the controllers that had it. When it was kept still
// counts for the rate limit. The caller holds s.mu.
func (s *signaling) clearHostThumbnail(id deviceID, entry *registeredDevice) {
	if entry == nil || entry.thumbnail == nil {
		return
	}
	entry.thumbnail = nil
	s.sendThumbnailToControllers(id, hostThumbnailNotice{HostInstallationID: id.installationID, Cleared: true}, false)
}

// setThumbnailShareCodeUsers records whether the host lets share code users see its thumbnail. Turned on, those
// that see the host get the thumbnail it has; turned off, they are told at once to drop it. The caller holds s.mu.
func (s *signaling) setThumbnailShareCodeUsers(id deviceID, entry *registeredDevice, show bool) {
	if entry.thumbnailShareCodeUsers == show {
		return
	}
	entry.thumbnailShareCodeUsers = show
	notice := hostThumbnailNotice{HostInstallationID: id.installationID, Cleared: true}
	if show {
		if entry.thumbnail == nil {
			return
		}
		notice = *entry.thumbnail
	}
	s.sendThumbnailToControllers(id, notice, true)
}

// hostStateChanged clears the thumbnail of a host that reports its screen locked: a controller that adds the host
// meanwhile must not get the screen from before the lock. The host sends a new one once it is unlocked. The caller
// holds s.mu.
func (s *signaling) hostStateChanged(id deviceID, entry *registeredDevice) {
	if slices.Contains(entry.status, hostStatusScreenLocked) {
		s.clearHostThumbnail(id, entry)
	}
}

// thumbnailVisible reports whether a controller may see the host's screen thumbnail: it sees the host
// (controllerSeesHost), and either belongs to the host's account or, there with a share code, the host lets share
// code users see it. The caller holds s.mu.
func (s *signaling) thumbnailVisible(controller *registeredDevice, hostID deviceID) bool {
	host := s.devices[hostID]
	if host == nil || !s.controllerSeesHost(controller, hostID) {
		return false
	}
	return host.accountID == controller.accountID || host.thumbnailShareCodeUsers
}

// sendThumbnailToControllers passes a host's thumbnail on to the online controllers that may see it
// (thumbnailVisible), and to no one else. Clearing goes to every controller that sees the host, so no card keeps
// a picture. With shareCodeUsersOnly, either goes only to the controllers there with a share code. The caller
// holds s.mu.
func (s *signaling) sendThumbnailToControllers(hostID deviceID, notice hostThumbnailNotice, shareCodeUsersOnly bool) {
	host := s.devices[hostID]
	if host == nil {
		return
	}
	for id, controller := range s.devices {
		if id.role != roleController || controller.peer == nil || (shareCodeUsersOnly && controller.accountID == host.accountID) {
			continue
		}
		if notice.Cleared && !s.controllerSeesHost(controller, hostID) || !notice.Cleared && !s.thumbnailVisible(controller, hostID) {
			continue
		}
		controller.peer.send(hostThumbnails{envelope: envelope{Type: typeHostThumbnails}, Thumbnails: []hostThumbnailNotice{notice}})
	}
}

// sendThumbnails gives a controller the latest thumbnails of the online hosts whose thumbnails it may see
// (thumbnailVisible), or of only hostInstallationID when it is not "": once after it registers, and for a host its
// share code just added. The caller holds s.mu.
func (s *signaling) sendThumbnails(controller *registeredDevice, hostInstallationID string) {
	if controller == nil || controller.peer == nil {
		return
	}
	var batch []hostThumbnailNotice
	size := 0
	flush := func() {
		if len(batch) > 0 {
			controller.peer.send(hostThumbnails{envelope: envelope{Type: typeHostThumbnails}, Thumbnails: batch})
		}
		batch, size = nil, 0
	}
	for _, id := range s.sortedHostIDs() {
		host := s.devices[id]
		if host.thumbnail == nil || host.peer == nil || (hostInstallationID != "" && id.installationID != hostInstallationID) ||
			!s.thumbnailVisible(controller, id) {
			continue
		}
		if size+len(host.thumbnail.ImageBase64) > maxThumbnailBatchBytes {
			flush()
		}
		batch = append(batch, *host.thumbnail)
		size += len(host.thumbnail.ImageBase64)
	}
	flush()
}

// sortedHostIDs lists the hosts by installation ID, so a controller gets their thumbnails in the same order every
// time. The caller holds s.mu.
func (s *signaling) sortedHostIDs() []deviceID {
	var ids []deviceID
	for id := range s.devices {
		if id.role == roleHost {
			ids = append(ids, id)
		}
	}
	slices.SortFunc(ids, func(a, b deviceID) int { return strings.Compare(a.installationID, b.installationID) })
	return ids
}
