package main

import (
	"fmt"
	"net/http"
	"net/netip"
	"runtime/debug"
	"slices"
	"strings"
	"time"
)

// What the admin console's overview, device table and recent sessions show about the Go service's
// connections (DKS-511). None of it is a secret: the console never shows device credentials, share
// codes or their digests, TURN secrets or password hashes.

// maxRecentSessions bounds 最近会话. Only host timeouts are restored after a restart.
const maxRecentSessions = 50

// certificateAlertWithin turns the certificate's overview card red.
const certificateAlertWithin = 14 * 24 * time.Hour

// sourceEndpoint is the address a device connects from, as the admin console shows it. Port is empty
// when a reverse proxy reported the address.
type sourceEndpoint struct {
	IP   string
	Port string
}

// sourceAddress is where a request comes from. The Go service is reached directly (docs/deploy.md:
// port 9443 on EC2), so the connection's own address is the client's. X-Forwarded-For is believed only
// when the connection comes from this machine, where only a reverse proxy the operator runs can be,
// and then only its last entry: the address that proxy saw. Entries before it are whatever the client
// sent. Anywhere else the header is ignored, because any client can send it. The address only informs
// the admin; sign-in limits keep using clientAddress, which ignores the header.
func sourceAddress(r *http.Request) sourceEndpoint {
	remote, err := netip.ParseAddrPort(r.RemoteAddr)
	if err != nil {
		return sourceEndpoint{IP: r.RemoteAddr}
	}
	if remote.Addr().Unmap().IsLoopback() {
		forwarded := r.Header.Values("X-Forwarded-For")
		if len(forwarded) > 0 {
			entries := strings.Split(forwarded[len(forwarded)-1], ",")
			if client, err := netip.ParseAddr(strings.TrimSpace(entries[len(entries)-1])); err == nil {
				return sourceEndpoint{IP: client.Unmap().String()}
			}
		}
	}
	return sourceEndpoint{IP: remote.Addr().Unmap().String(), Port: fmt.Sprint(remote.Port())}
}

// deviceDisconnect is a device's last disconnect: its session ending or its own connection dropping.
type deviceDisconnect struct {
	reason disconnectReason
	at     time.Time
}

// endedSession is a session under 最近会话.
type endedSession struct {
	id               string
	host, controller deviceID
	ControllerName   string
	HostName         string
	ViaShareCode     bool
	// StartedAt is zero when a restarted Go service restored the session without its duration.
	StartedAt time.Time
	EndedAt   time.Time
	Reason    disconnectReason
	// Quality is the controller's last report and the session's average latency; nil without reports.
	Quality *sessionQuality
	// RelayBytes is what coturn relayed for the session (DKS-514). Lines coturn writes after the
	// session ended, the last one when its allocation closes, still add to it.
	RelayBytes uint64
	// credentialsIssued is the session's startedAt, which dates its TURN credentials.
	credentialsIssued time.Time
}

// rememberEndedSession records a session that is ending, before its routing is removed, under
// 最近会话 and as both devices' last disconnect. A session already gone from the routing was
// recorded when it ended. The caller holds s.mu.
func (s *signaling) rememberEndedSession(current *session, reason disconnectReason) {
	host, controller := s.devices[current.host], s.devices[current.controller]
	if host == nil || controller == nil || host.sessions[current.id] != current {
		return
	}
	now := time.Now()
	host.lastDisconnect = &deviceDisconnect{reason: reason, at: now}
	controller.lastDisconnect = &deviceDisconnect{reason: reason, at: now}
	ended := endedSession{
		id:   current.id,
		host: current.host, controller: current.controller,
		ControllerName: s.controllerName(current.controller, current.host), HostName: host.name,
		ViaShareCode: host.accountID != controller.accountID,
		StartedAt:    current.shownStart, EndedAt: now, Reason: reason,
		RelayBytes: current.relayBytes, credentialsIssued: current.startedAt,
	}
	if quality := current.quality; quality != nil {
		last := *quality
		ended.Quality = &last
	}
	s.appendEndedSession(ended)
}

