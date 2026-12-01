// Package controller reconciles VolumeGrowPolicy objects.
//
// Every Interval, for each selected PVC it:
//  1. reads filesystem usage from the kubelet of the node that mounts it
//  2. updates the per-volume record in status: growth rate, and the modifications seen in the
//     last 24 h (any change of the PVC size request or VolumeAttributesClass, by anyone), and a
//     "Wait until" time if the provider refused a change
//  3. asks plan.Decide what to do
//  4. for Grow: raises the PVC request, then the CNPG Cluster's spec.storage.size
//
// The PVC is raised first: CloudNativePG does not resize PVCs while an instance reports a full
// disk, but a PVC raised directly is expanded by the CSI resizer regardless (storage drills, S1).
package controller

import (
	"context"
	"fmt"
	"regexp"
	"sort"
	"strings"
	"time"

	corev1 "k8s.io/api/core/v1"
	"k8s.io/apimachinery/pkg/api/meta"
	"k8s.io/apimachinery/pkg/api/resource"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
	"k8s.io/apimachinery/pkg/runtime/schema"
	"k8s.io/apimachinery/pkg/types"
	"k8s.io/client-go/tools/record"
	ctrl "sigs.k8s.io/controller-runtime"
	"sigs.k8s.io/controller-runtime/pkg/client"
	"sigs.k8s.io/controller-runtime/pkg/log"

	v1 "github.com/shanurwan/cnpg-eks-drills/operator/api/v1alpha1"
	"github.com/shanurwan/cnpg-eks-drills/operator/internal/plan"
	"github.com/shanurwan/cnpg-eks-drills/operator/internal/usage"
)

// Usage returns the PVC stats of every volume mounted on a node.
type Usage interface {
	Node(ctx context.Context, node string) (map[usage.Key]usage.Stat, error)
}

type Reconciler struct {
	client.Client
	Usage    Usage
	Recorder record.EventRecorder
	Interval time.Duration
	Now      func() time.Time
}

var cnpgCluster = schema.GroupVersionKind{Group: "postgresql.cnpg.io", Version: "v1", Kind: "Cluster"}

// waitUntil matches the EBS refusal, e.g. "Wait until 2026-12-02T03:30:25.930Z before you can
// issue the next modification request for this volume."
var waitUntil = regexp.MustCompile(`Wait until (\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d(?:\.\d+)?Z)`)

func (r *Reconciler) SetupWithManager(mgr ctrl.Manager) error {
	return ctrl.NewControllerManagedBy(mgr).For(&v1.VolumeGrowPolicy{}).Named("volumegrowpolicy").Complete(r)
}

