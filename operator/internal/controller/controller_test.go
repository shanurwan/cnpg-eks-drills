package controller

import (
	"context"
	"testing"
	"time"

	corev1 "k8s.io/api/core/v1"
	"k8s.io/apimachinery/pkg/api/resource"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
	"k8s.io/apimachinery/pkg/runtime"
	"k8s.io/apimachinery/pkg/types"
	clientgoscheme "k8s.io/client-go/kubernetes/scheme"
	"k8s.io/client-go/tools/record"
	ctrl "sigs.k8s.io/controller-runtime"
	"sigs.k8s.io/controller-runtime/pkg/client"
	"sigs.k8s.io/controller-runtime/pkg/client/fake"

	v1 "github.com/shanurwan/cnpg-eks-drills/operator/api/v1alpha1"
	"github.com/shanurwan/cnpg-eks-drills/operator/internal/plan"
	"github.com/shanurwan/cnpg-eks-drills/operator/internal/usage"
)

const ns = "drill"

var t0 = time.Date(2026, 12, 1, 4, 0, 0, 0, time.UTC)

type fakeUsage map[usage.Key]usage.Stat

func (f fakeUsage) Node(context.Context, string) (map[usage.Key]usage.Stat, error) { return f, nil }

type env struct {
	c   client.Client
	r   *Reconciler
	now time.Time
	use fakeUsage
	rec *record.FakeRecorder
}

func setup(t *testing.T, sizeGi int64, extra ...client.Object) *env {
	t.Helper()
	s := runtime.NewScheme()
	_ = clientgoscheme.AddToScheme(s)
	_ = v1.AddToScheme(s)
	pvc := &corev1.PersistentVolumeClaim{
		ObjectMeta: metav1.ObjectMeta{Name: "pg-1", Namespace: ns, UID: "pvc-uid", Labels: map[string]string{"cnpg.io/cluster": "pg"}},
		Spec: corev1.PersistentVolumeClaimSpec{Resources: corev1.VolumeResourceRequirements{
			Requests: corev1.ResourceList{corev1.ResourceStorage: *resource.NewQuantity(sizeGi*plan.GiB, resource.BinarySI)}}},
		Status: corev1.PersistentVolumeClaimStatus{Phase: corev1.ClaimBound,
			Capacity: corev1.ResourceList{corev1.ResourceStorage: *resource.NewQuantity(sizeGi*plan.GiB, resource.BinarySI)}},
	}
	pod := &corev1.Pod{
		ObjectMeta: metav1.ObjectMeta{Name: "pg-1", Namespace: ns},
		Spec: corev1.PodSpec{NodeName: "n1", Volumes: []corev1.Volume{{Name: "pgdata",
			VolumeSource: corev1.VolumeSource{PersistentVolumeClaim: &corev1.PersistentVolumeClaimVolumeSource{ClaimName: "pg-1"}}}}},
		Status: corev1.PodStatus{Phase: corev1.PodRunning},
	}
	cluster := &unstructured.Unstructured{}
	cluster.SetGroupVersionKind(cnpgCluster)
	cluster.SetNamespace(ns)
	cluster.SetName("pg")
	_ = unstructured.SetNestedField(cluster.Object, "2Gi", "spec", "storage", "size")
	pol := &v1.VolumeGrowPolicy{
		ObjectMeta: metav1.ObjectMeta{Name: "pg", Namespace: ns},
		Spec:       v1.VolumeGrowPolicySpec{Selector: metav1.LabelSelector{MatchLabels: map[string]string{"cnpg.io/cluster": "pg"}}},
	}
	objs := append([]client.Object{pvc, pod, cluster, pol}, extra...)
	c := fake.NewClientBuilder().WithScheme(s).WithObjects(objs...).WithStatusSubresource(&v1.VolumeGrowPolicy{}, &corev1.PersistentVolumeClaim{}).Build()
	e := &env{c: c, now: t0, use: fakeUsage{}, rec: record.NewFakeRecorder(100)}
	e.r = &Reconciler{Client: c, Usage: e.use, Recorder: e.rec, Interval: 30 * time.Second, Now: func() time.Time { return e.now }}
	return e
}

