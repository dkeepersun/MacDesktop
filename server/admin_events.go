package main

import (
	"encoding/csv"
	"encoding/json"
	"fmt"
	"html/template"
	"log"
	"net/http"
	"net/url"
	"strings"
	"time"
)

// The admin console's 「事件」 page (DKS-513): the latest eventPageLimit events of the event log that
// match its filter, the newest first, with the events recorded after it appended through the /events
// stream, and the same filter exported as CSV. html/template escapes everything the page shows; the
// stream's rows are built with textContent.

const eventPageLimit = 200

// eventCSVLimit bounds an export: the latest this many matching events, oldest first, then a note
// when there were more.
const eventCSVLimit = 100_000

// consoleEvent is one event as the page, its stream and the CSV show it.
type consoleEvent struct {
	ID        string    `json:"id"`
	Time      time.Time `json:"time"`
	Type      eventType `json:"type"`
	TypeLabel string    `json:"typeLabel"`
	Account   string    `json:"account"`
	Device    string    `json:"device"`
	Role      string    `json:"role"`
	IP        string    `json:"ip"`
	Result    string    `json:"result"`
	Failed    bool      `json:"failed"`
	Reason    string    `json:"reason"`
	Detail    string    `json:"detail"`
}

func roleLabel(role deviceRole) string {
	switch role {
	case roleHost:
		return "主机"
	case roleController:
		return "控制端"
	default:
		return ""
	}
}

func showEvent(e event) consoleEvent {
	var details []string
	if e.Peer != "" {
		peer := strings.TrimSpace(roleLabel(e.PeerRole) + " " + e.Peer)
		if e.PeerAccount != "" {
			peer += "（" + e.PeerAccount + "）"
		}
		details = append(details, peer)
	} else if e.PeerAccount != "" {
		details = append(details, "账号 "+e.PeerAccount)
	}
	if e.DurationSeconds != nil {
		details = append(details, "时长 "+durationText(time.Duration(*e.DurationSeconds)*time.Second))
	}
	if e.Quality != "" {
		details = append(details, "最后统计 "+e.Quality)
	}
	if e.Count > 0 {
		details = append(details, fmt.Sprintf("同一分钟内又有 %d 次", e.Count))
	}
	return consoleEvent{
		ID: e.ID, Time: e.Time, Type: e.Type, TypeLabel: e.Type.label(), Account: e.Account, Device: e.Device,
		Role: roleLabel(e.Role), IP: e.IP, Result: e.Result.label(), Failed: e.Result != resultOK, Reason: e.Reason,
		Detail: strings.Join(details, " · "),
	}
}

// eventFilterForm is the filter as the page's form holds it.
type eventFilterForm struct {
	Type, Account, Device, IP, From, To string
}

func parseEventFilter(values url.Values) (eventFilter, eventFilterForm) {
	form := eventFilterForm{
		Type: values.Get("type"), Account: strings.TrimSpace(values.Get("account")),
		Device: strings.TrimSpace(values.Get("device")), IP: strings.TrimSpace(values.Get("ip")),
		From: values.Get("from"), To: values.Get("to"),
	}
	filter := eventFilter{Type: form.Type, Account: form.Account, Device: form.Device, IP: form.IP}
	if !knownEventFilterType(form.Type) {
		filter.Type, form.Type = "", ""
	}
	// The page sends both ends as RFC 3339 times; one that does not parse leaves that end open.
	if from, err := time.Parse(time.RFC3339Nano, form.From); err == nil {
		filter.From = from
	} else {
		form.From = ""
	}
	if to, err := time.Parse(time.RFC3339Nano, form.To); err == nil {
		filter.To = to
	} else {
		form.To = ""
	}
	return filter, form
}

func knownEventFilterType(value string) bool {
	if value == "" {
		return true
	}
	for _, category := range eventCategories {
		if category.Category == value {
			return true
		}
	}
	for _, known := range eventTypes {
		if string(known.Type) == value {
			return true
		}
	}
	return false
}

