package main

import (
	"fmt"
	"log"
	"math"
	"strconv"
	"strings"
	"time"
)

// What the admin console shows about how a session goes (DKS-512): the controller reports the summary
// of its statistics overlay every 10 seconds with sessionStats. Reports live in memory only.

const (
	// minSessionStatsInterval drops reports that come sooner after the last one kept.
	minSessionStatsInterval = 2 * time.Second
	// sessionQualityFreshFor is how long the console shows a report; after it, 「—（无数据）」.
	sessionQualityFreshFor = 30 * time.Second
)

// sessionQualityLimits bound each value a report may carry; a value outside them is dropped.
var sessionQualityLimits = struct {
	milliseconds, kbps, fps, percent float64
	pixels                           int
}{milliseconds: 60_000, kbps: 10_000_000, fps: 1_000, percent: 100, pixels: 16_384}

// sessionQuality is what the session's controller last reported, and the latency over the whole session.
type sessionQuality struct {
	last       sessionStats
	receivedAt time.Time
	rttTotal   float64
	rttReports int
}

// receiveSessionStats keeps a report from the session's own controller, which the caller checked,
// unless it comes within minSessionStatsInterval of the last one or nothing is left of it once the
// values out of range are dropped (DKS-528). The caller holds s.mu.
func (s *signaling) receiveSessionStats(current *session, report sessionStats) {
	now := s.statsClock()
	if current.quality != nil && now.Sub(current.quality.receivedAt) < minSessionStatsInterval {
		return
	}
	if dropped := report.keepValuesInRange(); dropped > 0 {
		log.Printf("dropped %d session quality values from controller %s", dropped, current.controller.installationID)
	}
	if !report.hasValues() {
		return
	}
	// The type and the authorization the controller sent are no part of the report (DKS-528).
	report.envelope = envelope{}
	if current.quality == nil {
		current.quality = &sessionQuality{}
	}
	quality := current.quality
	quality.last, quality.receivedAt = report, now
	if report.RTTMs != nil {
		quality.rttTotal += *report.RTTMs
		quality.rttReports++
	}
	s.notifyAdmin()
}

// keepValuesInRange drops the values a working controller cannot report, negative or too large among
// them, and returns how many it dropped, counting those of the wrong type.
func (report *sessionStats) keepValuesInRange() int {
	dropped := report.malformed
	limits := sessionQualityLimits
	keep := func(value **float64, limit float64) {
		if *value != nil && (**value < 0 || **value > limit) {
			*value = nil
			dropped++
		}
	}
	keep(&report.RTTMs, limits.milliseconds)
	keep(&report.InputEchoMs, limits.milliseconds)
	keep(&report.BitrateKbps, limits.kbps)
	keep(&report.FPS, limits.fps)
	keep(&report.PacketLossPercent, limits.percent)
	for _, size := range []**int{&report.Width, &report.Height} {
		if *size != nil && (**size < 1 || **size > limits.pixels) {
			*size = nil
			dropped++
		}
	}
	if report.Path != "direct" && report.Path != "relay" && report.Path != "" {
		report.Path = ""
		dropped++
	}
	for _, candidate := range []*string{&report.LocalCandidateType, &report.RemoteCandidateType} {
		switch *candidate {
		case "":
		case "host", "srflx", "prflx", "relay":
			if report.Path == "relay" {
				continue
			}
			fallthrough
		default:
			*candidate = ""
			dropped++
		}
	}
	report.malformed = 0
	return dropped
}

// hasValues reports whether the report carries any value besides its session.
func (report *sessionStats) hasValues() bool {
	return report.Path != "" || report.LocalCandidateType != "" || report.RemoteCandidateType != "" ||
		report.RTTMs != nil || report.BitrateKbps != nil || report.FPS != nil || report.PacketLossPercent != nil ||
		report.Width != nil || report.Height != nil || report.InputEchoMs != nil
}

// consoleQuality is a session's quality as the console shows it.
type consoleQuality struct {
	Path, RTT, Bitrate, FPS, PacketLoss, Resolution string
	AverageRTT                                      string
	// StaleIn is how many seconds the page may show the report before it turns to 「—（无数据）」.
	StaleIn int
}

// shown words the report as the console shows it.
func (quality *sessionQuality) shown(now time.Time) *consoleQuality {
	report := quality.last
	shown := &consoleQuality{
		Path: "—", RTT: decimalText(report.RTTMs, " ms"), Bitrate: "—", FPS: decimalText(report.FPS, " fps"),
		PacketLoss: "—", Resolution: "—", AverageRTT: "—",
		StaleIn: int((sessionQualityFreshFor - now.Sub(quality.receivedAt)) / time.Second),
	}
	switch report.Path {
	case "direct":
		shown.Path = "直连"
	case "relay":
		shown.Path = "中继"
		if report.LocalCandidateType != "" && report.RemoteCandidateType != "" {
			shown.Path += fmt.Sprintf("（本地 %s，远端 %s）", report.LocalCandidateType, report.RemoteCandidateType)
		}
	}
	if kbps := report.BitrateKbps; kbps != nil {
		shown.Bitrate = decimalText(new(*kbps/1000), " Mb/s")
	}
	if loss := report.PacketLossPercent; loss != nil {
		// One decimal, as the overlay shows it.
		shown.PacketLoss = strconv.FormatFloat(*loss, 'f', 1, 64) + "%"
	}
	if report.Width != nil && report.Height != nil {
		shown.Resolution = fmt.Sprintf("%d × %d", *report.Width, *report.Height)
	}
	if quality.rttReports > 0 {
		shown.AverageRTT = decimalText(new(quality.rttTotal/float64(quality.rttReports)), " ms")
	}
	return shown
}

// fresh reports whether the report is recent enough to show for a current session.
func (quality *sessionQuality) fresh(now time.Time) bool {
	return quality != nil && now.Sub(quality.receivedAt) <= sessionQualityFreshFor
}

// Summary is the last report in one line, for 最近会话.
func (shown *consoleQuality) Summary() string {
	parts := []string{shown.Path, shown.RTT, shown.Bitrate, shown.FPS, "丢包 " + shown.PacketLoss, shown.Resolution}
	return strings.Join(parts, " · ")
}

// decimalText words a value with at most two decimals, as the controller's overlay does; — when absent.
func decimalText(value *float64, unit string) string {
	if value == nil {
		return "—"
	}
	return strconv.FormatFloat(math.Round(*value*100)/100, 'f', -1, 64) + unit
}
