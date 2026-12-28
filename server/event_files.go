package main

import (
	"bufio"
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"net/netip"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strings"
	"syscall"
	"time"
)

// The event log's day files: writing them, deleting the expired ones, and reading them for the page and
// the CSV export one line at a time, so a big day costs no more memory than the events kept from it.

// eventFullReserve keeps room in a full day file for its last line, the eventLogFull event.
const eventFullReserve = 4 << 10

var eventFilePattern = regexp.MustCompile(`^\d{4}-\d{2}-\d{2}\.jsonl$`)

func eventFileName(t time.Time) string {
	return t.UTC().Format(time.DateOnly) + ".jsonl"
}

func logEventProblem(format string, args ...any) {
	log.Printf("event log: "+format, args...)
}

// checkDirectory refuses an events/ that is not a directory of its own, a symbolic link among them,
// so nothing is written, read or deleted through it.
func (l *eventLog) checkDirectory() error {
	info, err := os.Lstat(l.dir)
	if err != nil {
		return err
	}
	if !info.IsDir() {
		return fmt.Errorf("%s is not a directory", l.dir)
	}
	return nil
}

// dayFile is the day file the writer has open.
type dayFile struct {
	name string
	file *os.File
	size int64
	// anonymousSize is what the day's failed sign-ins take of it (maxAnonymousBytes).
	anonymousSize int64
	// full and anonymousFull are set once the file or the failed sign-ins' share reached its limit,
	// with an eventLogFull line saying so; the Logged ones once that was logged.
	full, anonymousFull               bool
	limitLogged, anonymousLimitLogged bool
}

func (d *dayFile) close() {
	if d.file != nil {
		d.file.Close()
		d.file = nil
	}
}

// write is the writer goroutine: it appends each queued event to its day's file.
func (l *eventLog) write() {
	defer close(l.done)
	var day dayFile
	defer day.close()
	failing := false
	if l.dir != "" {
		l.removeExpired()
	}
	cleanup := time.NewTicker(time.Hour)
	defer cleanup.Stop()
	folding := time.NewTicker(time.Minute)
	defer folding.Stop()
	for {
		select {
		case <-cleanup.C:
			if l.dir != "" {
				l.removeExpired()
			}
		case <-folding.C:
			l.flushFolded()
		case e, ok := <-l.queue:
			if !ok {
				return
			}
			if l.dir == "" {
				l.markWritten(e.seq)
				continue
			}
			if name := eventFileName(e.Time); name != day.name {
				day.close()
				day = dayFile{name: name}
				l.removeExpired()
			}
			err := l.append(&day, e)
			if err != nil {
				day.close()
				if !failing {
					logEventProblem("%v; events are not saved until writing works again", err)
				}
			} else if failing {
				logEventProblem("writing to %s works again", l.dir)
			}
			failing = err != nil
			l.markWritten(e.seq)
		}
	}
}

// append writes one event to its day's file, opening the file first when needed. Once the file is full
// it writes an eventLogFull line instead, once, and then only counts what it leaves out. Failed sign-ins
// do the same within their share of the file, maxAnonymousBytes, which leaves the rest of the file to
// everything else (DKS-540).
func (l *eventLog) append(day *dayFile, e event) error {
	line, err := json.Marshal(e)
	if err != nil {
		return err
	}
	if day.file == nil {
		if err := l.open(day); err != nil {
			return err
		}
	}
	size := int64(len(line)) + 1
	if !day.full && day.size+size > l.maxFileBytes-eventFullReserve {
		day.full = true
		if err := l.writeFull(day, e, fullDayReason(l.maxFileBytes)); err != nil {
			return err
		}
	}
	if day.full {
		l.overLimit.Add(1)
		if !day.limitLogged {
			day.limitLogged = true
			logEventProblem("%s reached its limit of %d bytes; the day's later events are counted, not saved",
				day.name, l.maxFileBytes)
		}
		return nil
	}
	if !e.anonymous() {
		return l.writeLine(day, line)
	}
	if !day.anonymousFull && day.anonymousSize+size > l.maxAnonymousBytes {
		day.anonymousFull = true
		if err := l.writeFull(day, e, anonymousLimitReason(l.maxAnonymousBytes)); err != nil {
			return err
		}
	}
	if day.anonymousFull {
		l.anonymousOverLimit.Add(1)
		if !day.anonymousLimitLogged {
			day.anonymousLimitLogged = true
			logEventProblem("%s: failed sign-ins used their share of %d bytes; the day's later ones are counted, not saved",
				day.name, l.maxAnonymousBytes)
		}
		return nil
	}
	day.anonymousSize += size
	return l.writeLine(day, line)
}