// query encodes the filter for the CSV link and the stream.
func (form eventFilterForm) query() url.Values {
	values := url.Values{}
	for key, value := range map[string]string{
		"type": form.Type, "account": form.Account, "device": form.Device, "ip": form.IP, "from": form.From, "to": form.To,
	} {
		if value != "" {
			values.Set(key, value)
		}
	}
	return values
}

type eventTypeOption struct {
	Value, Label string
	Selected     bool
}

// consoleEventsPage is the 「事件」 page.
type consoleEventsPage struct {
	Filter     eventFilterForm
	Categories []eventTypeOption
	Types      []eventTypeOption
	Rows       []consoleEvent
	Limit      int
	// Position is where the rows end; the stream sends the events after it.
	Position string
	// CSVHref exports the same filter. It is built from url.Values, so the template need not escape it.
	CSVHref   template.URL
	LiveQuery string
	Filtered  bool
	// Dropped counts events lost to write congestion since the Go service started.
	// OverLimit counts events a full day file left out.
	Dropped   uint64
	OverLimit uint64
	// AnonymousOverLimit counts the failed sign-ins their used-up share of a day left out.
	AnonymousOverLimit uint64
	AnonymousLimit     string
	// CSVLimit is how many events an export holds at most.
	CSVLimit int
	// FileLimitMB is the limit of a day file.
	FileLimitMB int64
}

func (c *adminConsole) serveEventLog(w http.ResponseWriter, r *http.Request) {
	_, session := c.session(r)
	if session == nil || c.accounts.adminMustChangePassword() {
		http.Redirect(w, r, "/", http.StatusSeeOther)
		return
	}
	c.mu.Lock()
	csrf := session.csrf
	c.mu.Unlock()
	filter, form := parseEventFilter(r.URL.Query())
	events, at := c.signaling.events.query(filter, eventPageLimit)
	page := &consoleEventsPage{
		Filter: form, Limit: eventPageLimit, Position: at.String(), Filtered: len(form.query()) > 0,
		CSVLimit: c.csvLimit,
	}
	if events := c.signaling.events; events != nil {
		page.Dropped, page.OverLimit = events.dropped.Load(), events.overLimit.Load()
		page.AnonymousOverLimit, page.AnonymousLimit = events.anonymousOverLimit.Load(), sizeText(events.maxAnonymousBytes)
		page.FileLimitMB = events.maxFileBytes >> 20
	}
	for _, category := range eventCategories {
		page.Categories = append(page.Categories, eventTypeOption{
			Value: category.Category, Label: "全部" + category.Label, Selected: form.Type == category.Category,
		})
	}
	for _, known := range eventTypes {
		page.Types = append(page.Types, eventTypeOption{
			Value: string(known.Type), Label: known.Label, Selected: form.Type == string(known.Type),
		})
	}
	for _, e := range events {
		page.Rows = append(page.Rows, showEvent(e))
	}
	query := form.query()
	page.CSVHref = template.URL("/event-log.csv")
	if encoded := query.Encode(); encoded != "" {
		page.CSVHref += template.URL("?" + encoded)
	}
	query.Set("log", at.String())
	page.LiveQuery = query.Encode()
	c.render(w, http.StatusOK, consolePage{Mode: "events", CSRF: csrf, Events: page})
}

// csvCell keeps a spreadsheet from reading a cell as a formula: a cell that starts with one of
// = + - @ (or a tab or carriage return, which some spreadsheets skip) gets a leading '.
func csvCell(value string) string {
	if value != "" && strings.ContainsRune("=+-@\t\r", rune(value[0])) {
		return "'" + value
	}
	return value
}

var eventCSVHeader = []string{"时间（UTC）", "类型", "账号", "设备", "设备类型", "来源 IP", "结果", "原因", "详情"}

