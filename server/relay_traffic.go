package main

import (
	"cmp"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"log"
	"maps"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strings"
	"sync"
	"time"
)

// The relay traffic ledger (DKS-514): the bytes coturn relayed, per UTC day and device, which the admin
// console sums up for the month. It is saved with where coturn's log file was read to in the data
// directory's relay-traffic.json (0600), in one write, so a restart neither counts a line twice nor
// misses one. Each day's totals are also written to the event log's directory as
// relay-traffic-2026-12-01.json (0600), which the event log deletes with its own day files after
// eventRetentionDays (event_files.go).
//
// Only devices the Go service knows get an entry of their own; everything else, whatever username a
// client made up, adds to the one 未归属 number of its day. The ledger keeps the days of the current
// month and of the retention period, so its size does not depend on what reaches coturn.

const (
	relayTrafficStateName = "relay-traffic.json"
	relayTopDeviceCount   = 5
)

var relayDayFilePattern = regexp.MustCompile(`^relay-traffic-\d{4}-\d{2}-\d{2}\.json$`)

func relayDayFileName(day string) string {
	return "relay-traffic-" + day + ".json"
}

// relayCharge is bytes to add to a day: to a device, or to 未归属 when device is the zero deviceID.
type relayCharge struct {
	at     time.Time
	device deviceID
	name   string
	bytes  uint64
}

type relayTrafficState struct {
	// Log is how far coturn's log file is read (relay_log.go).
	Log relayLogPosition `json:"log"`
	// Allocations are coturn's sessions whose ALLOCATE succeeded, by session number (relay_usage.go).
	Allocations map[string]relayAllocation `json:"allocations"`
	// Days are keyed by UTC date, 2026-12-01.
	Days map[string]*relayDay `json:"days"`
	// MalformedLines and SkippedBytes count what could not be read, since the ledger began.
	MalformedLines uint64 `json:"malformedLines,omitempty"`
	SkippedBytes   uint64 `json:"skippedBytes,omitempty"`
}

type relayDay struct {
	UnattributedBytes uint64 `json:"unattributedBytes"`
	// Devices are keyed by role and installation ID (relayDeviceKey).
	Devices map[string]*relayDeviceBytes `json:"devices"`
}

type relayDeviceBytes struct {
	Role           deviceRole `json:"role"`
	InstallationID string     `json:"installationId"`
	// Name is the device's name when it last relayed.
	Name  string `json:"name"`
	Bytes uint64 `json:"bytes"`
}

func relayDeviceKey(id deviceID) string {
	return string(id.role) + ":" + id.installationID
}

func (day *relayDay) total() uint64 {
	total := day.UnattributedBytes
	for _, device := range day.Devices {
		total += device.Bytes
	}
	return total
}

// relayTraffic reads coturn's usage lines and keeps the ledger.
type relayTraffic struct {
	statePath string // "": memory only
	eventsDir string // "": no day files
	logs      *relayLogReader
	now       func() time.Time

	mu    sync.Mutex
	state relayTrafficState
	// Set while a failure is being logged, so it is logged once until things work again.
	readFailing, saveFailing bool
	// unsaved are the days whose day file is not written since they changed.
	unsaved map[string]bool
}

// openRelayTraffic loads the ledger from dataDir and reads coturn's log file in logDir. A ledger that
// cannot be read is logged and started afresh: what coturn's file still holds is read again, and the
// Go service keeps running.
func openRelayTraffic(dataDir, logDir string, now func() time.Time) *relayTraffic {
	t := &relayTraffic{logs: newRelayLogReader(logDir, now), now: now, unsaved: map[string]bool{}}
	t.state = relayTrafficState{Days: map[string]*relayDay{}, Allocations: map[string]relayAllocation{}}
	if dataDir == "" {
		return t
	}
	t.statePath = filepath.Join(dataDir, relayTrafficStateName)
	t.eventsDir = filepath.Join(dataDir, eventLogDirname)
	contents, err := os.ReadFile(t.statePath)
	switch {
	case errors.Is(err, os.ErrNotExist):
	case err != nil:
		log.Printf("relay traffic: read %s: %v; starting a new ledger", t.statePath, err)
	default:
		var loaded relayTrafficState
		if err := json.Unmarshal(contents, &loaded); err != nil {
			log.Printf("relay traffic: %s is damaged (%v); starting a new ledger", t.statePath, err)
			break
		}
		if loaded.Days == nil {
			loaded.Days = map[string]*relayDay{}
		}
		if loaded.Allocations == nil || len(loaded.Allocations) > maxRelayAllocations {
			loaded.Allocations = map[string]relayAllocation{}
		}
		for key, day := range loaded.Days {
			switch {
			case day == nil:
				delete(loaded.Days, key)
			case day.Devices == nil:
				day.Devices = map[string]*relayDeviceBytes{}
			}
		}
		t.state = loaded
	}
	return t
}