func (r *Reconciler) Reconcile(ctx context.Context, req ctrl.Request) (ctrl.Result, error) {
	lg := log.FromContext(ctx)
	var pol v1.VolumeGrowPolicy
	if err := r.Get(ctx, req.NamespacedName, &pol); err != nil {
		return ctrl.Result{}, client.IgnoreNotFound(err)
	}
	now := r.Now()
	p := policyOf(pol.Spec)

	sel, err := metav1.LabelSelectorAsSelector(&pol.Spec.Selector)
	if err != nil {
		r.setCondition(&pol, "Ready", metav1.ConditionFalse, "InvalidSelector", err.Error())
		return ctrl.Result{}, r.Status().Update(ctx, &pol)
	}
	var pvcs corev1.PersistentVolumeClaimList
	if err := r.List(ctx, &pvcs, client.InNamespace(pol.Namespace), client.MatchingLabelsSelector{Selector: sel}); err != nil {
		return ctrl.Result{}, err
	}
	mounts, err := r.mountNodes(ctx, pol.Namespace)
	if err != nil {
		return ctrl.Result{}, err
	}

	prev := map[string]v1.VolumeStatus{}
	for _, vs := range pol.Status.Volumes {
		prev[vs.Name] = vs
	}
	nodeStats := map[string]map[usage.Key]usage.Stat{}
	var vols []v1.VolumeStatus
	var problems []string
	for i := range pvcs.Items {
		pvc := &pvcs.Items[i]
		if pvc.Status.Phase != corev1.ClaimBound {
			continue
		}
		vs := prev[pvc.Name]
		vs.Name = pvc.Name
		trackModifications(&vs, pvc, now)
		if t := r.refusedUntil(ctx, pvc); t != nil && t.After(now) {
			vs.NotBefore = &metav1.Time{Time: *t}
		} else if vs.NotBefore != nil && !vs.NotBefore.After(now) {
			vs.NotBefore = nil
		}

		node := mounts[pvc.Name]
		if node == "" {
			vs.Decision, vs.Reason = string(plan.None), "not mounted by a running pod"
			vols = append(vols, finish(vs, p))
			continue
		}
		if _, ok := nodeStats[node]; !ok {
			st, err := r.Usage.Node(ctx, node)
			if err != nil {
				problems = append(problems, err.Error())
				lg.Error(err, "usage", "node", node)
			}
			nodeStats[node] = st
		}
		st, ok := nodeStats[node][usage.Key{Namespace: pvc.Namespace, Name: pvc.Name}]
		if !ok {
			vs.Decision, vs.Reason = string(plan.None), "no usage reported yet"
			vols = append(vols, finish(vs, p))
			continue
		}
		sample(&vs, st, now)

		// A resize still being applied (EBS may be optimizing the previous change and refusing new
		// ones): wait for it rather than ask for more. S8 run 1 asked again a minute later.
		if req, applied := pvc.Spec.Resources.Requests[corev1.ResourceStorage], pvc.Status.Capacity[corev1.ResourceStorage]; req.Cmp(applied) > 0 {
			vs.Decision = "Pending"
			vs.Reason = fmt.Sprintf("%s used; resize to %s requested, %s applied so far", pct(st), req.String(), applied.String())
			vs.Until = nil
			vols = append(vols, finish(vs, p))
			continue
		}

		d := plan.Decide(p, volumeOf(vs), now)
		was := vs.Decision
		vs.Decision, vs.Reason, vs.Until = string(d.Kind), d.Reason, nil
		if d.Kind == plan.Blocked {
			vs.Until = &metav1.Time{Time: d.Until}
		}
		// Warnings once per change of decision, not every interval.
		if d.Kind == plan.Blocked && was != string(plan.Blocked) {
			r.Recorder.Eventf(pvc, corev1.EventTypeWarning, "GrowBlocked", "%s used, grow needed but blocked until %s: %s",
				pct(st), d.Until.UTC().Format(time.RFC3339), d.Reason)
		}
		if d.Kind == plan.AtMax && was != string(plan.AtMax) {
			r.Recorder.Eventf(pvc, corev1.EventTypeWarning, "GrowAtMax", "%s used: %s", pct(st), d.Reason)
		}
		if d.Kind == plan.Grow && !alreadyRequested(pvc, d.Size) {
			if pol.Spec.DryRun {
				vs.Reason = "dry run: would grow to " + resource.NewQuantity(d.Size, resource.BinarySI).String() + "; " + d.Reason
			} else if err := r.grow(ctx, pvc, d.Size, boolOr(pol.Spec.UpdateCNPGCluster, true)); err != nil {
				problems = append(problems, err.Error())
				r.Recorder.Eventf(pvc, corev1.EventTypeWarning, "GrowFailed", "%v", err)
			} else {
				vs.LastGrow = &metav1.Time{Time: now}
				grows.WithLabelValues(pol.Namespace, pol.Name, pvc.Name).Inc()
				size := resource.NewQuantity(d.Size, resource.BinarySI).String()
				r.Recorder.Eventf(pvc, corev1.EventTypeNormal, "Grow", "%s used: grow to %s (%s)", pct(st), size, d.Reason)
				r.Recorder.Eventf(&pol, corev1.EventTypeNormal, "Grow", "%s: grow to %s (%s)", pvc.Name, size, d.Reason)
				lg.Info("grow", "pvc", pvc.Name, "size", size, "reason", d.Reason)
			}
		}
		vols = append(vols, finish(vs, p))
	}
	sort.Slice(vols, func(i, j int) bool { return vols[i].Name < vols[j].Name })
	pol.Status.Volumes = vols
	pol.Status.ObservedGeneration = pol.Generation
	if len(problems) > 0 {
		r.setCondition(&pol, "Ready", metav1.ConditionFalse, "Error", strings.Join(problems, "; "))
	} else {
		r.setCondition(&pol, "Ready", metav1.ConditionTrue, "Reconciled", fmt.Sprintf("%d volumes", len(vols)))
	}
	blocked := 0
	for _, v := range vols {
		if v.Decision == string(plan.Blocked) || v.Decision == string(plan.AtMax) {
			blocked++
		}
	}
	if blocked > 0 {
		r.setCondition(&pol, "GrowBlocked", metav1.ConditionTrue, "NeedsAttention", fmt.Sprintf("%d volumes need a grow that cannot happen now", blocked))
	} else {
		r.setCondition(&pol, "GrowBlocked", metav1.ConditionFalse, "None", "")
	}
	observe(pol.Namespace, pol.Name, vols)
	if err := r.Status().Update(ctx, &pol); err != nil {
		return ctrl.Result{}, err
	}
	return ctrl.Result{RequeueAfter: r.Interval}, nil
}