// serveEventCSV exports the latest csvLimit events the filter matches, oldest first, as it reads them,
// and ends with a note when more matched.
func (c *adminConsole) serveEventCSV(w http.ResponseWriter, r *http.Request) {
	if !c.signedInAdmin(r) {
		http.Error(w, "Unauthorized", http.StatusUnauthorized)
		return
	}
	filter, _ := parseEventFilter(r.URL.Query())
	w.Header().Set("Content-Type", "text/csv; charset=utf-8")
	w.Header().Set("Cache-Control", "no-store")
	w.Header().Set("X-Content-Type-Options", "nosniff")
	w.Header().Set("Content-Disposition",
		fmt.Sprintf(`attachment; filename="mac-desktop-events-%s.csv"`, c.now().UTC().Format("20060102-150405")))
	// The byte order mark makes spreadsheets read the file as UTF-8.
	if _, err := w.Write([]byte{0xEF, 0xBB, 0xBF}); err != nil {
		return
	}
	out := csv.NewWriter(w)
	out.Write(eventCSVHeader)
	total, err := c.signaling.events.export(filter, c.csvLimit, func(e event) error {
		shown := showEvent(e)
		row := []string{shown.Time.Format(time.RFC3339), shown.TypeLabel, shown.Account, shown.Device, shown.Role,
			shown.IP, shown.Result, shown.Reason, shown.Detail}
		for i := range row {
			row[i] = csvCell(row[i])
		}
		return out.Write(row)
	})
	if err == nil && total > c.csvLimit {
		note := make([]string, len(eventCSVHeader))
		note[0] = fmt.Sprintf("只导出了最新的 %d 条，符合条件的共有 %d 条。请缩小时间范围再导出。", c.csvLimit, total)
		err = out.Write(note)
	}
	out.Flush()
	if err == nil {
		err = out.Error()
	}
	if err != nil {
		log.Printf("export events: %v", err)
	}
}

// streamEventLog sends the events recorded after the position in the "log" parameter (or the stream's
// Last-Event-ID after a reconnect) that match the filter in the other parameters, as "log" events
// with the row as JSON. Like the revision stream, it ends once the session is signed out.
func (c *adminConsole) streamEventLog(w http.ResponseWriter, r *http.Request, response *http.ResponseController,
	recheck *time.Ticker) {
	filter, _ := parseEventFilter(r.URL.Query())
	after := parseEventPosition(r.URL.Query().Get("log"))
	if last := r.Header.Get("Last-Event-ID"); last != "" {
		after = parseEventPosition(last)
	}
	if _, err := fmt.Fprint(w, ": event log\n\n"); err != nil {
		return
	}
	for {
		events, changed, at := c.signaling.events.since(after)
		for _, e := range events {
			if !filter.matches(e) {
				continue
			}
			data, err := json.Marshal(showEvent(e))
			if err != nil {
				continue
			}
			if _, err := fmt.Fprintf(w, "id: %s\nevent: log\ndata: %s\n\n", e.ID, data); err != nil {
				return
			}
		}
		after = at
		if err := response.Flush(); err != nil {
			return
		}
		for waiting := true; waiting; {
			select {
			case <-r.Context().Done():
				return
			case <-changed:
				waiting = false
			case <-recheck.C:
			}
			if !c.signedInAdmin(r) {
				return
			}
		}
	}
}

// adminEvent is an event the admin causes from the console.
func (c *adminConsole) adminEvent(r *http.Request, kind eventType, account string) event {
	return event{Type: kind, Account: account, Device: adminConsoleDevice, IP: sourceAddress(r).IP}
}

func (c *adminConsole) recordAdminChange(r *http.Request, kind eventType, account string, result eventResult, reason string) {
	e := c.adminEvent(r, kind, account)
	e.Result, e.Reason = result, reason
	c.signaling.events.record(e)
}

// deviceOwner names a device and the email of its account, for the event of its removal.
func (c *adminConsole) deviceOwner(id deviceID) (name, email string) {
	for _, d := range c.accounts.credentialedDevices() {
		if d.Role == id.role && d.InstallationID == id.installationID {
			name, email = d.Name, c.accounts.accountEmail(d.AccountID)
		}
	}
	if registered := c.signaling.deviceName(id); registered != "" {
		name = registered
	}
	return name, email
}