func (e *env) reconcile(t *testing.T) v1.VolumeStatus {
	t.Helper()
	if _, err := e.r.Reconcile(context.Background(), ctrl.Request{NamespacedName: types.NamespacedName{Namespace: ns, Name: "pg"}}); err != nil {
		t.Fatal(err)
	}
	var pol v1.VolumeGrowPolicy
	if err := e.c.Get(context.Background(), types.NamespacedName{Namespace: ns, Name: "pg"}, &pol); err != nil {
		t.Fatal(err)
	}
	if len(pol.Status.Volumes) != 1 {
		t.Fatalf("status has %d volumes", len(pol.Status.Volumes))
	}
	return pol.Status.Volumes[0]
}

func (e *env) set(usedGi, capGi float64) {
	e.use[usage.Key{Namespace: ns, Name: "pg-1"}] = usage.Stat{Capacity: int64(capGi * float64(plan.GiB)), Used: int64(usedGi * float64(plan.GiB))}
}

// resized plays the CSI resizer: the requested size and attributes class become the applied ones.
func (e *env) resized(t *testing.T) {
	t.Helper()
	ctx := context.Background()
	var p corev1.PersistentVolumeClaim
	if err := e.c.Get(ctx, types.NamespacedName{Namespace: ns, Name: "pg-1"}, &p); err != nil {
		t.Fatal(err)
	}
	p.Status.Capacity = corev1.ResourceList{corev1.ResourceStorage: p.Spec.Resources.Requests[corev1.ResourceStorage]}
	p.Status.CurrentVolumeAttributesClassName = p.Spec.VolumeAttributesClassName
	if err := e.c.Status().Update(ctx, &p); err != nil {
		t.Fatal(err)
	}
}

func (e *env) sizes(t *testing.T) (pvc, cluster string) {
	t.Helper()
	var p corev1.PersistentVolumeClaim
	_ = e.c.Get(context.Background(), types.NamespacedName{Namespace: ns, Name: "pg-1"}, &p)
	q := p.Spec.Resources.Requests[corev1.ResourceStorage]
	c := &unstructured.Unstructured{}
	c.SetGroupVersionKind(cnpgCluster)
	_ = e.c.Get(context.Background(), types.NamespacedName{Namespace: ns, Name: "pg"}, c)
	s, _, _ := unstructured.NestedString(c.Object, "spec", "storage", "size")
	return q.String(), s
}

func TestBelowThresholdNothingChanges(t *testing.T) {
	e := setup(t, 10)
	e.set(5, 10)
	vs := e.reconcile(t)
	if vs.Decision != "None" {
		t.Fatalf("decision %s: %s", vs.Decision, vs.Reason)
	}
	if p, c := e.sizes(t); p != "10Gi" || c != "2Gi" {
		t.Fatalf("sizes changed: pvc %s cluster %s", p, c)
	}
}

func TestGrowRaisesPVCAndCluster(t *testing.T) {
	e := setup(t, 10)
	e.set(8.5, 10)
	vs := e.reconcile(t)
	if vs.Decision != "Grow" || vs.LastGrow == nil {
		t.Fatalf("decision %s: %s", vs.Decision, vs.Reason)
	}
	if p, c := e.sizes(t); p != "15Gi" || c != "15Gi" { // 8.5/0.6 = 14.2 -> 15
		t.Fatalf("pvc %s cluster %s, want 15Gi both", p, c)
	}
	// Until the resizer applies it: Pending, no second request, nothing counted yet.
	e.now = e.now.Add(30 * time.Second)
	e.set(9.5, 10)
	vs = e.reconcile(t)
	if vs.Decision != "Pending" || len(vs.Modifications) != 0 {
		t.Fatalf("before the resize is applied: decision %s, %d modifications", vs.Decision, len(vs.Modifications))
	}
	if p, _ := e.sizes(t); p != "15Gi" {
		t.Fatalf("asked again while pending: pvc %s", p)
	}
	// Applied: counted once.
	e.resized(t)
	e.now = e.now.Add(30 * time.Second)
	e.set(9.5, 15)
	vs = e.reconcile(t)
	if len(vs.Modifications) != 1 || vs.BudgetLeft != 3 {
		t.Fatalf("modifications %d budget %d, want 1 and 3", len(vs.Modifications), vs.BudgetLeft)
	}
}

