// Package plan decides whether and how much to grow a volume. It is pure: no clients, no clock,
// so every rule can be tested with exact numbers.
//
// The rules come from the storage drills:
//   - A grow must happen before the disk is full. On a full disk Postgres stops, and CloudNativePG
//     does not resize a PVC while an instance reports no space (storage/README.md, S1).
//   - EBS allows 4 modifications per volume in a rolling 24 h; size and performance changes share
//     the budget, and the 5th is refused until the oldest leaves the window (S2). So each grow
//     must be large enough to last until the budget allows another, and the last slot is kept
//     for an emergency.
//   - After a grow the volume cannot be changed again until EBS finishes optimizing it: 18 min
//     for a 20 GiB volume holding 12 GB (S7). So every grow must also last at least MinLast at
//     the observed rate, or the disk fills while no grow is possible.
package plan

import (
	"fmt"
	"math"
	"sort"
	"time"
)

const GiB = int64(1) << 30

// Policy is what an operator configures.
type Policy struct {
	GrowAtPercent       float64       // grow when used/capacity reaches this, e.g. 80
	EmergencyPercent    float64       // the reserved slot may be spent at or above this, e.g. 95
	TargetPercent       float64       // after a grow, used/capacity should be at most this, e.g. 60
	MinGrowPercent      float64       // never grow by less than this, e.g. 20
	LeadTime            time.Duration // also grow if the volume would be full within this
	MinLast             time.Duration // each grow must last at least this at the observed rate
	MaxSize             int64         // bytes; 0 means no limit
	MaxGrowFactor       float64       // one grow is at most this times the current size; 0 means 3
	ModificationsPer24h int           // the provider budget; 4 for EBS
	Reserve             int           // slots kept for an emergency, e.g. 1
}

// Volume is what is observed about one volume.
type Volume struct {
	Capacity      int64       // bytes the filesystem has
	Used          int64       // bytes used
	GrowthPerHour int64       // bytes per hour, from recent samples; 0 if unknown or shrinking
	Modifications []time.Time // modifications seen in the last 24 h (grows and performance changes)
	NotBefore     time.Time   // set when the provider said "wait until"
}

type Kind string

const (
	None    Kind = "None"    // nothing to do
	Grow    Kind = "Grow"    // grow to Size
	Blocked Kind = "Blocked" // a grow is needed but not allowed before Until
	AtMax   Kind = "AtMax"   // a grow is needed but MaxSize is reached
)

type Decision struct {
	Kind   Kind
	Size   int64     // for Grow: the new size, whole GiB
	Until  time.Time // for Blocked: the earliest time a grow is allowed
	Reason string
}

// Decide returns what to do for v at time now.
func Decide(p Policy, v Volume, now time.Time) Decision {
	if v.Capacity <= 0 {
		return Decision{Kind: None, Reason: "capacity unknown"}
	}
	usedPct := 100 * float64(v.Used) / float64(v.Capacity)
	fullIn := time.Duration(math.MaxInt64)
	if v.GrowthPerHour > 0 {
		free := v.Capacity - v.Used
		if free < 0 {
			free = 0
		}
		fullIn = time.Duration(float64(free) / float64(v.GrowthPerHour) * float64(time.Hour))
	}
	need := usedPct >= p.GrowAtPercent || fullIn <= p.LeadTime
	if !need {
		return Decision{Kind: None, Reason: fmt.Sprintf("%.1f%% used, full in %s", usedPct, human(fullIn))}
	}

	window := recent(v.Modifications, now)
	left := p.ModificationsPer24h - len(window)
	emergency := usedPct >= p.EmergencyPercent || fullIn <= p.LeadTime/2
	switch {
	case now.Before(v.NotBefore):
		return Decision{Kind: Blocked, Until: v.NotBefore, Reason: "the provider refused the last change until then"}
	case left <= 0:
		return Decision{Kind: Blocked, Until: window[0].Add(24 * time.Hour),
			Reason: fmt.Sprintf("%d of %d modifications used in the last 24 h", len(window), p.ModificationsPer24h)}
	case left <= p.Reserve && !emergency:
		return Decision{Kind: Blocked, Until: window[0].Add(24 * time.Hour),
			Reason: fmt.Sprintf("only the reserved slot is left; it is spent at %.0f%% used or when full within %s", p.EmergencyPercent, human(p.LeadTime/2))}
	}

	size := target(p, v, window, left, now)
	// One grow is bounded: a rate measured over minutes, projected over a day, must not turn
	// into a 50x volume (S8 run 1 went from 8 GiB to the 100 GiB maximum in one step).
	f := p.MaxGrowFactor
	if f <= 0 {
		f = 3
	}
	if limit := int64(math.Floor(float64(v.Capacity)*f/float64(GiB))) * GiB; size > limit && limit > v.Capacity {
		size = limit
	}
	if p.MaxSize > 0 && size > p.MaxSize {
		size = p.MaxSize / GiB * GiB
	}
	if size <= v.Capacity {
		return Decision{Kind: AtMax, Reason: "a grow is needed but the maximum size is reached"}
	}
	return Decision{Kind: Grow, Size: size, Reason: fmt.Sprintf("%.1f%% used, full in %s, %d of %d modifications left", usedPct, human(fullIn), left, p.ModificationsPer24h)}
}

// target is the smallest whole-GiB size that satisfies every rule:
//   - at least MinGrowPercent larger than now
//   - used/size at most TargetPercent
//   - it lasts MinLast at the observed rate without crossing GrowAtPercent (the optimizing lock)
//   - it lasts until the next grow is allowed without crossing GrowAtPercent. After this grow,
//     if no slot beyond the reserve is left, the next grow is allowed when the oldest
//     modification in the window expires (or 24 h from now if there is none).
func target(p Policy, v Volume, window []time.Time, left int, now time.Time) int64 {
	size := float64(v.Capacity) * (1 + p.MinGrowPercent/100)
	if s := float64(v.Used) / (p.TargetPercent / 100); s > size {
		size = s
	}
	if v.GrowthPerHour > 0 && p.MinLast > 0 {
		if s := (float64(v.Used) + float64(v.GrowthPerHour)*p.MinLast.Hours()) / (p.GrowAtPercent / 100); s > size {
			size = s
		}
	}
	if v.GrowthPerHour > 0 && left-1 <= p.Reserve {
		next := now.Add(24 * time.Hour)
		if len(window) > 0 {
			next = window[0].Add(24 * time.Hour)
		}
		hours := next.Sub(now).Hours()
		if s := (float64(v.Used) + float64(v.GrowthPerHour)*hours) / (p.GrowAtPercent / 100); s > size {
			size = s
		}
	}
	return int64(math.Ceil(size/float64(GiB))) * GiB
}

// recent returns the modifications in the 24 h before now, oldest first.
func recent(ts []time.Time, now time.Time) []time.Time {
	var out []time.Time
	for _, t := range ts {
		if now.Sub(t) < 24*time.Hour && !t.After(now) {
			out = append(out, t)
		}
	}
	sort.Slice(out, func(i, j int) bool { return out[i].Before(out[j]) })
	return out
}

func human(d time.Duration) string {
	if d == time.Duration(math.MaxInt64) {
		return "never (not growing)"
	}
	return d.Round(time.Minute).String()
}
