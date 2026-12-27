package main

import (
	"errors"
	"time"
)

// Where signaling records its events in the event log (event_log.go). Every helper builds the event
// from the registry and the reason constants below, never from a message as a device sent it, so no
// credential, share code, session ID or TURN secret can reach the log. The caller holds s.mu, except
// where a helper says otherwise.

// Why a device went offline.
const (
	offlineClosed      = "正常断开"
	offlineInterrupted = "网络中断或心跳超时"
	offlineReplaced    = "同一安装重新登记，旧连接被替换"
	offlineSignedOut   = "设备凭证已作废（密码被修改或重置），需要重新登录"
	offlineRemoved     = "已被管理员移除"
	offlineUserDeleted = "使用者已被删除"
)

// Why a session request was turned down.
const (
	sessionRejectedHostOffline = "主机不在线或看不到这台主机"
	sessionRejectedHostBusy    = "主机已有会话"
	sessionStartedReconnecting = "自动重连"
)

// Results of share code changes that did not work.
const (
	shareCodeNotSaved   = "没能保存分享码"
	shareCodeOwnAccount = "主机属于同一账号"
)

// recordDevice records an event about a registered device.
func (s *signaling) recordDevice(kind eventType, id deviceID, entry *registeredDevice, ip string, result eventResult, reason string) {
	s.events.record(event{
		Type: kind, Account: entry.accountEmail, Device: entry.name, Role: id.role, IP: ip, Result: result, Reason: reason,
	})
}

// recordRejectedRegistration records a registration whose device credential did not work as a failed
// sign-in. The device is named as it said; its account is unknown. It runs without s.mu.
func (s *signaling) recordRejectedRegistration(p *peer, message *registration, rejected *registrationRejected) {
	reason := loginCredentialRevoked
	if errors.Is(rejected, errSignInRequired) {
		reason = loginNoCredential
	}
	s.events.record(event{
		Type: eventLoginFailed, Device: message.Name, Role: registrationRole(message.Type), IP: p.source.IP,
		Result: resultFailed, Reason: reason,
	})
}

// sessionEvent is an event about a session between a controller and a host, recorded as the
// controller's, with the host as the peer. The host is named only when the controller may see it.
func (s *signaling) sessionEvent(kind eventType, controllerID, hostID deviceID) event {
	e := event{Type: kind, Role: roleController, PeerRole: roleHost}
	controller := s.devices[controllerID]
	if controller != nil {
		e.Account, e.Device = controller.accountEmail, controller.name
		if p := controller.peer; p != nil {
			e.IP = p.source.IP
		} else {
			e.IP = controller.source.IP
		}
	}
	if host := s.devices[hostID]; host != nil && s.controllerSeesHost(controller, hostID) {
		e.Peer = host.name
		if controller.accountID != host.accountID {
			e.PeerAccount = host.accountEmail
		}
	}
	return e
}

func (s *signaling) recordSessionRequest(controller *peer, hostID deviceID, result eventResult, reason string) {
	e := s.sessionEvent(eventSessionRequested, controller.id, hostID)
	e.Result, e.Reason = result, reason
	s.events.record(e)
}

func (s *signaling) recordSessionStart(current *session, reconnecting bool) {
	e := s.sessionEvent(eventSessionStarted, current.controller, current.host)
	if reconnecting {
		e.Reason = sessionStartedReconnecting
	}
	s.events.record(e)
}

// recordEndedSession records a session that ended, with its reason, how long it lasted as 最近会话
// shows it, and its controller's last quality report.
func (s *signaling) recordEndedSession(ended endedSession) {
	e := s.sessionEvent(eventSessionEnded, ended.controller, ended.host)
	e.Time = ended.EndedAt
	e.Reason = endReasonText(ended.Reason)
	if !ended.StartedAt.IsZero() {
		seconds := int64(ended.EndedAt.Sub(ended.StartedAt) / time.Second)
		e.DurationSeconds = &seconds
	}
	if ended.Quality != nil {
		shown := ended.Quality.shown(s.statsClock())
		e.Quality = shown.Summary() + " · 平均延迟 " + shown.AverageRTT
	}
	s.events.record(e)
}

func (s *signaling) recordSessionEndCorrection(ended endedSession) {
	e := s.sessionEvent(eventSessionEndCorrected, ended.controller, ended.host)
	e.Peer = ended.HostName
	if ended.ViaShareCode {
		e.PeerAccount = s.devices[ended.host].accountEmail
	}
	e.Reason = endReasonText(ended.Reason)
	s.events.record(e)
}

// shareEvent is an event about a host's share code, recorded as the host's.
func (s *signaling) shareEvent(kind eventType, p *peer, result eventResult, reason string) event {
	e := event{Type: kind, Role: roleHost, IP: p.source.IP, Result: result, Reason: reason, Account: p.accountEmail}
	if entry := s.devices[p.id]; entry != nil {
		e.Device = entry.name
	}
	return e
}

// recordShareCodeUse records a controller's share code, accepted or not, as the controller's. The
// code itself is never recorded.
func (s *signaling) recordShareCodeUse(p *peer, entry *registeredDevice, admitted *shareAdmission, result eventResult, reason string) {
	e := event{
		Type: eventShareCodeUsed, Account: entry.accountEmail, Device: entry.name, Role: roleController,
		IP: p.source.IP, Result: result, Reason: reason,
	}
	if result != resultOK {
		e.Type = eventShareCodeRejected
	}
	if admitted != nil {
		e.PeerRole = roleHost
		if host := s.devices[deviceID{role: roleHost, installationID: admitted.HostInstallationID}]; host != nil {
			e.Peer = host.name
		}
		if admitted.AccountID != entry.accountID {
			e.PeerAccount = s.shareCodes.accountEmail(admitted.AccountID)
		}
	}
	s.events.record(e)
}

// recordShareCodeRevoked records that a host's share code stopped working because the host was removed
// or its user deleted.
func (s *signaling) recordShareCodeRevoked(id deviceID, entry *registeredDevice, reason string) {
	s.events.record(event{
		Type: eventShareCodeRevoked, Account: entry.accountEmail, Device: entry.name, Role: roleHost,
		IP: entry.source.IP, Reason: reason,
	})
}

// hostShareCode reports whether a host has a share code that works. The caller holds s.mu.
func (s *signaling) hostShareCode(installationID string) bool {
	return s.shareCodes != nil && s.shareCodes.hostShareCodeID(installationID) != ""
}