// mountNodes maps PVC name to the node of a running pod that mounts it.
func (r *Reconciler) mountNodes(ctx context.Context, ns string) (map[string]string, error) {
	var pods corev1.PodList
	if err := r.List(ctx, &pods, client.InNamespace(ns)); err != nil {
		return nil, err
	}
	out := map[string]string{}
	for _, p := range pods.Items {
		if p.Status.Phase != corev1.PodRunning || p.Spec.NodeName == "" {
			continue
		}
		for _, v := range p.Spec.Volumes {
			if v.PersistentVolumeClaim != nil {
				out[v.PersistentVolumeClaim.ClaimName] = p.Spec.NodeName
			}
		}
	}
	return out, nil
}

// trackModifications records a modification when one is applied: the PVC's status capacity or
// its current VolumeAttributesClass changed since the last reconcile, whoever asked for it. A
// request that is never applied (refused, or replaced by a larger one while EBS was optimizing)
// is not counted. The first time a PVC is seen nothing is recorded: earlier changes are unknown,
// and the provider's refusal ("Wait until") covers that gap.
func trackModifications(vs *v1.VolumeStatus, pvc *corev1.PersistentVolumeClaim, now time.Time) {
	req := pvc.Spec.Resources.Requests[corev1.ResourceStorage]
	applied := pvc.Status.Capacity[corev1.ResourceStorage]
	size, vac := applied.String(), ""
	if pvc.Status.CurrentVolumeAttributesClassName != nil {
		vac = *pvc.Status.CurrentVolumeAttributesClassName
	}
	seen := vs.AppliedSize != ""
	if seen && size != vs.AppliedSize {
		vs.Modifications = append(vs.Modifications, metav1.Time{Time: now})
	}
	if seen && vac != vs.AttributesClass {
		vs.Modifications = append(vs.Modifications, metav1.Time{Time: now})
	}
	vs.RequestSize, vs.AppliedSize, vs.AttributesClass = req.String(), size, vac
	var keep []metav1.Time
	for _, t := range vs.Modifications {
		if now.Sub(t.Time) < 24*time.Hour {
			keep = append(keep, t)
		}
	}
	vs.Modifications = keep
}

// refusedUntil finds the latest provider refusal with a "Wait until" time in the PVC's events.
func (r *Reconciler) refusedUntil(ctx context.Context, pvc *corev1.PersistentVolumeClaim) *time.Time {
	var evs corev1.EventList
	if err := r.List(ctx, &evs, client.InNamespace(pvc.Namespace)); err != nil {
		return nil
	}
	var latest *time.Time
	for _, e := range evs.Items {
		if e.InvolvedObject.UID != pvc.UID || e.Type != corev1.EventTypeWarning {
			continue
		}
		m := waitUntil.FindStringSubmatch(e.Message)
		if m == nil {
			continue
		}
		t, err := time.Parse(time.RFC3339Nano, m[1])
		if err == nil && (latest == nil || t.After(*latest)) {
			latest = &t
		}
	}
	return latest
}

// rateWindow: the kubelet refreshes volume stats about once a minute, so a rate measured between
// two 30 s samples can be off several times (S8 run 1: "full in 21m" for a volume that had
// 76 min). The rate is measured over at least this long.
const rateWindow = 10 * time.Minute

// sample stores the usage and the growth rate, measured from an anchor sample at least
// rateWindow old. Before the first full window, a provisional rate is used once 3 min have passed.
func sample(vs *v1.VolumeStatus, st usage.Stat, now time.Time) {
	vs.Capacity, vs.Used = st.Capacity, st.Used
	vs.UsedPercent = int32(100 * st.Used / max(st.Capacity, 1))
	vs.SampledAt = metav1.Time{Time: now}
	if vs.RateFrom == nil {
		vs.RateFrom, vs.RateFromUsed = &metav1.Time{Time: now}, st.Used
		return
	}
	el := now.Sub(vs.RateFrom.Time)
	if el < 3*time.Minute || (el < rateWindow && vs.GrowthPerHour > 0) {
		return
	}
	rate := float64(st.Used-vs.RateFromUsed) / el.Hours()
	if rate < 0 {
		rate = 0
	}
	vs.GrowthPerHour = int64(rate)
	if el >= rateWindow {
		vs.RateFrom, vs.RateFromUsed = &metav1.Time{Time: now}, st.Used
	}
}

