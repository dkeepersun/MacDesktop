package main

import (
	"fmt"
	"strings"
	"sync/atomic"
	"unicode"
)

// What the event log lets anyone who can reach the Go service spend (DKS-540). Failed sign-ins need no
// account, so they get a share of each day file of their own, maxAnonymousEventBytes; the rest of the
// day stays for the events of signed-in devices and the admin. What a client typed is cut short and
// kept to printable characters, so one line of theirs costs little.

const (
	// maxAnonymousEventBytes is the share of a day file that login.failed events may use.
	maxAnonymousEventBytes = 20 << 20
	// maxAnonymousDeviceRunes bounds the device name a failed sign-in records: the client chose it.
	maxAnonymousDeviceRunes = 64
	// otherAddresses stands for the addresses a full fold table folds together.
	otherAddresses = "其他地址"
	// Reasons of the eventLogFull lines; a reopened day file tells them apart by these prefixes.
	fullDayPrefix       = "当天的事件文件已达"
	fullAnonymousPrefix = "未登录来源的登录失败已达当天"
)

// eventBudget is the part of eventLog that bounds what it writes.
type eventBudget struct {
	// maxAnonymousBytes is maxAnonymousEventBytes; tests make it smaller.
	maxAnonymousBytes int64
	// anonymousOverLimit counts the failed sign-ins a used-up share left out.
	anonymousOverLimit atomic.Uint64
	// betweenExportReads runs between the two reads of an export, in tests.
	betweenExportReads func()
}

// anonymous reports whether an event is one anyone can cause without signing in: a failed sign-in.
func (e event) anonymous() bool { return e.Type == eventLoginFailed }

func sizeText(bytes int64) string {
	if bytes >= 1<<20 {
		return fmt.Sprintf("%d MB", bytes>>20)
	}
	return fmt.Sprintf("%d KB", bytes>>10)
}

func fullDayReason(limit int64) string {
	return fullDayPrefix + " " + sizeText(limit) + " 上限，之后的事件不再保存"
}

func anonymousLimitReason(limit int64) string {
	return fullAnonymousPrefix + " " + sizeText(limit) + " 的份额，之后的登录失败只计数，其余事件照常保存"
}

// printable keeps the printable characters and spaces of a value and writes ? for the others: control
// and format characters, private use and unassigned code points.
func printable(value string) string {
	return strings.Map(printableRune, value)
}

func printableRune(r rune) rune {
	if unicode.IsGraphic(r) {
		return r
	}
	return '?'
}

func truncateTo(value string, runes int) string {
	if len([]rune(value)) <= runes {
		return value
	}
	return string([]rune(value)[:runes])
}
