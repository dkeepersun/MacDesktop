package main

import (
	"bufio"
	"crypto/rand"
	"encoding/json"
	"errors"
	"log"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"time"
	"unicode/utf8"
)

// The event log (DKS-513) records what the admin console's 「事件」 page shows: devices coming online
// and going offline, sign-ins, sessions, share codes, the admin's changes and the Go service starting
// and stopping. Events go to one JSONL file per UTC day in the data directory's events/ (0700, files
// 0600), and files older than eventRetentionDays are deleted.
//
// An event holds only the fields of event: times, names, emails, addresses and reasons. It never holds
// a password, a device credential or its digest, a share code or its digest, a TURN secret, a session
// ID or a resume key, and nothing a device sends is copied into it except its name.
//
// Signaling records events while it holds s.mu, so record never blocks: it hands the event to a
// bounded queue that one goroutine writes out. A full queue drops the event and counts it; a failed
// write is logged once and changes nothing else.

const (
	eventLogDirname    = "events"
	eventRetentionDays = 30
	eventQueueSize     = 1024
	// recentEventsKept bounds the events kept in memory for the page's live updates.
	recentEventsKept = 1000
	// maxEventFieldRunes bounds every text field: a device chooses its own name.
	maxEventFieldRunes = 256
	maxEventLineBytes  = 64 << 10
	// A same-IP burst of failed sign-ins the overview warns about.
	loginAlertWindow    = 5 * time.Minute
	loginAlertThreshold = 10
	maxTrackedAlertIPs  = 4096
	// How long a page waits for the events recorded before it to reach the files.
	eventQueryWait = 2 * time.Second
	eventCloseWait = 5 * time.Second
)

type eventType string

const (
	eventDeviceOnline         eventType = "device.online"
	eventDeviceOffline        eventType = "device.offline"
	eventLoginSucceeded       eventType = "login.succeeded"
	eventLoginFailed          eventType = "login.failed"
	eventSessionRequested     eventType = "session.requested"
	eventSessionStarted       eventType = "session.started"
	eventSessionEnded         eventType = "session.ended"
	eventShareCodeCreated     eventType = "shareCode.created"
	eventShareCodeReplaced    eventType = "shareCode.replaced"
	eventShareCodeRevoked     eventType = "shareCode.revoked"
	eventShareCodeUsed        eventType = "shareCode.used"
	eventShareCodeRejected    eventType = "shareCode.rejected"
	eventAccountCreated       eventType = "admin.accountCreated"
	eventAccountDeleted       eventType = "admin.accountDeleted"
	eventPasswordReset        eventType = "admin.passwordReset"
	eventAdminPasswordChanged eventType = "admin.adminPasswordChanged"
	eventDeviceRemoved        eventType = "admin.deviceRemoved"
	eventServiceStarted       eventType = "service.started"
	eventServiceStopped       eventType = "service.stopped"
)

// eventTypes lists every type in the order the page's type filter offers them, with its label.
var eventTypes = []struct {
	Type  eventType
	Label string
}{
	{eventDeviceOnline, "设备上线"},
	{eventDeviceOffline, "设备下线"},
	{eventLoginSucceeded, "登录成功"},
	{eventLoginFailed, "登录失败"},
	{eventSessionRequested, "请求会话"},
	{eventSessionStarted, "会话开始"},
	{eventSessionEnded, "会话结束"},
	{eventShareCodeCreated, "生成分享码"},
	{eventShareCodeReplaced, "更换分享码"},
	{eventShareCodeRevoked, "分享码作废"},
	{eventShareCodeUsed, "使用分享码"},
	{eventShareCodeRejected, "分享码被拒"},
	{eventAccountCreated, "创建使用者"},
	{eventAccountDeleted, "删除使用者"},
	{eventPasswordReset, "重置使用者密码"},
	{eventAdminPasswordChanged, "修改 admin 密码"},
	{eventDeviceRemoved, "移除设备"},
	{eventServiceStarted, "Go 服务启动"},
	{eventServiceStopped, "Go 服务停止"},
}

