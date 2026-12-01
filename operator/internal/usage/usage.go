// Package usage reads how full each PVC is from the kubelet stats API, through the API server
// node proxy (GET /api/v1/nodes/<node>/proxy/stats/summary). It needs get on nodes/proxy.
package usage

import (
	"context"
	"encoding/json"
	"fmt"

	"k8s.io/client-go/rest"
)

// Key identifies a PVC.
type Key struct{ Namespace, Name string }

// Stat is the filesystem view of one mounted PVC.
type Stat struct {
	Capacity  int64 // bytes the filesystem has
	Used      int64 // bytes used
	Available int64
}

type summary struct {
	Pods []struct {
		Volume []struct {
			CapacityBytes  *int64 `json:"capacityBytes"`
			UsedBytes      *int64 `json:"usedBytes"`
			AvailableBytes *int64 `json:"availableBytes"`
			PVCRef         *struct {
				Name      string `json:"name"`
				Namespace string `json:"namespace"`
			} `json:"pvcRef"`
		} `json:"volume"`
	} `json:"pods"`
}

// Reader reads stats summaries.
type Reader struct{ Client rest.Interface }

// Node returns the stats of every PVC mounted on node.
func (r Reader) Node(ctx context.Context, node string) (map[Key]Stat, error) {
	raw, err := r.Client.Get().AbsPath("/api/v1/nodes", node, "proxy", "stats", "summary").DoRaw(ctx)
	if err != nil {
		return nil, fmt.Errorf("stats summary of node %s: %w", node, err)
	}
	return Parse(raw)
}

// Parse extracts PVC stats from a stats summary.
func Parse(raw []byte) (map[Key]Stat, error) {
	var s summary
	if err := json.Unmarshal(raw, &s); err != nil {
		return nil, fmt.Errorf("decode stats summary: %w", err)
	}
	out := map[Key]Stat{}
	for _, p := range s.Pods {
		for _, v := range p.Volume {
			if v.PVCRef == nil || v.CapacityBytes == nil || v.UsedBytes == nil {
				continue
			}
			st := Stat{Capacity: *v.CapacityBytes, Used: *v.UsedBytes}
			if v.AvailableBytes != nil {
				st.Available = *v.AvailableBytes
				// ext4 reserves blocks for root, so used + available < capacity. Postgres runs as a
				// normal user and fails when available reaches 0, so the full mark is used+available.
				st.Capacity = st.Used + st.Available
			}
			out[Key{v.PVCRef.Namespace, v.PVCRef.Name}] = st
		}
	}
	return out, nil
}