// A host may report the timeout after a provisional disconnect, or after a Go service restart
// erased the route. Only the known session pair or a still-valid durable session ID can identify it.
func (s *signaling) rememberHostGoServiceTimeout(hostID, controllerID deviceID, sessionID string) (bool, error) {
	if s.registryPath != "" && !s.validResumeID(sessionID, hostID, controllerID) {
		return false, nil
	}
	for i := range s.recentSessions {
		ended := &s.recentSessions[i]
		if ended.id != sessionID || ended.host != hostID || ended.controller != controllerID {
			continue
		}
		if ended.Reason == reasonHostGoServiceTimeout {
			return true, nil
		}
		if !ended.Reason.interrupted() && ended.Reason != reasonPeerEnded &&
			ended.Reason != reasonHostDisconnected && ended.Reason != reasonControllerDisconnected {
			return false, nil
		}
		if _, err := s.rememberHostTimeoutReceipt(hostID, controllerID, sessionID, ended.EndedAt); err != nil {
			return false, err
		}
		ended.Reason = reasonHostGoServiceTimeout
		for _, id := range [...]deviceID{hostID, controllerID} {
			if last := s.devices[id].lastDisconnect; last != nil && last.at.Equal(ended.EndedAt) {
				last.reason = ended.Reason
			}
		}
		s.recordSessionEndCorrection(*ended)
		s.notifyAdmin()
		return true, nil
	}
	if s.registryPath == "" {
		return false, nil
	}
	host, controller := s.devices[hostID], s.devices[controllerID]
	now := time.Now()
	alreadyAccepted, err := s.rememberHostTimeoutReceipt(hostID, controllerID, sessionID, now)
	if err != nil || alreadyAccepted {
		return alreadyAccepted, err
	}
	for _, device := range []*registeredDevice{host, controller} {
		if device.lastDisconnect == nil {
			device.lastDisconnect = &deviceDisconnect{reason: reasonHostGoServiceTimeout, at: now}
		}
	}
	s.appendEndedSession(s.hostTimeoutHistory(hostID, controllerID, sessionID, now))
	s.notifyAdmin()
	return true, nil
}

func (s *signaling) hostTimeoutHistory(hostID, controllerID deviceID, sessionID string, endedAt time.Time) endedSession {
	host, controller := s.devices[hostID], s.devices[controllerID]
	return endedSession{
		id: sessionID, host: hostID, controller: controllerID,
		ControllerName: s.controllerName(controllerID, hostID), HostName: host.name,
		ViaShareCode: host.accountID != controller.accountID,
		EndedAt:      endedAt, Reason: reasonHostGoServiceTimeout,
	}
}

func (s *signaling) appendEndedSession(ended endedSession) {
	s.recordEndedSession(ended)
	s.recentSessions = append(s.recentSessions, ended)
	if excess := len(s.recentSessions) - maxRecentSessions; excess > 0 {
		s.recentSessions = slices.Delete(s.recentSessions, 0, excess)
	}
}

// endReasonText is the App's label for a reason without its 「已断开（…）」 frame, which the console's
// column heading already says: 「会话已结束」, 「无法建立连接：直连不通，也连不上 TURN 中继」.
func endReasonText(reason disconnectReason) string {
	label, ok := appDisconnectReasonLabels[reason]
	if !ok {
		label = appDisconnectReasonLabels["other"]
	}
	if inner, framed := strings.CutPrefix(label, "已断开（"); framed {
		return strings.TrimSuffix(inner, "）")
	}
	return label
}

// The controller's host card labels (DKS-276, ControllerCore's HostCardStatus.swift), in its order.
const hostInUseLabel = "%s 正在使用"

// A host installing an update (DKS-504) shows it first, before the session's controller.
const hostStatusUpdating = "updating"

var hostStatusOrder = []string{
	hostStatusUpdating, "screenRecordingMissing", "screenLocked", "accessibilityMissing", "localUserActive",
}

var hostStatusLabels = map[string]string{
	hostStatusUpdating:       "正在更新",
	"screenRecordingMissing": "无法显示画面",
	"screenLocked":           "已锁屏",
	"accessibilityMissing":   "只能看",
	"localUserActive":        "有人在用",
}

// consoleHostStatus is one code a host reported, as the console shows it.
type consoleHostStatus struct {
	Code  string
	Label string
}

// hostStatusShown labels what a host reported like the controller's host card, and keeps codes it
// does not know as they are. inUseBy names the controller of its session, if it has one.
func hostStatusShown(status []string, inUseBy string) []consoleHostStatus {
	var shown []consoleHostStatus
	if slices.Contains(status, hostStatusUpdating) {
		shown = append(shown, consoleHostStatus{Code: hostStatusUpdating, Label: hostStatusLabels[hostStatusUpdating]})
	}
	if slices.Contains(status, hostStatusInSession) && inUseBy != "" {
		shown = append(shown, consoleHostStatus{Code: hostStatusInSession, Label: fmt.Sprintf(hostInUseLabel, inUseBy)})
	}
	for _, code := range hostStatusOrder {
		if code != hostStatusUpdating && slices.Contains(status, code) {
			shown = append(shown, consoleHostStatus{Code: code, Label: hostStatusLabels[code]})
		}
	}
	for _, code := range status {
		if _, known := hostStatusLabels[code]; !known && code != hostStatusInSession {
			shown = append(shown, consoleHostStatus{Code: code, Label: code})
		}
	}
	return shown
}