// run polls coturn's log file until ctx ends. attribute names the device and session of each line.
func (t *relayTraffic) run(ctx context.Context, interval time.Duration, attribute func([]relayUsage) []relayCharge) {
	ticker := time.NewTicker(interval)
	defer ticker.Stop()
	for {
		t.poll(attribute)
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
		}
	}
}

// poll reads the new lines, adds up their usage, saves the ledger, and only then empties the file when
// it is due (relay_log.go): a ledger that could not be saved leaves it, so a restart reads it again from
// where the last saved ledger says.
func (t *relayTraffic) poll(attribute func([]relayUsage) []relayCharge) {
	t.mu.Lock()
	position := t.state.Log
	allocations := maps.Clone(t.state.Allocations)
	t.mu.Unlock()

	batch, err := t.logs.read(position)
	if t.noteReadFailure(err) {
		return
	}
	now := t.now()
	if batch.reread || batch.skipped > 0 {
		// Lines went unread, and coturn may have restarted in them and numbered its sessions from the
		// start again (DKS-583): forget every session. One that signed in before is 未归属 from then on.
		clear(allocations)
	}
	read := relayLogRead{malformed: batch.malformed, skipped: batch.skipped, position: batch.position, allocations: allocations}
	if !t.apply(attribute(authenticateUsage(batch.lines, allocations, now)), read) || !batch.emptiable {
		return
	}
	tail, emptied, err := t.logs.truncate(batch.position)
	if err != nil {
		log.Printf("relay traffic: empty coturn's log file: %v", err)
	}
	if !emptied || err != nil {
		return
	}
	// A copy again, so apply sees what the tail changed.
	allocations = maps.Clone(allocations)
	charges := attribute(authenticateUsage(tail.lines, allocations, now))
	if tail.skipped > 0 {
		// The same, for what went unread after the tail's lines.
		clear(allocations)
	}
	read = relayLogRead{malformed: tail.malformed, skipped: tail.skipped, allocations: allocations,
		position: relayLogPosition{Inode: batch.position.Inode, EmptiedAt: now.UTC()}}
	t.apply(charges, read)
}

// relayLogRead is what a read changes besides the charges.
type relayLogRead struct {
	malformed   int
	skipped     int64
	position    relayLogPosition
	allocations map[string]relayAllocation
}

// noteReadFailure logs a failure to read coturn's log directory once, and reports whether there was one.
func (t *relayTraffic) noteReadFailure(err error) bool {
	t.mu.Lock()
	defer t.mu.Unlock()
	if err != nil {
		if !t.readFailing {
			log.Printf("relay traffic: read coturn's log file: %v; 中继流量 stops counting until it can be read", err)
		}
		t.readFailing = true
		return true
	}
	if t.readFailing {
		log.Printf("relay traffic: reading coturn's log file works again")
	}
	t.readFailing = false
	return false
}

