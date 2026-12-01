// Package v1alpha1 is the VolumeGrowPolicy API.
//
// A VolumeGrowPolicy selects PVCs in its namespace and grows them before they fill, within the
// provider's modification budget (EBS: 4 per volume per rolling 24 h).
//
// +kubebuilder:object:generate=true
// +groupName=storage.cnpg-eks-drills.io
package v1alpha1

import (
	"k8s.io/apimachinery/pkg/api/resource"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/runtime"
	"k8s.io/apimachinery/pkg/runtime/schema"
)

var (
	GroupVersion  = schema.GroupVersion{Group: "storage.cnpg-eks-drills.io", Version: "v1alpha1"}
	SchemeBuilder = runtime.NewSchemeBuilder(func(s *runtime.Scheme) error {
		s.AddKnownTypes(GroupVersion, &VolumeGrowPolicy{}, &VolumeGrowPolicyList{})
		metav1.AddToGroupVersion(s, GroupVersion)
		return nil
	})
	AddToScheme = SchemeBuilder.AddToScheme
)

type VolumeGrowPolicySpec struct {
	// Selector picks PVCs in the policy's namespace, e.g. cnpg.io/cluster: pg.
	Selector metav1.LabelSelector `json:"selector"`
	// MaxGrowFactor: one grow is at most this many times the current size. Default 3.
	// +kubebuilder:validation:Minimum=2
	// +optional
	MaxGrowFactor *int32 `json:"maxGrowFactor,omitempty"`
	// GrowAtPercent: grow when used/capacity reaches this. Default 80.
	// +kubebuilder:validation:Minimum=1
	// +kubebuilder:validation:Maximum=99
	// +optional
	GrowAtPercent int32 `json:"growAtPercent,omitempty"`
	// EmergencyPercent: the reserved modification is spent only at or above this. Default 95.
	// +kubebuilder:validation:Minimum=1
	// +kubebuilder:validation:Maximum=99
	// +optional
	EmergencyPercent int32 `json:"emergencyPercent,omitempty"`
	// TargetPercent: after a grow, used/capacity is at most this. Default 60.
	// +kubebuilder:validation:Minimum=1
	// +kubebuilder:validation:Maximum=99
	// +optional
	TargetPercent int32 `json:"targetPercent,omitempty"`
	// MinGrowPercent: never grow by less than this. Default 20.
	// +kubebuilder:validation:Minimum=1
	// +kubebuilder:validation:Maximum=1000
	// +optional
	MinGrowPercent int32 `json:"minGrowPercent,omitempty"`
	// LeadTime: also grow when the volume would be full within this, at the observed rate. Default 2h.
	LeadTime *metav1.Duration `json:"leadTime,omitempty"`
	// MinLastAfterGrow: each grow must last at least this at the observed rate. After a grow EBS
	// refuses changes until it finishes optimizing the volume (minutes to hours). Default 1h.
	// +optional
	MinLastAfterGrow *metav1.Duration `json:"minLastAfterGrow,omitempty"`
	// MaxSize: never grow beyond this. Empty means no limit.
	MaxSize *resource.Quantity `json:"maxSize,omitempty"`
	// ModificationsPer24h is the provider budget per volume. Default 4 (EBS).
	// +kubebuilder:validation:Minimum=1
	// +optional
	ModificationsPer24h int32 `json:"modificationsPer24h,omitempty"`
	// Reserve: modifications kept for an emergency. Default 1.
	// +kubebuilder:validation:Minimum=0
	// +optional
	Reserve *int32 `json:"reserve,omitempty"`
	// UpdateCNPGCluster: when a PVC has the cnpg.io/cluster label, also raise that Cluster's
	// spec.storage.size, after the PVC, so CloudNativePG does not undo or lag the grow. Default true.
	UpdateCNPGCluster *bool `json:"updateCNPGCluster,omitempty"`
	// DryRun: decide and report, but change nothing.
	DryRun bool `json:"dryRun,omitempty"`
}