// eventCategories group the types by the part before the dot, for the type filter.
var eventCategories = []struct {
	Category string
	Label    string
}{
	{"device", "设备上线和下线"},
	{"login", "登录"},
	{"session", "会话"},
	{"shareCode", "分享码"},
	{"admin", "admin 的操作"},
	{"service", "Go 服务"},
}

func (t eventType) label() string {
	for _, known := range eventTypes {
		if known.Type == t {
			return known.Label
		}
	}
	return string(t)
}

type eventResult string

const (
	resultOK       eventResult = "ok"
	resultFailed   eventResult = "failed"
	resultRejected eventResult = "rejected"
)

func (r eventResult) label() string {
	switch r {
	case resultFailed:
		return "失败"
	case resultRejected:
		return "被拒"
	default:
		return "成功"
	}
}

// Reasons of failed sign-ins: a wrong password, the limit on failures, or a credential that no longer
// works.
const (
	loginWrongPassword     = "邮箱或密码错误"
	loginRateLimited       = "尝试次数过多，已限速"
	loginCredentialRevoked = "设备凭证失效"
	loginNoCredential      = "没有设备凭证，需要登录"
)

// adminConsoleDevice is the device of the admin's own events.
const adminConsoleDevice = "管理台"

// event is one line of the event log. Its fields are everything an event may record.
type event struct {
	ID      string      `json:"id"`
	Time    time.Time   `json:"time"`
	Type    eventType   `json:"type"`
	Account string      `json:"account,omitempty"`
	Device  string      `json:"device,omitempty"`
	Role    deviceRole  `json:"role,omitempty"`
	IP      string      `json:"ip,omitempty"`
	Result  eventResult `json:"result"`
	Reason  string      `json:"reason,omitempty"`
	// The other device: the host of a session or a share code a controller uses.
	Peer     string     `json:"peer,omitempty"`
	PeerRole deviceRole `json:"peerRole,omitempty"`
	// The other device's account, when it is not Account.
	PeerAccount     string `json:"peerAccount,omitempty"`
	DurationSeconds *int64 `json:"durationSeconds,omitempty"`
	// Quality sums up the last report of an ended session (DKS-512).
	Quality string `json:"quality,omitempty"`

	seq uint64 // the position in this run's log, from ID
}

func truncateRunes(value string) string {
	if utf8.RuneCountInString(value) <= maxEventFieldRunes {
		return value
	}
	return string([]rune(value)[:maxEventFieldRunes])
}

func (e *event) truncate() {
	for _, field := range []*string{&e.Account, &e.Device, &e.IP, &e.Reason, &e.Peer, &e.PeerAccount, &e.Quality} {
		*field = truncateRunes(strings.ToValidUTF8(*field, "�"))
	}
}

type eventLog struct {
	dir   string // "": memory only
	now   func() time.Time
	boot  string // tells this run's event IDs from earlier runs'
	queue chan event
	done  chan struct{}
	// dropped counts the events a full queue turned away.
	dropped atomic.Uint64
	// alerted runs, on its own goroutine, when an address reaches loginAlertThreshold.
	alerted func()

	mu             sync.Mutex
	closed         bool
	seq            uint64
	written        uint64
	writtenChanged chan struct{}
	recent         []event // the last recentEventsKept, oldest first
	changed        chan struct{}
	loginFailures  map[string][]time.Time
	dropping       bool
}

// newEventLog starts an event log in dataDir's events/, or in memory when dataDir is "".
func newEventLog(dataDir string) *eventLog {
	return startEventLog(dataDir, eventQueueSize, time.Now)
}

func startEventLog(dataDir string, queueSize int, now func() time.Time) *eventLog {
	l := newIdleEventLog(dataDir, queueSize, now)
	go l.write()
	return l
}

// newIdleEventLog is an event log whose writer has not started.
func newIdleEventLog(dataDir string, queueSize int, now func() time.Time) *eventLog {
	l := &eventLog{
		now: now, boot: strings.ToLower(randomEventBoot()), queue: make(chan event, queueSize), done: make(chan struct{}),
		writtenChanged: make(chan struct{}), changed: make(chan struct{}), loginFailures: make(map[string][]time.Time),
	}
	if dataDir != "" {
		l.dir = filepath.Join(dataDir, eventLogDirname)
	}
	return l
}

func randomEventBoot() string {
	return rand.Text()[:10]
}

