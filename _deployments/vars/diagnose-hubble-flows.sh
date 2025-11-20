#!/bin/bash
set -e

echo "=== Hubble Service Flow Diagnostics ==="
echo ""

echo "1. Current Hubble Flow Buffer Status:"
kubectl -n kube-system exec -it ds/cilium -- cilium status | grep "Current/Max Flows"
echo ""

echo "2. Checking device configuration:"
kubectl -n kube-system get cm cilium-config -o yaml | grep "^devices:"
echo ""

echo "3. Starting Hubble port-forward..."
cilium hubble port-forward &
HUB_PID=$!
sleep 3

echo ""
echo "4. Checking what flows Hubble sees (last 20):"
hubble observe --last 20 || true
echo ""

echo "5. Checking flows in cilium-test namespace:"
hubble observe --namespace cilium-test-1 --last 50 || echo "No cilium-test-1 namespace found"
echo ""

echo "6. Testing direct observation during curl..."
echo "   Creating test curl in background..."
kubectl -n cilium-test-1 exec -it deploy/client -- curl -s http://echo-same-node:8080/ &
CURL_PID=$!

sleep 1
echo "   Checking if Hubble captured the service flow:"
hubble observe --namespace cilium-test-1 --last 10 | grep -E "echo-same-node|echo-other-node|8080" || echo "   ❌ NO SERVICE FLOWS CAPTURED"
echo ""

echo "7. Checking Cilium service list:"
kubectl -n kube-system exec -it ds/cilium -- cilium service list | grep -E "echo|10.101" || echo "No echo services found"
echo ""

echo "8. Checking BPF events config:"
kubectl -n kube-system get cm cilium-config -o yaml | grep "bpf-events"
echo ""

echo "9. Checking Hubble Relay status:"
kubectl -n kube-system logs deployment/hubble-relay --tail=20 | grep -iE "error|connected|peer" || true
echo ""

# Cleanup
kill $HUB_PID 2>/dev/null || true
wait $CURL_PID 2>/dev/null || true

echo ""
echo "=== Diagnostic Results ==="
echo ""
echo "Likely issues based on common patterns:"
echo "- If 'Current/Max Flows' shows 100%, increase flowBufferSize"
echo "- If devices shows 'eth+' only, service flows on cilium_vxlan might be missed"
echo "- If no flows captured at all, BPF events might not be properly configured"
echo "- If Hubble Relay shows TLS errors, certificates need regeneration"
echo ""
echo "=== Quick Fix Options ==="
echo ""
echo "Option 1 - Increase buffer size:"
echo "  helm upgrade cilium cilium/cilium -n kube-system --reuse-values --set hubble.flowBufferSize=32768"
echo ""
echo "Option 2 - Monitor all devices (not just eth+):"
echo "  helm upgrade cilium cilium/cilium -n kube-system --reuse-values --set devices='{}'"
echo ""
echo "Option 3 - Both fixes:"
echo "  helm upgrade cilium cilium/cilium -n kube-system --reuse-values --set hubble.flowBufferSize=32768 --set devices='{}'"