type VolumeStatus struct {
	Name string `json:"name"`
	// Capacity and Used are what the filesystem reports, in bytes.
	Capacity int64 `json:"capacity"`
	Used     int64 `json:"used"`
	// UsedPercent of what the database can use.
	UsedPercent int32 `json:"usedPercent"`
	// GrowthPerHour in bytes, smoothed. 0 when not growing.
	GrowthPerHour int64       `json:"growthPerHour"`
	SampledAt     metav1.Time `json:"sampledAt"`
	// RateFromUsed and RateFrom: the sample the growth rate is measured from. The kubelet
	// refreshes volume stats about once a minute, so the rate is measured over minutes, not seconds.
	RateFromUsed int64        `json:"rateFromUsed,omitempty"`
	RateFrom     *metav1.Time `json:"rateFrom,omitempty"`
	// RequestSize, AppliedSize and AttributesClass last seen on the PVC. A modification is counted
	// when it is applied (status capacity or current VolumeAttributesClass changes), by anyone.
	RequestSize     string `json:"requestSize,omitempty"`
	AppliedSize     string `json:"appliedSize,omitempty"`
	AttributesClass string `json:"attributesClass,omitempty"`
	// Modifications applied in the last 24 h: grows and performance changes, by anyone.
	Modifications []metav1.Time `json:"modifications,omitempty"`
	// BudgetLeft is ModificationsPer24h minus Modifications.
	BudgetLeft int32 `json:"budgetLeft"`
	// NotBefore: the provider refused a change until then ("Wait until ..." in a resize event).
	NotBefore *metav1.Time `json:"notBefore,omitempty"`
	// Decision is None, Grow, Pending (a resize is still being applied), Blocked or AtMax.
	Decision string       `json:"decision"`
	Reason   string       `json:"reason"`
	Until    *metav1.Time `json:"until,omitempty"`
	LastGrow *metav1.Time `json:"lastGrow,omitempty"`
}

type VolumeGrowPolicyStatus struct {
	ObservedGeneration int64              `json:"observedGeneration,omitempty"`
	Volumes            []VolumeStatus     `json:"volumes,omitempty"`
	Conditions         []metav1.Condition `json:"conditions,omitempty"`
}

// +kubebuilder:object:root=true
// +kubebuilder:subresource:status
// +kubebuilder:resource:shortName=vgp
// +kubebuilder:printcolumn:name="Ready",type=string,JSONPath=`.status.conditions[?(@.type=="Ready")].status`
// +kubebuilder:printcolumn:name="Blocked",type=string,JSONPath=`.status.conditions[?(@.type=="GrowBlocked")].status`
// +kubebuilder:printcolumn:name="Age",type=date,JSONPath=`.metadata.creationTimestamp`
// +kubebuilder:validation:XValidation:rule="!has(self.spec.targetPercent) || !has(self.spec.growAtPercent) || self.spec.targetPercent < self.spec.growAtPercent",message="targetPercent must be below growAtPercent"
// +kubebuilder:validation:XValidation:rule="!has(self.spec.emergencyPercent) || !has(self.spec.growAtPercent) || self.spec.emergencyPercent >= self.spec.growAtPercent",message="emergencyPercent must be at least growAtPercent"
type VolumeGrowPolicy struct {
	metav1.TypeMeta   `json:",inline"`
	metav1.ObjectMeta `json:"metadata,omitempty"`
	Spec              VolumeGrowPolicySpec   `json:"spec"`
	Status            VolumeGrowPolicyStatus `json:"status,omitempty"`
}

// +kubebuilder:object:root=true
type VolumeGrowPolicyList struct {
	metav1.TypeMeta `json:",inline"`
	metav1.ListMeta `json:"metadata,omitempty"`
	Items           []VolumeGrowPolicy `json:"items"`
}