// record adds an event, stamped with the current time unless it has one. It never blocks.
func (l *eventLog) record(e event) {
	if l == nil {
		return
	}
	e.truncate()
	if e.Result == "" {
		e.Result = resultOK
	}
	l.mu.Lock()
	defer l.mu.Unlock()
	if l.closed {
		return
	}
	if e.Time.IsZero() {
		e.Time = l.now()
	}
	e.Time = e.Time.UTC()
	if e.Type == eventLoginFailed {
		l.countLoginFailure(e.IP, e.Time)
	}
	e.seq = l.seq + 1
	e.ID = l.boot + "-" + strconv.FormatUint(e.seq, 10)
	select {
	case l.queue <- e:
	default:
		if l.dropped.Add(1); !l.dropping {
			l.dropping = true
			log.Printf("event log: the write queue is full; dropping events until it drains")
		}
		return
	}
	l.dropping = false
	l.seq = e.seq
	l.recent = append(l.recent, e)
	if excess := len(l.recent) - recentEventsKept; excess > 0 {
		l.recent = slices.Delete(l.recent, 0, excess)
	}
	close(l.changed)
	l.changed = make(chan struct{})
}

// countLoginFailure keeps the failed sign-ins of the last loginAlertWindow by address. The caller
// holds l.mu.
func (l *eventLog) countLoginFailure(ip string, at time.Time) {
	if ip == "" {
		return
	}
	recent := l.recentFailures(ip, at)
	if recent == nil && len(l.loginFailures) >= maxTrackedAlertIPs {
		for key := range l.loginFailures {
			l.recentFailures(key, at)
		}
		if len(l.loginFailures) >= maxTrackedAlertIPs {
			return
		}
	}
	l.loginFailures[ip] = append(recent, at)
	if len(l.loginFailures[ip]) == loginAlertThreshold && l.alerted != nil {
		go l.alerted()
	}
}

// recentFailures drops an address's failures older than loginAlertWindow. The caller holds l.mu.
func (l *eventLog) recentFailures(ip string, now time.Time) []time.Time {
	cutoff := now.Add(-loginAlertWindow)
	times := slices.DeleteFunc(l.loginFailures[ip], func(t time.Time) bool { return !t.After(cutoff) })
	if len(times) == 0 {
		delete(l.loginFailures, ip)
		return nil
	}
	l.loginFailures[ip] = times
	return times
}

// loginAlert is an address with too many failed sign-ins, as the overview shows it.
type loginAlert struct {
	IP       string
	Failures int
}

// loginAlerts lists the addresses with at least loginAlertThreshold failed sign-ins in the last
// loginAlertWindow, the most failures first.
func (l *eventLog) loginAlerts() []loginAlert {
	if l == nil {
		return nil
	}
	l.mu.Lock()
	defer l.mu.Unlock()
	now := l.now()
	var alerts []loginAlert
	for ip := range l.loginFailures {
		if failures := len(l.recentFailures(ip, now)); failures >= loginAlertThreshold {
			alerts = append(alerts, loginAlert{IP: ip, Failures: failures})
		}
	}
	slices.SortFunc(alerts, func(a, b loginAlert) int {
		if a.Failures != b.Failures {
			return b.Failures - a.Failures
		}
		return strings.Compare(a.IP, b.IP)
	})
	return alerts
}

// close stops taking events and waits a while for the queued ones to be written.
func (l *eventLog) close() {
	if l == nil {
		return
	}
	l.mu.Lock()
	if l.closed {
		l.mu.Unlock()
		return
	}
	l.closed = true
	close(l.queue)
	l.mu.Unlock()
	select {
	case <-l.done:
	case <-time.After(eventCloseWait):
	}
}

func (l *eventLog) markWritten(seq uint64) {
	l.mu.Lock()
	defer l.mu.Unlock()
	l.written = seq
	close(l.writtenChanged)
	l.writtenChanged = make(chan struct{})
}

// waitWritten waits until the events up to seq were written out, or tried to be, for at most wait.
func (l *eventLog) waitWritten(seq uint64, wait time.Duration) {
	timeout := time.After(wait)
	for {
		l.mu.Lock()
		written, changed := l.written, l.writtenChanged
		l.mu.Unlock()
		if written >= seq {
			return
		}
		select {
		case <-changed:
		case <-timeout:
			return
		}
	}
}