// writeFull writes the eventLogFull line that says why the events after e are left out.
func (l *eventLog) writeFull(day *dayFile, e event, reason string) error {
	line, err := json.Marshal(event{ID: e.ID, Time: e.Time, Type: eventLogFull, Result: resultFailed, Reason: reason})
	if err != nil {
		return err
	}
	return l.writeLine(day, line)
}

func (l *eventLog) writeLine(day *dayFile, line []byte) error {
	written, err := day.file.Write(append(line, '\n'))
	day.size += int64(written)
	return err
}

// measure reads a day file the writer reopens, once, for what it already holds: the bytes of its failed
// sign-ins and the eventLogFull lines, so a restart neither overruns a share nor says a second time
// that it is used up.
func (l *eventLog) measure(day *dayFile) error {
	scanner := bufio.NewScanner(io.NewSectionReader(day.file, 0, day.size))
	scanner.Buffer(make([]byte, 0, 4096), maxEventLineBytes)
	for scanner.Scan() {
		line := scanner.Bytes()
		switch {
		case bytes.Contains(line, []byte(`"type":"`+string(eventLoginFailed)+`"`)):
			day.anonymousSize += int64(len(line)) + 1
		case bytes.Contains(line, []byte(`"type":"`+string(eventLogFull)+`"`)):
			var full event
			if json.Unmarshal(line, &full) == nil {
				day.full = day.full || strings.HasPrefix(full.Reason, fullDayPrefix)
				day.anonymousFull = day.anonymousFull || strings.HasPrefix(full.Reason, fullAnonymousPrefix)
			}
		}
	}
	return scanner.Err()
}

// open opens the day's file for appending, private and not through a symbolic link. A last line that
// a failed write cut short is ended first, so the next event starts a line of its own.
func (l *eventLog) open(day *dayFile) error {
	if err := os.MkdirAll(filepath.Dir(l.dir), 0o700); err != nil {
		return err
	}
	if err := l.checkDirectory(); errors.Is(err, os.ErrNotExist) {
		if err := os.Mkdir(l.dir, 0o700); err != nil && !errors.Is(err, os.ErrExist) {
			return err
		}
	}
	if err := l.checkDirectory(); err != nil {
		return err
	}
	if err := os.Chmod(l.dir, 0o700); err != nil {
		return err
	}
	file, err := os.OpenFile(filepath.Join(l.dir, day.name), os.O_RDWR|os.O_APPEND|os.O_CREATE|syscall.O_NOFOLLOW, 0o600)
	if err != nil {
		return err
	}
	info, err := file.Stat()
	if err == nil {
		err = file.Chmod(0o600)
	}
	if err == nil && info.Size() > 0 {
		last := make([]byte, 1)
		if _, err = file.ReadAt(last, info.Size()-1); err == nil && last[0] != '\n' {
			_, err = file.Write([]byte{'\n'})
		}
	}
	if err != nil {
		file.Close()
		return err
	}
	day.file = file
	day.size, _ = file.Seek(0, io.SeekEnd)
	day.full = day.size > l.maxFileBytes-eventFullReserve
	day.anonymousSize = 0
	day.anonymousFull = false
	if err := l.measure(day); err != nil {
		day.close()
		return err
	}
	return nil
}

