package main

import (
	"bufio"
	"errors"
	"io"
	"os"
	"path/filepath"
	"syscall"
	"time"
)

// Reading coturn's log file for usage lines (DKS-514). coturn runs with simple-log and
// log-file=/var/log/mac-desktop-turn/turn.log: one file, which it always opens for appending, also when
// it reopens a file that went away. (Without simple-log it switches to a new dated file at midnight
// with fopen "w", which does not append; emptying that file would leave coturn writing at its old
// offset.) The Go service remembers how far it read the file, and which file it was, so it reads every
// line once, and empties the file once it has read it to its end and it grew past relayTruncateAfter,
// so the file stays small however much anyone makes coturn log: that includes requests that never
// sign in, which coturn logs too with `verbose`. It may empty it because the file is writable by the
// mac-desktop-turn group (deploy/mac-desktop-turn.service).

// coturnLogName is the file log-file names with simple-log.
const coturnLogName = "turn.log"

const (
	// relayPollInterval is how often the Go service reads the new lines.
	relayPollInterval = 10 * time.Second
	// maxRelayReadBytes bounds what one poll reads; the rest waits for the next poll.
	maxRelayReadBytes = 8 << 20
	// relayTruncateAfter is how big the file may grow, read to its end, before it is emptied.
	relayTruncateAfter = 4 << 20
	// relaySkipBeyond is the most of the file left unread that is still read. Beyond it the rest is
	// skipped and the file emptied: that much logging between two polls is a flood, not sessions.
	relaySkipBeyond = 256 << 20
	// maxRelayLineLength bounds a line; coturn's own lines are at most 1 KiB.
	maxRelayLineLength = 4 << 10
)

// relayLogPosition is how far the log file is read: the file, by its inode, and the offset in it.
type relayLogPosition struct {
	Inode  uint64 `json:"inode"`
	Offset int64  `json:"offset"`
}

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
	// position is how far the file is read now.
	position relayLogPosition
	// emptiable is set when the file is read to its end, at size, and may be emptied.
	emptiable bool
	size      int64
}

// read reads the lines added since position, at most maxReadBytes of them. A last line coturn has not
// finished is left for the next poll. A file that is not there yet holds nothing.
func (r *relayLogReader) read(position relayLogPosition) (relayLogBatch, error) {
	batch := relayLogBatch{position: position}
	info, err := os.Lstat(r.dir)
	if err != nil {
		return batch, err
	}
	if !info.IsDir() {
		return batch, errors.New(r.dir + " is not a directory")
	}
	file, err := os.OpenFile(filepath.Join(r.dir, coturnLogName), os.O_RDONLY|syscall.O_NOFOLLOW|syscall.O_NONBLOCK, 0)
	if errors.Is(err, os.ErrNotExist) {
		return batch, nil
	}
	if err != nil {
		return batch, err
	}
	defer file.Close()
	stat, err := file.Stat()
	if err != nil {
		return batch, err
	}
	if !stat.Mode().IsRegular() {
		return batch, errors.New(coturnLogName + " is not a regular file")
	}
	size, inode := stat.Size(), fileInode(stat)
	offset := position.Offset
	if inode != position.Inode || offset > size || offset < 0 {
		// Another file, or this one emptied since: read it from the start.
		offset = 0
	}
	batch.position = relayLogPosition{Inode: inode, Offset: offset}
	if unread := size - offset; unread > r.skipBeyond {
		batch.skipped = unread
		batch.position.Offset, batch.size, batch.emptiable = size, size, true
		return batch, nil
	}
	reader := bufio.NewReaderSize(io.NewSectionReader(file, offset, size-offset), maxRelayLineLength)
	now := r.now()
	budget := r.maxReadBytes
	for budget > 0 {
		line, err := reader.ReadSlice('\n')
		if errors.Is(err, bufio.ErrBufferFull) {
			// Too long for a line of coturn's: skip it to its end, once coturn finished it.
			length := int64(len(line))
			for errors.Is(err, bufio.ErrBufferFull) {
				line, err = reader.ReadSlice('\n')
				length += int64(len(line))
			}
			if err != nil {
				break
			}
			offset += length
			budget -= length
			batch.malformed++
			continue
		}
		if err != nil {
			// io.EOF, with whatever coturn has not finished yet.
			break
		}
		offset += int64(len(line))
		budget -= int64(len(line))
		usage, ok, malformed := parseRelayUsage(string(line[:len(line)-1]), now)
		switch {
		case ok:
			batch.usages = append(batch.usages, usage)
		case malformed:
			batch.malformed++
		}
	}
	batch.position.Offset = offset
	if size > 0 && offset == size && size >= r.truncateAfter {
		batch.size, batch.emptiable = size, true
	}
	return batch, nil
}

// truncate empties the file read to its end, unless coturn has written to it since or it is another
// file now. A line coturn writes between that check and the truncation is lost; that window is a few
// microseconds once per relayTruncateAfter of log.
func (r *relayLogReader) truncate(position relayLogPosition, size int64) (bool, error) {
	file, err := os.OpenFile(filepath.Join(r.dir, coturnLogName), os.O_WRONLY|syscall.O_NOFOLLOW|syscall.O_NONBLOCK, 0)
	if err != nil {
		return false, err
	}
	defer file.Close()
	stat, err := file.Stat()
	if err != nil {
		return false, err
	}
	if !stat.Mode().IsRegular() || fileInode(stat) != position.Inode || stat.Size() != size {
		return false, nil
	}
	return true, file.Truncate(0)
}

func fileInode(info os.FileInfo) uint64 {
	if stat, ok := info.Sys().(*syscall.Stat_t); ok {
		return stat.Ino
	}
	return 0
}
