#!/bin/bash
set -e

echo "=== Applying Hubble Flow Buffer Fix ==="
echo ""

echo "Current status:"
kubectl -n kube-system exec -it ds/cilium -- cilium status | grep "Current/Max Flows"
echo ""

echo "Checking current device configuration..."
kubectl -n kube-system get cm cilium-config -o yaml | grep "devices:" || echo "No devices line found (monitoring all interfaces)"
echo ""

read -p "Apply fix to increase buffer size to 32768? (y/n) " -n 1 -r
echo
if [[ ! $REPLY =~ ^[Yy]$ ]]; then
    echo "Aborted"
    exit 1
fi

echo ""
echo "Applying fixes..."
echo "1. Setting hubble.flowBufferSize=32768"
echo "2. Clearing device filter to monitor all interfaces"
echo ""

# Apply the fixes
helm upgrade cilium cilium/cilium \
  -n kube-system \
  --reuse-values \
  --set hubble.flowBufferSize=32768 \
  --set devices='{}'

echo ""
echo "Waiting for Cilium rollout..."
kubectl -n kube-system rollout status ds/cilium --timeout=5m

echo ""
echo "New Hubble status:"
kubectl -n kube-system exec -it ds/cilium -- cilium status | grep "Current/Max Flows"

echo ""
echo "Verifying ConfigMap:"
kubectl -n kube-system get cm cilium-config -o yaml | grep "hubble-ring-size"
kubectl -n kube-system get cm cilium-config -o yaml | grep "devices:" || echo "devices: (monitoring all)"

echo ""
echo "=== Fix Applied Successfully ==="
echo ""
echo "Now run your connectivity test:"
echo "  cilium connectivity test --test no-policies/pod-to-service --test allow-all-except-world/pod-to-service"