// removeExpired deletes the day files from before the retention period, and the relay traffic ledger's
// day totals with them (DKS-514). A failure is logged once until a cleanup works again.
func (l *eventLog) removeExpired() {
	if l.checkDirectory() != nil {
		return
	}
	entries, err := os.ReadDir(l.dir)
	if err != nil {
		return
	}
	oldestDay := l.now().UTC().AddDate(0, 0, 1-eventRetentionDays)
	oldest, oldestRelay := eventFileName(oldestDay), relayDayFileName(oldestDay.Format(time.DateOnly))
	var failure error
	for _, entry := range entries {
		name := entry.Name()
		if eventFilePattern.MatchString(name) && name < oldest || relayDayFilePattern.MatchString(name) && name < oldestRelay {
			if err := os.Remove(filepath.Join(l.dir, name)); err != nil && !errors.Is(err, os.ErrNotExist) {
				failure = err
			}
		}
	}
	if failure == nil {
		l.cleanupFailing.Store(false)
	} else if l.cleanupFailing.CompareAndSwap(false, true) {
		logEventProblem("remove expired day files: %v", failure)
	}
}

// eventFilter is what the 「事件」 page filters by. Text fields match any part, ignoring case.
type eventFilter struct {
	// Type is a type, or a category: the part of the types before the dot.
	Type    string
	Account string
	Device  string
	// IP matches any part of the address, or, written as a prefix such as 2001:db8:1:2::/64 (as the
	// warning names IPv6 addresses), the addresses in it.
	IP string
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
	if f.IP != "" && !f.matchesIP(e.IP) {
		return false
	}
	if !f.From.IsZero() && e.Time.Before(f.From) {
		return false
	}
	return f.To.IsZero() || !e.Time.After(f.To)
}

func (f eventFilter) matchesIP(ip string) bool {
	if prefix, err := netip.ParsePrefix(f.IP); err == nil {
		address, err := netip.ParseAddr(ip)
		return err == nil && prefix.Masked().Contains(address.Unmap())
	}
	return containsFold(ip, f.IP)
}

// mayContain reports whether a day file can hold events the filter matches.
func (f eventFilter) mayContain(name string) bool {
	day := strings.TrimSuffix(name, ".jsonl")
	if !f.From.IsZero() && day < f.From.UTC().Format(time.DateOnly) {
		return false
	}
	return f.To.IsZero() || day <= f.To.UTC().Format(time.DateOnly)
}

// dayFiles lists the day files the filter may match, oldest first. Failing to read events/ is logged
// once until it works again.
func (l *eventLog) dayFiles(filter eventFilter) []string {
	err := l.checkDirectory()
	var entries []os.DirEntry
	if err == nil {
		entries, err = os.ReadDir(l.dir)
	}
	if err != nil && !errors.Is(err, os.ErrNotExist) {
		if l.readFailing.CompareAndSwap(false, true) {
			logEventProblem("read %s: %v", l.dir, err)
		}
		return nil
	}
	l.readFailing.Store(false)
	var names []string
	for _, entry := range entries {
		if eventFilePattern.MatchString(entry.Name()) && entry.Type().IsRegular() && filter.mayContain(entry.Name()) {
			names = append(names, entry.Name())
		}
	}
	slices.Sort(names)
	return names
}

// openDay opens a day file for reading, not through a symbolic link; nil when it cannot.
func (l *eventLog) openDay(name string) *os.File {
	file, err := os.OpenFile(filepath.Join(l.dir, name), os.O_RDONLY|syscall.O_NOFOLLOW, 0)
	if err != nil {
		return nil
	}
	return file
}

// scanEvents calls each for the events of one day file that the filter matches, in the order they were
// written, until it returns false. It skips lines that do not decode and the events this run recorded
// after at, and reports whether each asked to go on.
func scanEvents(file io.Reader, filter eventFilter, at eventPosition, each func(event) bool) bool {
	scanner := bufio.NewScanner(file)
	scanner.Buffer(make([]byte, 0, 4096), maxEventLineBytes)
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
		if filter.matches(e) && !each(e) {
			return false
		}
	}
	return true
}

// recentUpTo is the events kept in memory up to at, for a log without files.
func (l *eventLog) recentUpTo(at eventPosition) []event {
	l.mu.Lock()
	defer l.mu.Unlock()
	return slices.DeleteFunc(slices.Clone(l.recent), func(e event) bool { return e.seq > at.seq })
}

