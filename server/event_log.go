package main

import (
	"crypto/rand"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"
)

// The event log (DKS-513) records what the admin console's 「事件」 page shows: devices coming online
// and going offline, sign-ins, sessions, share codes, the admin's changes and the Go service starting
// and stopping. Events go to one JSONL file per UTC day in the data directory's events/ (0700, files
// 0600), and only the files of the last eventRetentionDays days are kept (event_files.go). The relay
// traffic ledger writes its day totals there too, as relay-traffic-2026-12-01.json (relay_traffic.go).
//
// An event holds only the fields of event: times, names, emails, addresses and reasons. It never holds
// a password, a device credential or its digest, a share code or its digest, a TURN secret, a session
// ID or a resume key, and nothing a device sends is copied into it except its name.
//
// Signaling records events while it holds s.mu, so record never blocks: it hands the event to a
// bounded queue that one goroutine writes out. A full queue drops the event and counts it; a failed
// write is logged once and changes nothing else.
//
// Anyone who can reach the Go service can cause failed sign-ins without signing in (DKS-530), so what
// they cost is bounded: the warning counts them in fixed buckets per address (event_alerts.go),
// failures the sign-in limit does not count are folded into one line per address, reason and minute,
// and each day file stops growing at maxEventFileBytes.

const (
	eventLogDirname = "events"
	// eventRetentionDays day files are kept: today's and the 29 before it.
	eventRetentionDays = 30
	eventQueueSize     = 1024
	// Allow more than two full minutes of summaries while bounding memory during sustained stalls.
	maxPendingFolded = 3 * maxTrackedAlertIPs
	// recentEventsKept bounds the events kept in memory for the page's live updates.
	recentEventsKept = 1000
	// maxEventFieldRunes bounds every text field: a device chooses its own name.
	maxEventFieldRunes = 256
	maxEventLineBytes  = 64 << 10
	// maxEventFileBytes bounds one day file; the events after it are counted, not written.
	maxEventFileBytes = 50 << 20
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
	// eventLogFull is the last line of a day file that reached maxEventFileBytes.
	eventLogFull eventType = "service.eventLogFull"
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
	{eventShareCodeRevoked, "分享码失效"},
	{eventShareCodeUsed, "使用分享码"},
	{eventShareCodeRejected, "分享码被拒"},
	{eventAccountCreated, "创建使用者"},
	{eventAccountDeleted, "删除使用者"},
	{eventPasswordReset, "重置使用者密码"},
	{eventAdminPasswordChanged, "修改 admin 密码"},
	{eventDeviceRemoved, "移除设备"},
	{eventServiceStarted, "Go 服务启动"},
	{eventServiceStopped, "Go 服务停止"},
	{eventLogFull, "事件文件已满"},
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
// works. Only loginWrongPassword and loginAdminWrongPassword count against the sign-in limit, so only
// they are written one line per failure; the others are folded (foldedFailure).
const (
	loginWrongPassword      = "邮箱或密码错误"
	loginAdminWrongPassword = "用户名或密码错误"
	loginRateLimited        = "尝试次数过多，已限速"
	loginCredentialRevoked  = "设备凭证失效"
	loginNoCredential       = "没有设备凭证，需要登录"
)

// Reasons several kinds of event share.
const (
	reasonNotSaved     = "没能保存"
	reasonServiceError = "Go 服务出错"
)

// unknownAccount stands for the email of a failed sign-in that is no account's: it may be anything
// that was typed, a password among them.
const unknownAccount = "未知账号"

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
	// Count is how many more failures of the same address and reason the minute's first line left
	// unwritten (foldedFailure).
	Count int `json:"count,omitempty"`

	seq uint64 // the position in this run's log, from ID
}