var eventFilePattern = regexp.MustCompile(`^\d{4}-\d{2}-\d{2}\.jsonl$`)

func eventFileName(t time.Time) string {
	return t.UTC().Format(time.DateOnly) + ".jsonl"
}

// write is the writer goroutine: it appends each queued event to its day's file.
func (l *eventLog) write() {
	defer close(l.done)
	var file *os.File
	var day string
	failing := false
	defer func() {
		if file != nil {
			file.Close()
		}
	}()
	if l.dir != "" {
		l.removeExpired()
	}
	cleanup := time.NewTicker(time.Hour)
	defer cleanup.Stop()
	for {
		select {
		case <-cleanup.C:
			if l.dir != "" {
				l.removeExpired()
			}
		case e, ok := <-l.queue:
			if !ok {
				return
			}
			if l.dir == "" {
				l.markWritten(e.seq)
				continue
			}
			name := eventFileName(e.Time)
			if file != nil && name != day {
				file.Close()
				file = nil
				l.removeExpired()
			}
			err := l.append(&file, name, e)
			day = name
			if err != nil {
				if file != nil {
					file.Close()
					file = nil
				}
				if !failing {
					log.Printf("event log: %v; events are not saved until writing works again", err)
				}
			} else if failing {
				log.Printf("event log: writing to %s works again", l.dir)
			}
			failing = err != nil
			l.markWritten(e.seq)
		}
	}
}

// append writes one event to the day's file, opening it first when needed.
func (l *eventLog) append(file **os.File, name string, e event) error {
	line, err := json.Marshal(e)
	if err != nil {
		return err
	}
	if *file == nil {
		if err := os.MkdirAll(l.dir, 0o700); err != nil {
			return err
		}
		if err := os.Chmod(l.dir, 0o700); err != nil {
			return err
		}
		opened, err := os.OpenFile(filepath.Join(l.dir, name),
			os.O_WRONLY|os.O_APPEND|os.O_CREATE|syscall.O_NOFOLLOW, 0o600)
		if err != nil {
			return err
		}
		if err := opened.Chmod(0o600); err != nil {
			opened.Close()
			return err
		}
		*file = opened
	}
	_, err = (*file).Write(append(line, '\n'))
	return err
}

// removeExpired deletes the day files from before the retention period.
func (l *eventLog) removeExpired() {
	entries, err := os.ReadDir(l.dir)
	if err != nil {
		return
	}
	oldest := eventFileName(l.now().UTC().AddDate(0, 0, -eventRetentionDays))
	for _, entry := range entries {
		if name := entry.Name(); eventFilePattern.MatchString(name) && name < oldest {
			if err := os.Remove(filepath.Join(l.dir, name)); err != nil && !errors.Is(err, os.ErrNotExist) {
				log.Printf("event log: remove expired %s: %v", name, err)
			}
		}
	}
}

// eventFilter is what the 「事件」 page filters by. Text fields match any part, ignoring case.
type eventFilter struct {
	// Type is a type, or a category: the part of the types before the dot.
	Type    string
	Account string
	Device  string
	IP      string
	// From and To bound the time, both included; zero leaves that end open.
	From, To time.Time
}

func containsFold(value, part string) bool {
	return strings.Contains(strings.ToLower(value), strings.ToLower(part))
}

func (f eventFilter) matches(e event) bool {
	if f.Type != "" && string(e.Type) != f.Type && !strings.HasPrefix(string(e.Type), f.Type+".") {
		return false
	}
	if f.Account != "" && !containsFold(e.Account, f.Account) && !containsFold(e.PeerAccount, f.Account) {
		return false
	}
	if f.Device != "" && !containsFold(e.Device, f.Device) && !containsFold(e.Peer, f.Device) {
		return false
	}
	if f.IP != "" && !containsFold(e.IP, f.IP) {
		return false
	}
	if !f.From.IsZero() && e.Time.Before(f.From) {
		return false
	}
	return f.To.IsZero() || !e.Time.After(f.To)
}