// settled is the position of the events recorded so far, once they are written, or tried to be.
func (l *eventLog) settled() eventPosition {
	at := l.position()
	l.waitWritten(at.seq, eventQueryWait)
	return at
}

// query returns the events the filter matches, the latest first, at most limit of them (0: all), and
// the position they go up to. It keeps at most limit events of each day it reads, the day's latest, and
// stops at the day that makes up the limit.
func (l *eventLog) query(filter eventFilter, limit int) ([]event, eventPosition) {
	if l == nil {
		return nil, eventPosition{}
	}
	at := l.settled()
	var matched []event
	// keep adds the latest events read reads that still fit, and reports whether the limit is reached.
	keep := func(read func(each func(event) bool)) bool {
		room := 0
		if limit > 0 {
			room = limit - len(matched)
		}
		latest := newEventRing(room)
		read(func(e event) bool { latest.add(e); return true })
		kept := latest.events()
		slices.Reverse(kept)
		slices.SortStableFunc(kept, func(a, b event) int { return b.Time.Compare(a.Time) })
		matched = append(matched, kept...)
		return limit > 0 && len(matched) >= limit
	}
	if l.dir == "" {
		keep(func(each func(event) bool) {
			for _, e := range l.recentUpTo(at) {
				if filter.matches(e) {
					each(e)
				}
			}
		})
		return matched, at
	}
	for _, name := range slices.Backward(l.dayFiles(filter)) {
		file := l.openDay(name)
		if file == nil {
			continue
		}
		done := keep(func(each func(event) bool) { scanEvents(file, filter, at, each) })
		file.Close()
		if done {
			break
		}
	}
	return matched, at
}

// eventRing keeps the last size events added, or all of them when size is 0.
type eventRing struct {
	size   int
	kept   []event
	oldest int
}

func newEventRing(size int) *eventRing {
	return &eventRing{size: size, kept: make([]event, 0, min(max(size, 1), 1024))}
}

func (r *eventRing) add(e event) {
	if r.size == 0 || len(r.kept) < r.size {
		r.kept = append(r.kept, e)
		return
	}
	r.kept[r.oldest] = e
	r.oldest = (r.oldest + 1) % r.size
}

// events returns the kept events in the order they were added.
func (r *eventRing) events() []event {
	return append(slices.Clone(r.kept[r.oldest:]), r.kept[:r.oldest]...)
}

// export calls each for the latest limit events the filter matches, oldest first, reading the day files
// twice, one line at a time: first to count them, then to hand them over. Both reads go through the
// files it opened first, so a day that expires in between is still read the second time (DKS-540). It
// returns how many match.
func (l *eventLog) export(filter eventFilter, limit int, each func(event) error) (int, error) {
	if l == nil {
		return 0, nil
	}
	at := l.settled()
	var read func(func(event) bool)
	if l.dir == "" {
		recent := l.recentUpTo(at)
		read = func(each func(event) bool) {
			for _, e := range recent {
				if filter.matches(e) && !each(e) {
					return
				}
			}
		}
	} else {
		var files []*os.File
		for _, name := range l.dayFiles(filter) {
			if file := l.openDay(name); file != nil {
				files = append(files, file)
			}
		}
		defer func() {
			for _, file := range files {
				file.Close()
			}
		}()
		read = func(each func(event) bool) {
			for _, file := range files {
				if _, err := file.Seek(0, io.SeekStart); err != nil || !scanEvents(file, filter, at, each) {
					return
				}
			}
		}
	}
	total := 0
	read(func(event) bool { total++; return true })
	if l.betweenExportReads != nil {
		l.betweenExportReads()
	}
	skip := max(0, total-limit)
	var failed error
	seen := 0
	read(func(e event) bool {
		if seen++; seen <= skip {
			return true
		}
		if seen > total {
			return false // today's file grew between the two reads
		}
		failed = each(e)
		return failed == nil
	})
	return total, failed
}