// clean keeps every text field to printable characters and maxEventFieldRunes, and the device name a
// failed sign-in's client chose to maxAnonymousDeviceRunes (DKS-540).
func (e *event) clean() {
	for _, field := range []*string{&e.Account, &e.Device, &e.IP, &e.Reason, &e.Peer, &e.PeerAccount, &e.Quality} {
		*field = truncateTo(printable(strings.ToValidUTF8(*field, "?")), maxEventFieldRunes)
	}
	if e.anonymous() {
		e.Device = truncateTo(e.Device, maxAnonymousDeviceRunes)
	}
}

// folds reports whether a failure is folded: one the sign-in limit does not count, which anyone can
// repeat as fast as they can send requests.
func (e event) folds() bool {
	return e.Type == eventLoginFailed && e.Reason != loginWrongPassword && e.Reason != loginAdminWrongPassword
}

type foldKey struct {
	address string // alertAddress
	reason  string
}

// foldedFailure is the failures of one address and reason in one minute after the first, which was
// written: they are written as one line with Count when the minute is over.
type foldedFailure struct {
	minute int64
	count  int
	last   event
}

type eventLog struct {
	dir   string // "": memory only
	now   func() time.Time
	boot  string // tells this run's event IDs from earlier runs'
	queue chan event
	done  chan struct{}
	// dropped counts events that exceeded the write queue or summary backlog capacity;
	// overLimit counts those a full day file turned away.
	dropped   atomic.Uint64
	overLimit atomic.Uint64
	// maxFileBytes is maxEventFileBytes; tests make it smaller.
	maxFileBytes int64
	// alerted runs, on its own goroutine, when an address reaches loginAlertThreshold.
	alerted func()
	// Set while a failure is being logged, so it is logged once (event_files.go).
	cleanupFailing atomic.Bool
	readFailing    atomic.Bool

	mu             sync.Mutex
	closed         bool
	seq            uint64
	written        uint64
	writtenChanged chan struct{}
	recent         []event // the last recentEventsKept, oldest first
	memory         *latestEvents[event]
	changed        chan struct{}
	loginFailures  map[string]*failureBuckets
	// alertEvicted is when a full table last forgot an address with failures (alertsIncomplete).
	alertEvicted time.Time
	folded       map[foldKey]*foldedFailure
	// foldMinute is the latest minute folded; the entries of earlier minutes move to pendingFolded.
	foldMinute    int64
	pendingFolded []event
	foldedThrough uint64 // sequence of the last summary admitted to the queue
	dropping      bool
	eventBudget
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
		now: now, boot: strings.ToLower(rand.Text()[:10]), queue: make(chan event, queueSize), done: make(chan struct{}),
		maxFileBytes: maxEventFileBytes, eventBudget: eventBudget{maxAnonymousBytes: maxAnonymousEventBytes}, writtenChanged: make(chan struct{}), changed: make(chan struct{}),
		loginFailures: make(map[string]*failureBuckets), folded: make(map[foldKey]*foldedFailure),
	}
	if dataDir != "" {
		l.dir = filepath.Join(dataDir, eventLogDirname)
	} else {
		l.memory = newLatestEvents(recentEventsKept, func(e event) time.Time { return e.Time })
	}
	return l
}

// record adds an event, stamped with the current time unless it has one. It never blocks.
func (l *eventLog) record(e event) {
	if l == nil {
		return
	}
	e.clean()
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
	if e.folds() && l.fold(e) {
		return
	}
	l.enqueue(e)
}

// fold reports whether a folded failure is left unwritten for now: it is not the first of its address
// and reason this minute. Once the table holds maxTrackedAlertIPs addresses, the addresses it does not
// hold are folded together as otherAddresses, one entry per reason (DKS-540). A new minute moves
// the earlier minutes' summaries out of the table once. The caller holds l.mu.
func (l *eventLog) fold(e event) bool {
	minute := e.Time.Unix() / 60
	if minute > l.foldMinute {
		l.flushFoldedBefore(minute)
	}
	key := foldKey{address: alertAddress(e.IP), reason: e.Reason}
	folded := l.folded[key]
	if folded == nil && len(l.folded) >= maxTrackedAlertIPs {
		key.address = otherAddresses
		folded = l.folded[key]
	}
	if folded != nil {
		if folded.minute == minute {
			folded.count++
			folded.last = e
			return true
		}
		l.stageFolded(key, folded)
	}
	l.folded[key] = &foldedFailure{minute: minute}
	return false
}