func TestChangesByOthersCountAgainstTheBudget(t *testing.T) {
	e := setup(t, 10)
	e.set(5, 10)
	e.reconcile(t)
	ctx := context.Background()
	for i, vac := range []string{"gp3-4000", "gp3-5000", "gp3-6000"} {
		var p corev1.PersistentVolumeClaim
		_ = e.c.Get(ctx, types.NamespacedName{Namespace: ns, Name: "pg-1"}, &p)
		p.Spec.VolumeAttributesClassName = &vac
		if err := e.c.Update(ctx, &p); err != nil {
			t.Fatal(err)
		}
		e.resized(t)
		e.now = e.now.Add(time.Hour)
		if vs := e.reconcile(t); len(vs.Modifications) != i+1 {
			t.Fatalf("after %d changes: %d modifications recorded", i+1, len(vs.Modifications))
		}
	}
	// 3 used, only the reserve left, 85% is not an emergency: blocked, nothing patched.
	e.set(8.5, 10)
	vs := e.reconcile(t)
	if vs.Decision != "Blocked" || vs.BudgetLeft != 1 {
		t.Fatalf("decision %s budget %d: %s", vs.Decision, vs.BudgetLeft, vs.Reason)
	}
	if want := t0.Add(time.Hour + 24*time.Hour); !vs.Until.Time.Equal(want) {
		t.Fatalf("until %s, want %s", vs.Until.Time, want)
	}
	if p, _ := e.sizes(t); p != "10Gi" {
		t.Fatalf("pvc changed to %s while blocked", p)
	}
	// 97% is an emergency: the reserve is spent.
	e.set(9.7, 10)
	if vs := e.reconcile(t); vs.Decision != "Grow" {
		t.Fatalf("decision %s at 97%%: %s", vs.Decision, vs.Reason)
	}
	e.resized(t)
	e.now = e.now.Add(30 * time.Second) // the next interval sees it applied
	e.set(9.7, 17)
	e.reconcile(t)
	// Modifications older than 24 h drop out of the record.
	e.now = e.now.Add(25 * time.Hour)
	e.set(1, 17)
	if vs := e.reconcile(t); vs.BudgetLeft != 4 {
		t.Fatalf("budget %d after 25 h, want 4", vs.BudgetLeft)
	}
}

func TestProviderRefusalBlocksUntilItsTime(t *testing.T) {
	until := t0.Add(20 * time.Hour)
	ev := &corev1.Event{
		ObjectMeta:     metav1.ObjectMeta{Name: "pg-1.refused", Namespace: ns},
		InvolvedObject: corev1.ObjectReference{Kind: "PersistentVolumeClaim", Namespace: ns, Name: "pg-1", UID: "pvc-uid"},
		Type:           corev1.EventTypeWarning,
		Reason:         "VolumeResizeFailed",
		Message: `resize volume "pvc-x" by resizer "ebs.csi.aws.com" failed: rpc error: code = Internal desc = Could not resize volume "vol-1": ` +
			`operation error EC2: ModifyVolume, api error VolumeModificationRateExceeded: You've reached the maximum modification rate per volume limit. ` +
			`Wait until ` + until.Format("2006-01-02T15:04:05.000Z") + ` before you can issue the next modification request for this volume.`,
	}
	e := setup(t, 10, ev)
	e.set(9, 10)
	vs := e.reconcile(t)
	if vs.Decision != "Blocked" || vs.NotBefore == nil || !vs.NotBefore.Time.Equal(until) {
		t.Fatalf("decision %s notBefore %v: %s", vs.Decision, vs.NotBefore, vs.Reason)
	}
	// After that time the grow happens.
	e.now = until.Add(time.Minute)
	if vs := e.reconcile(t); vs.Decision != "Grow" || vs.NotBefore != nil {
		t.Fatalf("decision %s notBefore %v after the wait", vs.Decision, vs.NotBefore)
	}
}

