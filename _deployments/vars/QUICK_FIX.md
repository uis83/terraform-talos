# Quick Fix for Hubble Flow Validation Failures

## Problem Confirmed
```
Current/Max Flows: 4095/4095 (100.00%)
Flow validation failed: 2 failures (first: -1, last: -1, matched: 0)
```

Buffer is full → flows evicted before tests can validate them.

## One-Command Fix

```bash
cd _deployments/vars && ./apply-hubble-fix.sh
```

This will:
1. Increase buffer from 4095 → 32768
2. Clear device filter (monitor all interfaces, not just eth+)
3. Restart Cilium
4. Verify the fix

## Manual Fix (if script fails)

```bash
helm upgrade cilium cilium/cilium \
  -n kube-system \
  --reuse-values \
  --set hubble.flowBufferSize=32768 \
  --set devices='{}'

kubectl -n kube-system rollout status ds/cilium
```

## Verify Fix

```bash
# Should show larger buffer, not 100%
kubectl -n kube-system exec -it ds/cilium -- cilium status | grep "Current/Max Flows"

# Run tests
cilium connectivity test \
  --test no-policies/pod-to-service \
  --test allow-all-except-world/pod-to-service
```

## Expected After Fix

Before:
```
Current/Max Flows: 4095/4095 (100.00%)
```

After:
```
Current/Max Flows: 2543/32768 (7.75%)
```

Tests should pass ✓