// apply adds a poll's charges to the ledger and saves it, and reports whether the save worked.
func (t *relayTraffic) apply(charges []relayCharge, batch relayLogRead) bool {
	t.mu.Lock()
	defer t.mu.Unlock()
	touched := false
	for _, charge := range charges {
		if charge.bytes == 0 {
			continue
		}
		key := charge.at.UTC().Format(time.DateOnly)
		day := t.state.Days[key]
		if day == nil {
			day = &relayDay{Devices: map[string]*relayDeviceBytes{}}
			t.state.Days[key] = day
		}
		touched = true
		t.unsaved[key] = true
		if charge.device.role == "" {
			day.UnattributedBytes += charge.bytes
			continue
		}
		device := day.Devices[relayDeviceKey(charge.device)]
		if device == nil {
			device = &relayDeviceBytes{Role: charge.device.role, InstallationID: charge.device.installationID}
			day.Devices[relayDeviceKey(charge.device)] = device
		}
		device.Name = truncateTo(printable(charge.name), maxEventFieldRunes)
		device.Bytes += charge.bytes
	}
	if batch.malformed > 0 {
		log.Printf("relay traffic: %d lines of coturn's log look like usage lines but could not be read", batch.malformed)
	}
	if batch.skipped > 0 {
		log.Printf("relay traffic: skipped %d bytes of coturn's log: more was written than could be read before emptying it",
			batch.skipped)
	}
	t.state.MalformedLines += uint64(batch.malformed)
	t.state.SkippedBytes += uint64(batch.skipped)
	changed := touched || batch.malformed > 0 || batch.skipped > 0 || t.state.Log != batch.position || t.saveFailing ||
		!maps.Equal(t.state.Allocations, batch.allocations)
	t.state.Log = batch.position
	t.state.Allocations = batch.allocations
	t.pruneLocked()
	if !changed {
		return true
	}
	return t.saveLocked()
}

// keptSince is the first day the ledger keeps: the month's first, or the retention period's when it
// reaches further back.
func keptSince(now time.Time) string {
	now = now.UTC()
	monthStart := time.Date(now.Year(), now.Month(), 1, 0, 0, 0, 0, time.UTC)
	retention := now.AddDate(0, 0, 1-eventRetentionDays)
	return min(monthStart.Format(time.DateOnly), retention.Format(time.DateOnly))
}

func (t *relayTraffic) pruneLocked() {
	since := keptSince(t.now())
	for key := range t.state.Days {
		if key < since {
			delete(t.state.Days, key)
		}
	}
}

// saveLocked saves the ledger, then writes the day files of the days changed since they were last
// written. A failure is logged once until a save works again. The caller holds t.mu.
func (t *relayTraffic) saveLocked() bool {
	if t.statePath == "" {
		clear(t.unsaved)
		return true
	}
	err := t.writeStateLocked()
	if err == nil {
		err = t.writeDayFilesLocked()
	}
	if err != nil {
		if !t.saveFailing {
			log.Printf("relay traffic: save: %v; coturn's log file is kept until saving works again", err)
		}
		t.saveFailing = true
		return false
	}
	if t.saveFailing {
		log.Printf("relay traffic: saving works again")
	}
	t.saveFailing = false
	return true
}

func (t *relayTraffic) writeStateLocked() error {
	encoded, err := json.Marshal(t.state)
	if err != nil {
		return err
	}
	return writeFileAtomically(t.statePath, append(encoded, '\n'))
}

// relayDayFile is a day file's contents.
type relayDayFile struct {
	Date              string             `json:"date"`
	TotalBytes        uint64             `json:"totalBytes"`
	UnattributedBytes uint64             `json:"unattributedBytes"`
	Devices           []relayDeviceBytes `json:"devices"`
}

// writeDayFilesLocked writes the changed days' files to the event log's directory, made private and
// refused when it is a symbolic link, as the event log's own files are (event_files.go).
func (t *relayTraffic) writeDayFilesLocked() error {
	if len(t.unsaved) == 0 {
		return nil
	}
	if err := ensurePrivateDirectory(t.eventsDir); err != nil {
		return err
	}
	oldest := t.now().UTC().AddDate(0, 0, 1-eventRetentionDays).Format(time.DateOnly)
	for key := range t.unsaved {
		day := t.state.Days[key]
		if day == nil || key < oldest {
			delete(t.unsaved, key)
			continue
		}
		contents := relayDayFile{Date: key, TotalBytes: day.total(), UnattributedBytes: day.UnattributedBytes}
		for _, device := range day.Devices {
			contents.Devices = append(contents.Devices, *device)
		}
		slices.SortFunc(contents.Devices, func(a, b relayDeviceBytes) int {
			return cmp.Or(cmp.Compare(b.Bytes, a.Bytes), cmp.Compare(relayDeviceKey(deviceID{a.Role, a.InstallationID}),
				relayDeviceKey(deviceID{b.Role, b.InstallationID})))
		})
		encoded, err := json.Marshal(contents)
		if err != nil {
			return err
		}
		if err := writeFileAtomically(filepath.Join(t.eventsDir, relayDayFileName(key)), append(encoded, '\n')); err != nil {
			return err
		}
		delete(t.unsaved, key)
	}
	return nil
}