func (r *Reconciler) grow(ctx context.Context, pvc *corev1.PersistentVolumeClaim, size int64, cnpg bool) error {
	q := resource.NewQuantity(size, resource.BinarySI)
	patch := client.MergeFrom(pvc.DeepCopy())
	if pvc.Spec.Resources.Requests == nil {
		pvc.Spec.Resources.Requests = corev1.ResourceList{}
	}
	pvc.Spec.Resources.Requests[corev1.ResourceStorage] = *q
	if err := r.Patch(ctx, pvc, patch); err != nil {
		return fmt.Errorf("patch PVC %s: %w", pvc.Name, err)
	}
	name := pvc.Labels["cnpg.io/cluster"]
	if !cnpg || name == "" {
		return nil
	}
	c := &unstructured.Unstructured{}
	c.SetGroupVersionKind(cnpgCluster)
	if err := r.Get(ctx, types.NamespacedName{Namespace: pvc.Namespace, Name: name}, c); err != nil {
		return fmt.Errorf("get CNPG Cluster %s: %w", name, err)
	}
	cur, _, _ := unstructured.NestedString(c.Object, "spec", "storage", "size")
	if cq, err := resource.ParseQuantity(cur); err == nil && cq.Cmp(*q) >= 0 {
		return nil
	}
	body := fmt.Appendf(nil, `{"spec":{"storage":{"size":%q}}}`, q.String())
	if err := r.Patch(ctx, c, client.RawPatch(types.MergePatchType, body)); err != nil {
		return fmt.Errorf("patch CNPG Cluster %s storage.size: %w", name, err)
	}
	return nil
}

func alreadyRequested(pvc *corev1.PersistentVolumeClaim, size int64) bool {
	req := pvc.Spec.Resources.Requests[corev1.ResourceStorage]
	return req.Value() >= size
}

func finish(vs v1.VolumeStatus, p plan.Policy) v1.VolumeStatus {
	vs.BudgetLeft = int32(p.ModificationsPer24h - len(vs.Modifications))
	return vs
}

func volumeOf(vs v1.VolumeStatus) plan.Volume {
	v := plan.Volume{Capacity: vs.Capacity, Used: vs.Used, GrowthPerHour: vs.GrowthPerHour}
	for _, t := range vs.Modifications {
		v.Modifications = append(v.Modifications, t.Time)
	}
	if vs.NotBefore != nil {
		v.NotBefore = vs.NotBefore.Time
	}
	return v
}

func policyOf(s v1.VolumeGrowPolicySpec) plan.Policy {
	p := plan.Policy{
		GrowAtPercent:       float64(or(s.GrowAtPercent, 80)),
		EmergencyPercent:    float64(or(s.EmergencyPercent, 95)),
		TargetPercent:       float64(or(s.TargetPercent, 60)),
		MinGrowPercent:      float64(or(s.MinGrowPercent, 20)),
		LeadTime:            2 * time.Hour,
		MinLast:             time.Hour,
		ModificationsPer24h: int(or(s.ModificationsPer24h, 4)),
		Reserve:             1,
	}
	if s.LeadTime != nil {
		p.LeadTime = s.LeadTime.Duration
	}
	if s.MinLastAfterGrow != nil {
		p.MinLast = s.MinLastAfterGrow.Duration
	}
	if s.MaxSize != nil {
		p.MaxSize = s.MaxSize.Value()
	}
	if s.MaxGrowFactor != nil {
		p.MaxGrowFactor = float64(*s.MaxGrowFactor)
	}
	if s.Reserve != nil {
		p.Reserve = int(*s.Reserve)
	}
	return p
}

func (r *Reconciler) setCondition(pol *v1.VolumeGrowPolicy, t string, s metav1.ConditionStatus, reason, msg string) {
	meta.SetStatusCondition(&pol.Status.Conditions, metav1.Condition{
		Type: t, Status: s, Reason: reason, Message: msg, ObservedGeneration: pol.Generation,
	})
}

func pct(st usage.Stat) string { return fmt.Sprintf("%d%%", 100*st.Used/max(st.Capacity, 1)) }

func or(v, d int32) int32 {
	if v == 0 {
		return d
	}
	return v
}

func boolOr(b *bool, d bool) bool {
	if b == nil {
		return d
	}
	return *b
}
