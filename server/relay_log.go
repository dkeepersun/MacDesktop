package main

import (
	"bufio"
	"bytes"
	"crypto/sha256"
	"encoding/hex"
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
// line once. It may empty the file because the file is writable by the mac-desktop-turn group
// (deploy/mac-desktop-turn.service), and it does, once it has read it to its end:
//
//   - when the file grew past relayTruncateAfter, so it stays small;
//   - when the UTC day changed since it was last emptied, because coturn's lines hold client addresses
//     and installation IDs, which are kept no longer than about a day;
//   - and whatever it holds still, once the file grew past relayHardLimit or more than relaySkipBeyond
//     of it is left unread: that much logging is a flood (`verbose` logs every request, also those that
//     never sign in), and what the Go service did not read of it is lost, counted as skipped bytes.
//
// What coturn writes between the read and the emptying is read just before the emptying, up to
// maxRelayTailBytes; more than that is skipped too. deploy/trim-turn-log.sh bounds the file when the Go
// service does not run.

// coturnLogName is the file log-file names with simple-log.
const coturnLogName = "turn.log"

const (
	// relayPollInterval is how often the Go service reads the new lines.
	relayPollInterval = 10 * time.Second
	// maxRelayReadBytes bounds what one poll reads; the rest waits for the next poll.
	maxRelayReadBytes = 8 << 20
	// relayTruncateAfter is how big the file may grow, read to its end, before it is emptied.
	relayTruncateAfter = 4 << 20
	// relayHardLimit is the size beyond which the file is emptied whatever is left unread.
	relayHardLimit = 64 << 20
	// relaySkipBeyond is the most of the file left unread that is still read; beyond it the rest is
	// skipped and the file emptied.
	relaySkipBeyond = 32 << 20
	// maxRelayTailBytes bounds what is read of the file between the read and the emptying.
	maxRelayTailBytes = 1 << 20
	// maxRelayLineLength bounds a line; coturn's own lines are at most 1 KiB.
	maxRelayLineLength = 4 << 10
	// relayLogDigestBytes is the most we check immediately before the saved offset.
	relayLogDigestBytes = 4 << 10
)

// relayLogPosition identifies the file and the bytes immediately before the saved offset, so a file
// emptied in place can be recognized even if coturn has already written past that offset again.
type relayLogPosition struct {
	Inode     uint64    `json:"inode"`
	Offset    int64     `json:"offset"`
	Digest    string    `json:"digest,omitempty"`
	EmptiedAt time.Time `json:"emptiedAt"`
}

func (p relayLogPosition) matches(file io.ReaderAt, stat os.FileInfo) (bool, error) {
	if p.Inode != fileInode(stat) || p.Offset < 0 || p.Offset > stat.Size() {
		return false, nil
	}
	if p.Digest == "" {
		// A position at the start or a ledger saved before digests were recorded.
		return true, nil
	}
	digest, err := relayLogDigest(file, p.Offset)
	if errors.Is(err, io.EOF) {
		// The file shrank after stat.
		return false, nil
	}
	return digest == p.Digest, err
}

func relayLogDigest(file io.ReaderAt, offset int64) (string, error) {
	if offset == 0 {
		return "", nil
	}
	var window [relayLogDigestBytes]byte
	length := min(offset, int64(len(window)))
	if _, err := file.ReadAt(window[:length], offset-length); err != nil {
		return "", err
	}
	digest := sha256.Sum256(window[:length])
	return hex.EncodeToString(digest[:]), nil
}

type relayLogReader struct {
	dir string
	now func() time.Time
	// The limits above; tests make them smaller.
	maxReadBytes, truncateAfter, hardLimit, skipBeyond, maxTailBytes int64
}

func newRelayLogReader(dir string, now func() time.Time) *relayLogReader {
	return &relayLogReader{dir: dir, now: now, maxReadBytes: maxRelayReadBytes, truncateAfter: relayTruncateAfter,
		hardLimit: relayHardLimit, skipBeyond: relaySkipBeyond, maxTailBytes: maxRelayTailBytes}
}

// relayLogBatch is what one poll read.
type relayLogBatch struct {
	lines []coturnLine
	// malformed counts the lines that look like usage lines but are not; skipped the bytes left unread.
	malformed int
	skipped   int64
	// position is how far the file is read now.
	position relayLogPosition
	// emptiable is set when the file is to be emptied after this read.
	emptiable bool
	// reread is set when the file is another one than position's, or was emptied by someone else since:
	// it is read from its start, and what the earlier file held past position went unread.
	reread bool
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
	return r.readFile(file, stat, position)
}

func (r *relayLogReader) readFile(file io.ReaderAt, stat os.FileInfo, position relayLogPosition) (relayLogBatch, error) {
	batch := relayLogBatch{position: position}
	matches, err := position.matches(file, stat)
	if err != nil {
		return batch, err
	}
	size := stat.Size()
	offset := position.Offset
	if !matches {
		// Another file, or this one emptied since: read it from the start.
		offset = 0
		batch.reread = true
	}
	// Keep a sample from before the read. When starting without a digest, sample the start of
	// the file or the bytes before the old offset, whichever extends farther into the file.
	before := position
	if !matches || before.Digest == "" {
		before.Inode = fileInode(stat)
		before.Offset = max(offset, min(size, relayLogDigestBytes))
		before.Digest, err = relayLogDigest(file, before.Offset)
		if err != nil {
			return batch, err
		}
	}
	if unread := size - offset; unread > r.skipBeyond {
		batch.skipped = unread
		offset, batch.emptiable = size, true
	} else {
		offset, batch.malformed = r.readLines(io.NewSectionReader(file, offset, unread), offset, r.maxReadBytes, &batch.lines)
		now := r.now().UTC()
		readToEnd := offset == size && size > 0
		newDay := now.Format(time.DateOnly) != position.EmptiedAt.UTC().Format(time.DateOnly)
		batch.emptiable = size > r.hardLimit || readToEnd && (size >= r.truncateAfter || newDay)
	}
	batch.position.Inode, batch.position.Offset = fileInode(stat), offset
	batch.position.Digest = before.Digest
	if offset != before.Offset {
		batch.position.Digest, err = relayLogDigest(file, offset)
		if err != nil {
			return batch, err
		}
	}
	// Check after taking the new digest so we never save a cursor into the rewritten log with
	// charges and known sessions from before the rewrite.
	matches, err = before.matches(file, stat)
	if err != nil {
		return batch, err
	}
	if !matches {
		return batch, errors.New(coturnLogName + " changed during a read")
	}
	return batch, nil
}

// readLines reads whole lines from source, which starts at offset, until budget is spent, and returns
// the offset after the last whole line and how many lines were malformed.
func (r *relayLogReader) readLines(source io.Reader, offset, budget int64, lines *[]coturnLine) (int64, int) {
	reader := bufio.NewReaderSize(source, maxRelayLineLength)
	now := r.now()
	malformed := 0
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
			malformed++
			continue
		}
		if err != nil {
			// io.EOF, with whatever coturn has not finished yet.
			break
		}
		offset += int64(len(line))
		budget -= int64(len(line))
		parsed, bad := parseCoturnLine(string(line[:len(line)-1]), now)
		if bad {
			malformed++
		}
		if parsed.kind != coturnOtherLine {
			*lines = append(*lines, parsed)
		}
	}
	return offset, malformed
}