// serviceVersion names the build of this Go service: the commit it was built from, when the build
// recorded one.
func serviceVersion() string {
	info, ok := debug.ReadBuildInfo()
	if !ok {
		return "未知版本"
	}
	var revision string
	var modified bool
	for _, setting := range info.Settings {
		switch setting.Key {
		case "vcs.revision":
			revision = setting.Value
		case "vcs.modified":
			modified = setting.Value == "true"
		}
	}
	switch {
	case revision != "":
		if len(revision) > 12 {
			revision = revision[:12]
		}
		if modified {
			revision += "（含未提交的改动）"
		}
		return revision
	case info.Main.Version != "" && info.Main.Version != "(devel)":
		return info.Main.Version
	default:
		return "开发版本"
	}
}

// durationText words a duration as the host menu does (「不到 1 分钟」「12 分钟」「1 小时 12 分」), with
// days for the service's uptime.
func durationText(elapsed time.Duration) string {
	minutes := int(elapsed / time.Minute)
	days, hours := minutes/(24*60), minutes/60%24
	switch {
	case days > 0 && hours > 0:
		return fmt.Sprintf("%d 天 %d 小时", days, hours)
	case days > 0:
		return fmt.Sprintf("%d 天", days)
	case hours > 0 && minutes%60 > 0:
		return fmt.Sprintf("%d 小时 %d 分", hours, minutes%60)
	case hours > 0:
		return fmt.Sprintf("%d 小时", hours)
	case minutes > 0:
		return fmt.Sprintf("%d 分钟", minutes)
	default:
		return "不到 1 分钟"
	}
}

// consoleOverview is the overview at the top of the console.
type consoleOverview struct {
	HostsOnline, Hosts             int
	ControllersOnline, Controllers int
	Sessions                       int
	// RelayedSessions counts the sessions whose controller reported a relayed path in the last 30
	// seconds (DKS-512). It is nil, shown as —, while sessions run and none of them reported a path.
	RelayedSessions *int
	Users           int
	// CertificateExpiry is zero when the Go service serves plain HTTP.
	CertificateExpiry   time.Time
	CertificateLeft     string
	CertificateExpiring bool
	ServiceVersion      string
	ProtocolVersion     int
	Uptime              string
	// LoginAlerts are the addresses with too many failed sign-ins in the last 5 minutes (DKS-513).
	LoginAlerts []loginAlert
	// LoginAlertsIncomplete is set when they may miss one: more addresses failed than are counted.
	LoginAlertsIncomplete bool
	// RelayTraffic is the month's relay traffic (DKS-514); nil while coturn's log files are not read.
	RelayTraffic *relayTrafficOverview
}

func (c *adminConsole) overview(groups []consoleDeviceGroup, snapshot adminPage, users int) consoleOverview {
	now := c.now()
	overview := consoleOverview{
		Sessions: len(snapshot.Sessions), RelayedSessions: snapshot.RelayedSessions, Users: users,
		ServiceVersion: serviceVersion(), ProtocolVersion: serviceProtocolVersion, Uptime: durationText(now.Sub(c.startedAt)),
		LoginAlerts: c.signaling.events.loginAlerts(), LoginAlertsIncomplete: c.signaling.events.alertsIncomplete(),
		RelayTraffic: c.signaling.relayTraffic.overview(),
	}
	for _, group := range groups {
		for _, d := range group.Devices {
			online := 0
			if d.Online {
				online = 1
			}
			if d.Role == roleHost {
				overview.Hosts++
				overview.HostsOnline += online
			} else {
				overview.Controllers++
				overview.ControllersOnline += online
			}
		}
	}
	if c.certificateExpiry != nil {
		overview.CertificateExpiry = c.certificateExpiry()
	}
	if expiry := overview.CertificateExpiry; !expiry.IsZero() {
		left := expiry.Sub(now)
		overview.CertificateExpiring = left < certificateAlertWithin
		switch {
		case left <= 0:
			overview.CertificateLeft = "已过期"
		case left < 24*time.Hour:
			overview.CertificateLeft = "不到 1 天"
		default:
			overview.CertificateLeft = fmt.Sprintf("还剩 %d 天", int(left/(24*time.Hour)))
		}
	}
	return overview
}
