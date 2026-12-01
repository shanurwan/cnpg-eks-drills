package controller

import (
	"github.com/prometheus/client_golang/prometheus"
	"sigs.k8s.io/controller-runtime/pkg/metrics"

	v1 "github.com/shanurwan/cnpg-eks-drills/operator/api/v1alpha1"
	"github.com/shanurwan/cnpg-eks-drills/operator/internal/plan"
)

// Metrics for alerting. The one that matters most: a volume that needs a grow that cannot
// happen (volumegrow_blocked == 1) is a disk that will fill. Page on it.
var (
	usedRatio = prometheus.NewGaugeVec(prometheus.GaugeOpts{
		Name: "volumegrow_used_ratio", Help: "Used / capacity of the filesystem, 0-1.",
	}, []string{"namespace", "policy", "pvc"})
	budgetLeft = prometheus.NewGaugeVec(prometheus.GaugeOpts{
		Name: "volumegrow_budget_left", Help: "Provider modifications left in the rolling 24 h.",
	}, []string{"namespace", "policy", "pvc"})
	growthPerHour = prometheus.NewGaugeVec(prometheus.GaugeOpts{
		Name: "volumegrow_growth_bytes_per_hour", Help: "Smoothed growth of used bytes.",
	}, []string{"namespace", "policy", "pvc"})
	blocked = prometheus.NewGaugeVec(prometheus.GaugeOpts{
		Name: "volumegrow_blocked", Help: "1 when a grow is needed but not allowed now, or the maximum size is reached.",
	}, []string{"namespace", "policy", "pvc"})
	grows = prometheus.NewCounterVec(prometheus.CounterOpts{
		Name: "volumegrow_grows_total", Help: "Grows requested.",
	}, []string{"namespace", "policy", "pvc"})
)

func init() {
	metrics.Registry.MustRegister(usedRatio, budgetLeft, growthPerHour, blocked, grows)
}

func observe(ns, policy string, vols []v1.VolumeStatus) {
	for _, v := range vols {
		l := prometheus.Labels{"namespace": ns, "policy": policy, "pvc": v.Name}
		if v.Capacity > 0 {
			usedRatio.With(l).Set(float64(v.Used) / float64(v.Capacity))
		}
		budgetLeft.With(l).Set(float64(v.BudgetLeft))
		growthPerHour.With(l).Set(float64(v.GrowthPerHour))
		b := 0.0
		if v.Decision == string(plan.Blocked) || v.Decision == string(plan.AtMax) {
			b = 1
		}
		blocked.With(l).Set(b)
	}
}