// mayContain reports whether a day file can hold events the filter matches.
func (f eventFilter) mayContain(name string) bool {
	day := strings.TrimSuffix(name, ".jsonl")
	if !f.From.IsZero() && day < f.From.UTC().Format(time.DateOnly) {
		return false
	}
	return f.To.IsZero() || day <= f.To.UTC().Format(time.DateOnly)
}

// eventPosition is where the log stood: events after it are new.
type eventPosition struct {
	boot string
	seq  uint64
}

func (p eventPosition) String() string { return p.boot + "-" + strconv.FormatUint(p.seq, 10) }

func parseEventPosition(value string) eventPosition {
	boot, seq, ok := strings.Cut(value, "-")
	parsed, err := strconv.ParseUint(seq, 10, 64)
	if !ok || err != nil {
		return eventPosition{}
	}
	return eventPosition{boot: boot, seq: parsed}
}

func (l *eventLog) position() eventPosition {
	if l == nil {
		return eventPosition{}
	}
	l.mu.Lock()
	defer l.mu.Unlock()
	return eventPosition{boot: l.boot, seq: l.seq}
}

// query returns the events the filter matches, the latest first, at most limit of them (0: all), and
// the position they go up to.
func (l *eventLog) query(filter eventFilter, limit int) ([]event, eventPosition) {
	if l == nil {
		return nil, eventPosition{}
	}
	at := l.position()
	l.waitWritten(at.seq, eventQueryWait)
	if l.dir == "" {
		l.mu.Lock()
		defer l.mu.Unlock()
		var matched []event
		for _, e := range slices.Backward(l.recent) {
			if e.seq <= at.seq && filter.matches(e) {
				matched = append(matched, e)
			}
		}
		if limit > 0 && len(matched) > limit {
			matched = matched[:limit]
		}
		return matched, at
	}
	entries, err := os.ReadDir(l.dir)
	if err != nil && !errors.Is(err, os.ErrNotExist) {
		log.Printf("event log: read %s: %v", l.dir, err)
	}
	var names []string
	for _, entry := range entries {
		if eventFilePattern.MatchString(entry.Name()) && entry.Type().IsRegular() && filter.mayContain(entry.Name()) {
			names = append(names, entry.Name())
		}
	}
	slices.Sort(names)
	var matched []event
	for _, name := range slices.Backward(names) {
		day := l.readDay(name, filter, at)
		slices.SortStableFunc(day, func(a, b event) int { return b.Time.Compare(a.Time) })
		matched = append(matched, day...)
		if limit > 0 && len(matched) >= limit {
			return matched[:limit], at
		}
	}
	return matched, at
}

// readDay reads the matching events of one day file, skipping lines that do not decode and the events
// this run recorded after at.
func (l *eventLog) readDay(name string, filter eventFilter, at eventPosition) []event {
	file, err := os.Open(filepath.Join(l.dir, name))
	if err != nil {
		log.Printf("event log: open %s: %v", name, err)
		return nil
	}
	defer file.Close()
	scanner := bufio.NewScanner(file)
	scanner.Buffer(make([]byte, 0, 4096), maxEventLineBytes)
	var matched []event
	for scanner.Scan() {
		var e event
		if json.Unmarshal(scanner.Bytes(), &e) != nil || e.Type == "" {
			continue
		}
		if position := parseEventPosition(e.ID); position.boot == at.boot {
			if position.seq > at.seq {
				continue
			}
			e.seq = position.seq
		}
		if filter.matches(e) {
			matched = append(matched, e)
		}
	}
	slices.Reverse(matched)
	return matched
}

// since returns this run's events after the position, a channel closed at the next event, and the
// position the events go up to. A position of another run starts from the oldest event kept.
func (l *eventLog) since(after eventPosition) ([]event, <-chan struct{}, eventPosition) {
	if l == nil {
		return nil, nil, after
	}
	l.mu.Lock()
	defer l.mu.Unlock()
	from := uint64(0)
	if after.boot == l.boot {
		from = after.seq
	}
	var events []event
	for _, e := range l.recent {
		if e.seq > from {
			events = append(events, e)
		}
	}
	return events, l.changed, eventPosition{boot: l.boot, seq: max(from, l.seq)}
}