// stageFolded removes an entry from the fold table and saves its summary for later enqueueing.
// What otherAddresses folded names no address or device. The caller holds l.mu.
func (l *eventLog) stageFolded(key foldKey, folded *foldedFailure) {
	delete(l.folded, key)
	if folded.count == 0 {
		return
	}
	if len(l.pendingFolded) == maxPendingFolded {
		l.dropped.Add(1)
		return
	}
	summary := folded.last
	summary.Count = folded.count
	if key.address == otherAddresses {
		summary.IP, summary.Device, summary.Role, summary.Account = otherAddresses, "", "", ""
	}
	l.pendingFolded = append(l.pendingFolded, summary)
}

// flushFoldedBefore stages what the minutes before minute folded. The caller holds l.mu.
func (l *eventLog) flushFoldedBefore(minute int64) {
	l.foldMinute = max(l.foldMinute, minute)
	for key, folded := range l.folded {
		if folded.minute < minute {
			l.stageFolded(key, folded)
		}
	}
}

// flushFolded writes what the minutes that are over folded. The writer runs it every minute.
func (l *eventLog) flushFolded() {
	l.mu.Lock()
	defer l.mu.Unlock()
	if !l.closed {
		l.flushFoldedBefore(l.now().Unix() / 60)
		l.enqueueFolded()
	}
}

// enqueueFolded starts a batch once the previous one was written. At most half the queue can hold
// summaries. During shutdown the queue closes after the final batch is admitted. The caller holds l.mu.
func (l *eventLog) enqueueFolded() {
	if l.written >= l.foldedThrough && len(l.pendingFolded) > 0 {
		batch := min(cap(l.queue)/2, cap(l.queue)-len(l.queue), len(l.pendingFolded))
		if batch == 0 {
			return
		}
		for _, summary := range l.pendingFolded[:batch] {
			l.enqueue(summary)
		}
		l.foldedThrough = l.seq
		clear(l.pendingFolded[:batch])
		l.pendingFolded = l.pendingFolded[batch:]
	}
	if len(l.pendingFolded) == 0 {
		l.pendingFolded = nil
		if l.closed {
			close(l.queue)
		}
	}
}

// enqueue gives the event its ID and queues it, or drops and counts it when the queue is full. The
// caller holds l.mu.
func (l *eventLog) enqueue(e event) {
	e.seq = l.seq + 1
	e.ID = l.boot + "-" + strconv.FormatUint(e.seq, 10)
	select {
	case l.queue <- e:
	default:
		if l.dropped.Add(1); !l.dropping {
			l.dropping = true
			logEventProblem("the write queue is full; dropping events until it drains")
		}
		return
	}
	l.dropping = false
	l.seq = e.seq
	l.recent = append(l.recent, e)
	if excess := len(l.recent) - recentEventsKept; excess > 0 {
		l.recent = l.recent[excess:]
	}
	close(l.changed)
	l.changed = make(chan struct{})
}

// close writes what is folded, stops taking events and waits a while for the queued ones to be written.
func (l *eventLog) close() {
	if l == nil {
		return
	}
	l.mu.Lock()
	if l.closed {
		l.mu.Unlock()
		return
	}
	for key, folded := range l.folded {
		l.stageFolded(key, folded)
	}
	l.closed = true
	l.enqueueFolded()
	l.mu.Unlock()
	select {
	case <-l.done:
	case <-time.After(eventCloseWait):
	}
}

func (l *eventLog) markWritten(e event) {
	l.mu.Lock()
	defer l.mu.Unlock()
	l.written = e.seq
	if l.memory != nil {
		l.memory.add(e)
	}
	close(l.writtenChanged)
	l.writtenChanged = make(chan struct{})
	if len(l.pendingFolded) > 0 {
		l.enqueueFolded()
	}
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