// ensurePrivateDirectory makes dir, 0700, unless it is there; one that is not a directory of its own,
// a symbolic link among them, is refused.
func ensurePrivateDirectory(dir string) error {
	if err := os.MkdirAll(filepath.Dir(dir), 0o700); err != nil {
		return err
	}
	if err := os.Mkdir(dir, 0o700); err != nil && !errors.Is(err, os.ErrExist) {
		return err
	}
	info, err := os.Lstat(dir)
	if err != nil {
		return err
	}
	if !info.IsDir() {
		return fmt.Errorf("%s is not a directory", dir)
	}
	return os.Chmod(dir, 0o700)
}

// relayTrafficOverview is the overview's 本月中继流量 card.
type relayTrafficOverview struct {
	Month        string
	Total        string
	Unattributed string // "" when nothing is unattributed
	Top          []relayTopDevice
}

type relayTopDevice struct {
	Name  string
	Role  string
	Bytes string
}

// overview sums up the current UTC month: its total and the devices that relayed most.
func (t *relayTraffic) overview() *relayTrafficOverview {
	if t == nil {
		return nil
	}
	now := t.now().UTC()
	month := now.Format("2006-01")
	t.mu.Lock()
	defer t.mu.Unlock()
	var total, unattributed uint64
	devices := map[string]*relayDeviceBytes{}
	// Days are walked in order, so a device's latest name wins.
	keys := make([]string, 0, len(t.state.Days))
	for key := range t.state.Days {
		keys = append(keys, key)
	}
	slices.Sort(keys)
	for _, key := range keys {
		if !strings.HasPrefix(key, month+"-") {
			continue
		}
		day := t.state.Days[key]
		total += day.total()
		unattributed += day.UnattributedBytes
		for deviceKey, device := range day.Devices {
			sum := devices[deviceKey]
			if sum == nil {
				sum = &relayDeviceBytes{Role: device.Role, InstallationID: device.InstallationID}
				devices[deviceKey] = sum
			}
			sum.Name = device.Name
			sum.Bytes += device.Bytes
		}
	}
	ranked := make([]*relayDeviceBytes, 0, len(devices))
	for _, device := range devices {
		ranked = append(ranked, device)
	}
	slices.SortFunc(ranked, func(a, b *relayDeviceBytes) int {
		return cmp.Or(cmp.Compare(b.Bytes, a.Bytes), cmp.Compare(a.Name, b.Name), cmp.Compare(a.InstallationID, b.InstallationID))
	})
	overview := &relayTrafficOverview{Month: fmt.Sprintf("%d 年 %d 月（UTC）", now.Year(), now.Month()), Total: bytesText(total)}
	if unattributed > 0 {
		overview.Unattributed = bytesText(unattributed)
	}
	for _, device := range ranked[:min(len(ranked), relayTopDeviceCount)] {
		overview.Top = append(overview.Top, relayTopDevice{Name: device.Name, Role: roleLabel(device.Role), Bytes: bytesText(device.Bytes)})
	}
	return overview
}

// bytesText words a byte count in binary units, as AWS bills transfer: 「0 B」「512 B」「1.5 MB」「12.3 GB」.
func bytesText(n uint64) string {
	const unit = 1024
	if n < unit {
		return fmt.Sprintf("%d B", n)
	}
	value := float64(n)
	for _, suffix := range []string{"KB", "MB", "GB", "TB"} {
		value /= unit
		if value < unit || suffix == "TB" {
			return fmt.Sprintf("%.1f %s", value, suffix)
		}
	}
	return ""
}