// relayLogTail is what coturn wrote after the read, taken from the file just before it was emptied.
type relayLogTail struct {
	lines     []coturnLine
	malformed int
	skipped   int64
}

// truncate empties the file read up to position, first reading what coturn wrote after it, up to
// maxTailBytes; the rest of it, and a line coturn writes between that read and the emptying, which
// takes microseconds, are lost and counted as skipped. A log that changed before the saved offset is
// left for the next poll.
func (r *relayLogReader) truncate(position relayLogPosition) (relayLogTail, bool, error) {
	var tail relayLogTail
	file, err := os.OpenFile(filepath.Join(r.dir, coturnLogName), os.O_RDWR|syscall.O_NOFOLLOW|syscall.O_NONBLOCK, 0)
	if err != nil {
		return tail, false, err
	}
	defer file.Close()
	stat, err := file.Stat()
	if err != nil {
		return tail, false, err
	}
	if !stat.Mode().IsRegular() {
		return tail, false, nil
	}
	matches, err := position.matches(file, stat)
	if err != nil || !matches {
		return tail, false, err
	}
	if written := stat.Size() - position.Offset; written > r.maxTailBytes {
		tail.skipped = written
	} else if written > 0 {
		contents := make([]byte, written)
		n, _ := file.ReadAt(contents, position.Offset)
		contents = contents[:n]
		end, malformed := r.readLines(bytes.NewReader(contents), 0, int64(len(contents)), &tail.lines)
		tail.malformed = malformed
		tail.skipped = int64(len(contents)) - end // a line coturn had not finished
	}
	if err := file.Truncate(0); err != nil {
		return relayLogTail{}, false, err
	}
	return tail, true, nil
}

func fileInode(info os.FileInfo) uint64 {
	if stat, ok := info.Sys().(*syscall.Stat_t); ok {
		return stat.Ino
	}
	return 0
}
