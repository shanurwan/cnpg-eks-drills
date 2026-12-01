// volumegrow: grows PVCs before they fill, within the provider's modification budget.
package main

import (
	"flag"
	"os"
	"time"

	"k8s.io/apimachinery/pkg/runtime"
	"k8s.io/client-go/kubernetes"
	clientgoscheme "k8s.io/client-go/kubernetes/scheme"
	ctrl "sigs.k8s.io/controller-runtime"
	"sigs.k8s.io/controller-runtime/pkg/healthz"
	"sigs.k8s.io/controller-runtime/pkg/log/zap"
	metricsserver "sigs.k8s.io/controller-runtime/pkg/metrics/server"

	v1 "github.com/shanurwan/cnpg-eks-drills/operator/api/v1alpha1"
	"github.com/shanurwan/cnpg-eks-drills/operator/internal/controller"
	"github.com/shanurwan/cnpg-eks-drills/operator/internal/usage"
)

func main() {
	var (
		metricsAddr, probeAddr string
		leaderElect            bool
		interval               time.Duration
	)
	flag.StringVar(&metricsAddr, "metrics-bind-address", ":8080", "Prometheus metrics address")
	flag.StringVar(&probeAddr, "health-probe-bind-address", ":8081", "liveness and readiness probes")
	flag.BoolVar(&leaderElect, "leader-elect", true, "one active replica at a time")
	flag.DurationVar(&interval, "interval", 30*time.Second, "how often each policy is evaluated")
	opts := zap.Options{}
	opts.BindFlags(flag.CommandLine)
	flag.Parse()
	ctrl.SetLogger(zap.New(zap.UseFlagOptions(&opts)))
	lg := ctrl.Log.WithName("setup")

	scheme := runtime.NewScheme()
	must(clientgoscheme.AddToScheme(scheme))
	must(v1.AddToScheme(scheme))

	cfg := ctrl.GetConfigOrDie()
	mgr, err := ctrl.NewManager(cfg, ctrl.Options{
		Scheme:                        scheme,
		Metrics:                       metricsserver.Options{BindAddress: metricsAddr},
		HealthProbeBindAddress:        probeAddr,
		LeaderElection:                leaderElect,
		LeaderElectionID:              "volumegrow.storage.cnpg-eks-drills.io",
		LeaderElectionReleaseOnCancel: true,
	})
	if err != nil {
		lg.Error(err, "manager")
		os.Exit(1)
	}
	cs, err := kubernetes.NewForConfig(cfg)
	if err != nil {
		lg.Error(err, "clientset")
		os.Exit(1)
	}
	r := &controller.Reconciler{
		Client:   mgr.GetClient(),
		Usage:    usage.Reader{Client: cs.CoreV1().RESTClient()},
		Recorder: mgr.GetEventRecorderFor("volumegrow"),
		Interval: interval,
		Now:      time.Now,
	}
	if err := r.SetupWithManager(mgr); err != nil {
		lg.Error(err, "controller")
		os.Exit(1)
	}
	must(mgr.AddHealthzCheck("healthz", healthz.Ping))
	must(mgr.AddReadyzCheck("readyz", healthz.Ping))
	lg.Info("starting", "interval", interval)
	if err := mgr.Start(ctrl.SetupSignalHandler()); err != nil {
		lg.Error(err, "manager stopped")
		os.Exit(1)
	}
}

func must(err error) {
	if err != nil {
		ctrl.Log.Error(err, "setup")
		os.Exit(1)
	}
}
