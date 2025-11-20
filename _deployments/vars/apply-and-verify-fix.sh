#!/bin/bash
set -e

echo "=== Applying Hubble Flow Fix with Proper Settings ==="
echo ""

echo "Current ConfigMap values:"
echo "  devices: $(kubectl -n kube-system get cm cilium-config -o yaml | grep '^  devices:' | awk '{print $2}')"
echo "  hubble-ring-size: $(kubectl -n kube-system get cm cilium-config -o yaml | grep 'hubble-ring-size:' | awk '{print $2}' || echo 'NOT SET (default 4095)')"
echo "  hubble-skip-unknown-cgroup-ids: $(kubectl -n kube-system get cm cilium-config -o yaml | grep 'hubble-skip-unknown-cgroup-ids:' | awk '{print $2}')"
echo ""

echo "Current Hubble buffer status:"
kubectl -n kube-system exec -it ds/cilium -- cilium status | grep "Current/Max Flows" || true
echo ""

read -p "Apply fix? This will upgrade Cilium and restart pods (y/n): " -n 1 -r
echo
if [[ ! $REPLY =~ ^[Yy]$ ]]; then
    echo "Aborted"
    exit 1
fi

echo ""
echo "Applying fixes via Helm..."
helm upgrade cilium cilium/cilium \
  -n kube-system \
  -f cilium-mgmt-fixed.yaml

echo ""
echo "Waiting for Cilium DaemonSet rollout..."
kubectl -n kube-system rollout status ds/cilium --timeout=10m

echo ""
echo "Waiting for Hubble Relay deployment..."
kubectl -n kube-system rollout status deployment/hubble-relay --timeout=5m

echo ""
echo "=== Verifying Changes ==="
echo ""

echo "New ConfigMap values:"
echo "  devices: $(kubectl -n kube-system get cm cilium-config -o yaml | grep '^  devices:' | awk '{print $2}' || echo 'NOT SET (monitoring all)')"
echo "  hubble-ring-size: $(kubectl -n kube-system get cm cilium-config -o yaml | grep 'hubble-ring-size:' | awk '{print $2}')"
echo "  hubble-skip-unknown-cgroup-ids: $(kubectl -n kube-system get cm cilium-config -o yaml | grep 'hubble-skip-unknown-cgroup-ids:' | awk '{print $2}')"
echo ""

echo "New Hubble buffer status:"
kubectl -n kube-system exec -it ds/cilium -- cilium status | grep "Current/Max Flows"
echo ""

echo "=== Fix Applied! ==="
echo ""
echo "The buffer should now show a larger capacity (32768 instead of 4095)"
echo "and should NOT be at 100% utilization."
echo ""
echo "Wait 1-2 minutes for flows to stabilize, then run:"
echo "  cilium connectivity test --test no-policies/pod-to-service"
echo ""
echo "You can also observe flows in real-time:"
echo "  cilium hubble port-forward &"
echo "  hubble observe --follow"
