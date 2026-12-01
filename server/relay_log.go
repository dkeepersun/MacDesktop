package main

import (
	"bufio"
	"errors"
	"io"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"syscall"
	"time"
)

// Reading coturn's log files for usage lines (DKS-514). coturn runs with
// log-file=/var/log/mac-desktop-turn/turn.log and writes one file per day, turn_2026-12-01.log, switching
// at midnight; after a restart it appends to the day's file. The Go service remembers how far it read
// each file, so it reads every line once, and empties the files it has read to their end, so the files
// stay small however much anyone makes coturn log: that includes requests that never sign in, which
// coturn logs too with `verbose`. It may empty them because they are writable by the mac-desktop-turn
// group (deploy/mac-desktop-turn.service).

var coturnLogFilePattern = regexp.MustCompile(`^turn_\d{4}-\d{2}-\d{2}\.log$`)

const (
	// relayPollInterval is how often the Go service reads the new lines.
	relayPollInterval = 10 * time.Second
	// maxRelayReadBytes bounds what one poll reads; the rest waits for the next poll.
	maxRelayReadBytes = 8 << 20
	// relayTruncateAfter is how big the file coturn writes to may grow, read to its end, before it is
	// emptied. Files of earlier days are emptied once read to their end.
	relayTruncateAfter = 64 << 20
	// relaySkipBeyond is the most of one file left unread that is still read. Beyond it the file is
	// skipped and emptied: that much logging in 10 seconds is a flood, not sessions.
	relaySkipBeyond = 256 << 20
	// maxRelayLineLength bounds a line; coturn's own lines are at most 1 KiB.
	maxRelayLineLength = 4 << 10
	// maxRelayLogFiles bounds the files read, the newest ones; tmpfiles deletes them after 7 days.
	maxRelayLogFiles = 32
)

type relayLogReader struct {
	dir string
	now func() time.Time
	// The limits above; tests make them smaller.
	maxReadBytes, truncateAfter, skipBeyond int64
}

func newRelayLogReader(dir string, now func() time.Time) *relayLogReader {
	return &relayLogReader{dir: dir, now: now, maxReadBytes: maxRelayReadBytes, truncateAfter: relayTruncateAfter,
		skipBeyond: relaySkipBeyond}
}

// relayLogBatch is what one poll read.
type relayLogBatch struct {
	usages []relayUsage
	// malformed counts the lines that look like usage lines but are not; skipped the bytes left unread.
	malformed int
	skipped   int64
	// offsets is how far each file present is read; files gone from the directory are left out.
	offsets map[string]int64
	// finished are the files read to their end that may be emptied, with the size they were read to.
	finished []relayLogFile
}

type relayLogFile struct {
	name string
	size int64
}

// read reads the lines added since offsets, at most maxReadBytes of them. A last line coturn has not
// finished is left for the next poll.
func (r *relayLogReader) read(offsets map[string]int64) (relayLogBatch, error) {
	batch := relayLogBatch{offsets: make(map[string]int64)}
	info, err := os.Lstat(r.dir)
	if err != nil {
		return batch, err
	}
	if !info.IsDir() {
		return batch, errors.New(r.dir + " is not a directory")
	}
	entries, err := os.ReadDir(r.dir)
	if err != nil {
		return batch, err
	}
	var names []string
	for _, entry := range entries {
		if coturnLogFilePattern.MatchString(entry.Name()) && entry.Type().IsRegular() {
			names = append(names, entry.Name())
		}
	}
	slices.Sort(names)
	if len(names) > maxRelayLogFiles {
		names = names[len(names)-maxRelayLogFiles:]
	}
	budget := r.maxReadBytes
	for i, name := range names {
		newest := i == len(names)-1
		offset, size, err := r.readFile(name, offsets[name], newest, &budget, &batch)
		if err != nil {
			// Keep where this file was; the others are still read.
			batch.offsets[name] = offsets[name]
			continue
		}
		batch.offsets[name] = offset
		if size > 0 && offset == size && (!newest || size >= r.truncateAfter) {
			batch.finished = append(batch.finished, relayLogFile{name: name, size: size})
		}
	}
	return batch, nil
}

// readFile reads one file from offset and returns how far it got and the size it read to.
func (r *relayLogReader) readFile(name string, offset int64, newest bool, budget *int64, batch *relayLogBatch) (int64, int64, error) {
	file, err := os.OpenFile(filepath.Join(r.dir, name), os.O_RDONLY|syscall.O_NOFOLLOW, 0)
	if err != nil {
		return offset, 0, err
	}
	defer file.Close()
	info, err := file.Stat()
	if err != nil {
		return offset, 0, err
	}
	size := info.Size()
	if offset > size || offset < 0 {
		// Emptied since: read it again from the start.
		offset = 0
	}
	if unread := size - offset; unread > r.skipBeyond {
		batch.skipped += unread
		return size, size, nil
	}
	reader := bufio.NewReaderSize(io.NewSectionReader(file, offset, size-offset), maxRelayLineLength)
	now := r.now()
	for *budget > 0 {
		line, err := reader.ReadSlice('\n')
		if errors.Is(err, bufio.ErrBufferFull) {
			// Too long for a line of coturn's: skip it to its end.
			length := int64(len(line))
			for errors.Is(err, bufio.ErrBufferFull) {
				line, err = reader.ReadSlice('\n')
				length += int64(len(line))
			}
			if err == nil || !newest {
				offset += length
				*budget -= length
				batch.malformed++
			}
			if err != nil {
				break
			}
			continue
		}
		if errors.Is(err, io.EOF) {
			// coturn writes whole lines, so an unfinished one at the end of a file it no longer writes
			// stays unfinished.
			if len(line) > 0 && !newest {
				offset += int64(len(line))
				batch.malformed++
			}
			break
		}
		if err != nil {
			return offset, size, err
		}
		offset += int64(len(line))
		*budget -= int64(len(line))
		usage, ok, malformed := parseRelayUsage(string(line[:len(line)-1]), now)
		switch {
		case ok:
			batch.usages = append(batch.usages, usage)
		case malformed:
			batch.malformed++
		}
	}
	return offset, size, nil
}

// truncate empties a file read to its end, unless coturn has written to it since. Lines coturn writes
// between that check and the truncation are lost; that window is a few microseconds.
func (r *relayLogReader) truncate(finished relayLogFile) (bool, error) {
	file, err := os.OpenFile(filepath.Join(r.dir, finished.name), os.O_WRONLY|syscall.O_NOFOLLOW, 0)
	if err != nil {
		return false, err
	}
	defer file.Close()
	info, err := file.Stat()
	if err != nil {
		return false, err
	}
	if info.Size() != finished.size {
		return false, nil
	}
	return true, file.Truncate(0)
}
