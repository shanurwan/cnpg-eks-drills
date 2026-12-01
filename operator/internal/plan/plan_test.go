package plan

import (
	"testing"
	"time"
)

var (
	now = time.Date(2026, 12, 1, 12, 0, 0, 0, time.UTC)
	pol = Policy{
		GrowAtPercent: 80, EmergencyPercent: 95, TargetPercent: 60, MinGrowPercent: 20,
		LeadTime: 2 * time.Hour, ModificationsPer24h: 4, Reserve: 1,
	}
)

func ago(h float64) time.Time { return now.Add(-time.Duration(h * float64(time.Hour))) }

func TestDecide(t *testing.T) {
	cases := []struct {
		name  string
		p     Policy
		v     Volume
		kind  Kind
		size  int64     // for Grow
		until time.Time // for Blocked
	}{
		{
			name: "below threshold and not growing: nothing",
			v:    Volume{Capacity: 10 * GiB, Used: 5 * GiB},
			kind: None,
		},
		{
			name: "at threshold, budget free: grow to TargetPercent",
			v:    Volume{Capacity: 10 * GiB, Used: 8 * GiB},
			kind: Grow, size: 14 * GiB, // 8/0.6 = 13.3 -> 14
		},
		{
			name: "MinGrowPercent wins when it is larger",
			p:    func() Policy { q := pol; q.TargetPercent = 90; return q }(),
			v:    Volume{Capacity: 10 * GiB, Used: 8 * GiB},
			kind: Grow, size: 12 * GiB, // +20%
		},
		{
			name: "below threshold but full within the lead time: grow",
			v:    Volume{Capacity: 10 * GiB, Used: 6 * GiB, GrowthPerHour: 3 * GiB},
			kind: Grow, size: 12 * GiB, // full in 1.3 h < 2 h; +20% = 12, 6/0.6 = 10
		},
		{
			name:  "all 4 used: blocked until the oldest leaves the window",
			v:     Volume{Capacity: 10 * GiB, Used: 9 * GiB, Modifications: []time.Time{ago(1), ago(20), ago(3), ago(2)}},
			kind:  Blocked,
			until: ago(20).Add(24 * time.Hour),
		},
		{
			name:  "only the reserve is left and it is not an emergency: blocked",
			v:     Volume{Capacity: 10 * GiB, Used: 8 * GiB, Modifications: []time.Time{ago(1), ago(2), ago(3)}},
			kind:  Blocked,
			until: ago(3).Add(24 * time.Hour),
		},
		{
			name: "only the reserve is left and it is an emergency: grow",
			v:    Volume{Capacity: 10 * GiB, Used: 96 * GiB / 10, Modifications: []time.Time{ago(1), ago(2), ago(3)}},
			kind: Grow, size: 16 * GiB, // 96% >= 95%: spend the reserve; 9.6/0.6 = 16
		},
		{
			name: "modifications older than 24 h do not count",
			v:    Volume{Capacity: 10 * GiB, Used: 8 * GiB, Modifications: []time.Time{ago(25), ago(30), ago(26), ago(40)}},
			kind: Grow, size: 14 * GiB,
		},
		{
			name:  "the provider said wait: blocked until then",
			v:     Volume{Capacity: 10 * GiB, Used: 9 * GiB, NotBefore: now.Add(5 * time.Hour)},
			kind:  Blocked,
			until: now.Add(5 * time.Hour),
		},
		{
			name: "last slot before the reserve: big enough to last until the window frees",
			// 2 used (oldest 4 h ago), so after this grow only the reserve is left. The next normal
			// grow is possible in 20 h. At 0.5 GiB/h that is 8 + 10 = 18 GiB used, which must stay
			// under 80%: 22.5 -> 23 GiB (below the 3x cap of 30 GiB).
			v:    Volume{Capacity: 10 * GiB, Used: 8 * GiB, GrowthPerHour: GiB / 2, Modifications: []time.Time{ago(4), ago(1)}},
			kind: Grow, size: 23 * GiB,
		},
		{
			name: "fast growth: the grow must outlast the optimizing lock",
			// 8 GiB used, 4 GiB/h, MinLast 1 h: 12 GiB must stay under 80% -> 15 GiB.
			p:    func() Policy { q := pol; q.MinLast = time.Hour; return q }(),
			v:    Volume{Capacity: 10 * GiB, Used: 8 * GiB, GrowthPerHour: 4 * GiB},
			kind: Grow, size: 15 * GiB,
		},
		{
			name: "one grow is at most MaxGrowFactor (3x) of the current size",
			// the last slot before the reserve at 10 GiB/h would ask for (8 + 10*23)/0.8 = 298 GiB
			v:    Volume{Capacity: 10 * GiB, Used: 8 * GiB, GrowthPerHour: 10 * GiB, Modifications: []time.Time{ago(1), ago(0.5)}},
			kind: Grow, size: 30 * GiB,
		},
		{
			name: "capped at MaxSize",
			p:    func() Policy { q := pol; q.MaxSize = 12 * GiB; return q }(),
			v:    Volume{Capacity: 10 * GiB, Used: 8 * GiB},
			kind: Grow, size: 12 * GiB,
		},
		{
			name: "already at MaxSize",
			p:    func() Policy { q := pol; q.MaxSize = 10 * GiB; return q }(),
			v:    Volume{Capacity: 10 * GiB, Used: 9 * GiB},
			kind: AtMax,
		},
		{
			name: "unknown capacity: nothing",
			v:    Volume{},
			kind: None,
		},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			p := c.p
			if p.ModificationsPer24h == 0 {
				p = pol
			}
			d := Decide(p, c.v, now)
			if d.Kind != c.kind {
				t.Fatalf("kind = %s (%s), want %s", d.Kind, d.Reason, c.kind)
			}
			if c.kind == Grow && d.Size != c.size {
				t.Fatalf("size = %d GiB, want %d GiB (%s)", d.Size/GiB, c.size/GiB, d.Reason)
			}
			if c.kind == Blocked && !d.Until.Equal(c.until) {
				t.Fatalf("until = %s, want %s", d.Until, c.until)
			}
		})
	}
}

// The size is always whole GiB and always larger than the current capacity.
func TestGrowSizeIsWholeGiBAndLarger(t *testing.T) {
	for used := int64(1); used <= 100; used++ {
		v := Volume{Capacity: 100 * GiB, Used: used * GiB, GrowthPerHour: used * GiB / 10}
		d := Decide(pol, v, now)
		if d.Kind != Grow {
			continue
		}
		if d.Size%GiB != 0 || d.Size <= v.Capacity {
			t.Fatalf("used %d GiB: size %d is not whole GiB above capacity", used, d.Size)
		}
	}
}
