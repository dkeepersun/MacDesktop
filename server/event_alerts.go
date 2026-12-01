package main

import (
	"net/netip"
	"slices"
	"strings"
	"time"
)

// The overview's warning about failed sign-ins (DKS-513): an address with at least
// loginAlertThreshold of them in the last loginAlertWindow. Each address keeps a fixed ring of
// 10-second buckets, so a failure costs the same however many came before it (DKS-530). Addresses are
// counted as the sign-in limit counts them: IPv4 addresses, and IPv6 addresses by their /64.

const (
	loginAlertWindow    = 5 * time.Minute
	loginAlertThreshold = 10
	maxTrackedAlertIPs  = 4096
	alertBucketSpan     = 10 * time.Second
	alertBuckets        = int(loginAlertWindow / alertBucketSpan)
	// When the table is full, a new address replaces the one with the fewest recent failures among
	// this many, so a flood of addresses with one failure each cannot push out one that keeps failing.
	alertEvictionSample = 64
)

// alertAddress is the address the warning and the folded failures count by: an IPv4 address, or the /64
// of an IPv6 address, written as a prefix.
func alertAddress(ip string) string {
	address, err := netip.ParseAddr(ip)
	if err != nil {
		return ip
	}
	address = address.Unmap().WithZone("")
	if address.Is4() {
		return address.String()
	}
	prefix, _ := address.Prefix(64)
	return prefix.String()
}

type failureBucket struct {
	span  int64 // which alertBucketSpan since the epoch
	count int
}

// failureBuckets counts an address's failures in the last loginAlertWindow, in alertBucketSpan buckets
// and the current one.
type failureBuckets struct {
	buckets [alertBuckets + 1]failureBucket
}

func bucketSpan(at time.Time) int64 { return at.Unix() / int64(alertBucketSpan/time.Second) }

func (b *failureBuckets) add(at time.Time) {
	span := bucketSpan(at)
	bucket := &b.buckets[span%int64(len(b.buckets))]
	if bucket.span != span {
		*bucket = failureBucket{span: span}
	}
	bucket.count++
}

// recent is the number of failures in the window that ends now.
func (b *failureBuckets) recent(now time.Time) int {
	span := bucketSpan(now)
	total := 0
	for _, bucket := range b.buckets {
		if bucket.span > span-int64(alertBuckets) && bucket.span <= span {
			total += bucket.count
		}
	}
	return total
}

// countLoginFailure counts a failed sign-in of the address. The caller holds l.mu.
func (l *eventLog) countLoginFailure(ip string, at time.Time) {
	key := alertAddress(ip)
	if key == "" {
		return
	}
	counted := l.loginFailures[key]
	if counted == nil {
		if len(l.loginFailures) >= maxTrackedAlertIPs {
			l.evictLoginFailures(at)
		}
		counted = &failureBuckets{}
		l.loginFailures[key] = counted
	}
	before := counted.recent(at)
	counted.add(at)
	if before < loginAlertThreshold && before+1 >= loginAlertThreshold && l.alerted != nil {
		go l.alerted()
	}
}

// evictLoginFailures makes room for an address: of a sample of the tracked ones, it forgets the one
// with the fewest failures in the window. The caller holds l.mu.
func (l *eventLog) evictLoginFailures(now time.Time) {
	victim, fewest, sampled := "", 0, 0
	for key, counted := range l.loginFailures {
		failures := counted.recent(now)
		if failures == 0 {
			victim, fewest = key, 0
			break
		}
		if victim == "" || failures < fewest {
			victim, fewest = key, failures
		}
		if sampled++; sampled == alertEvictionSample {
			break
		}
	}
	delete(l.loginFailures, victim)
	if fewest > 0 {
		l.alertEvicted = now
	}
}

// alertsIncomplete reports whether the table forgot an address with failures in the last
// loginAlertWindow to make room: someone may be spreading failures over more addresses than it holds,
// and an address that keeps failing may have been forgotten among them (DKS-540).
func (l *eventLog) alertsIncomplete() bool {
	if l == nil {
		return false
	}
	l.mu.Lock()
	defer l.mu.Unlock()
	return !l.alertEvicted.IsZero() && l.now().Sub(l.alertEvicted) < loginAlertWindow
}

// loginAlert is an address with too many failed sign-ins, as the overview shows it.
type loginAlert struct {
	IP       string
	Failures int
}

// loginAlerts lists the addresses with at least loginAlertThreshold failed sign-ins in the last
// loginAlertWindow, the most failures first, and forgets the addresses with none.
func (l *eventLog) loginAlerts() []loginAlert {
	if l == nil {
		return nil
	}
	l.mu.Lock()
	defer l.mu.Unlock()
	now := l.now()
	var alerts []loginAlert
	for key, counted := range l.loginFailures {
		failures := counted.recent(now)
		if failures == 0 {
			delete(l.loginFailures, key)
		} else if failures >= loginAlertThreshold {
			alerts = append(alerts, loginAlert{IP: key, Failures: failures})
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