func TestDryRunChangesNothing(t *testing.T) {
	e := setup(t, 10)
	var pol v1.VolumeGrowPolicy
	ctx := context.Background()
	_ = e.c.Get(ctx, types.NamespacedName{Namespace: ns, Name: "pg"}, &pol)
	pol.Spec.DryRun = true
	_ = e.c.Update(ctx, &pol)
	e.set(9, 10)
	vs := e.reconcile(t)
	if vs.Decision != "Grow" || vs.LastGrow != nil {
		t.Fatalf("dry run: decision %s lastGrow %v", vs.Decision, vs.LastGrow)
	}
	if p, c := e.sizes(t); p != "10Gi" || c != "2Gi" {
		t.Fatalf("dry run changed sizes: pvc %s cluster %s", p, c)
	}
}

func TestClusterNeverShrinks(t *testing.T) {
	e := setup(t, 10)
	c := &unstructured.Unstructured{}
	c.SetGroupVersionKind(cnpgCluster)
	ctx := context.Background()
	_ = e.c.Get(ctx, types.NamespacedName{Namespace: ns, Name: "pg"}, c)
	_ = unstructured.SetNestedField(c.Object, "50Gi", "spec", "storage", "size")
	_ = e.c.Update(ctx, c)
	e.set(8.5, 10)
	e.reconcile(t)
	if p, cs := e.sizes(t); p != "15Gi" || cs != "50Gi" {
		t.Fatalf("pvc %s cluster %s, want 15Gi and 50Gi kept", p, cs)
	}
}

// A request that was replaced before it was applied is not counted: EBS saw one modification.
func TestReplacedRequestCountsOnce(t *testing.T) {
	e := setup(t, 10)
	e.set(5, 10)
	e.reconcile(t)
	ctx := context.Background()
	for _, size := range []string{"12Gi", "20Gi"} {
		var p corev1.PersistentVolumeClaim
		_ = e.c.Get(ctx, types.NamespacedName{Namespace: ns, Name: "pg-1"}, &p)
		p.Spec.Resources.Requests[corev1.ResourceStorage] = resource.MustParse(size)
		_ = e.c.Update(ctx, &p)
		e.now = e.now.Add(time.Minute)
		if vs := e.reconcile(t); vs.Decision != "Pending" {
			t.Fatalf("%s requested: decision %s", size, vs.Decision)
		}
	}
	e.resized(t)
	e.now = e.now.Add(time.Minute)
	e.set(5, 20)
	if vs := e.reconcile(t); len(vs.Modifications) != 1 {
		t.Fatalf("%d modifications, want 1", len(vs.Modifications))
	}
}

// The kubelet refreshes volume stats about once a minute: used moves in steps. The rate must come
// from the trend over minutes, not from one step between two 30 s samples.
func TestRateIgnoresKubeletStatSteps(t *testing.T) {
	e := setup(t, 100)
	used := 10.0
	e.set(used, 100)
	e.reconcile(t)
	var vs v1.VolumeStatus
	for i := 1; i <= 24; i++ { // 12 min of 30 s samples
		e.now = e.now.Add(30 * time.Second)
		if i%2 == 0 { // a 1-minute step of 0.1 GiB: 6 GiB/h
			used += 0.1
		}
		e.set(used, 100)
		vs = e.reconcile(t)
	}
	got := float64(vs.GrowthPerHour) / float64(plan.GiB)
	if got < 5.0 || got > 7.0 {
		t.Fatalf("rate %.2f GiB/h, want about 6", got)
	}
}
