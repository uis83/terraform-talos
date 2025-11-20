# Cilium Hubble Schema Default Fixes

## Problem Summary

The Cilium connectivity tests were failing with flow validation errors:
```
Flow validation failed for peer: 2 failures (first: -1, last: -1, matched: 0)
```

This was caused by mismatches between Helm chart `@default` annotations and actual deployed values.

## Schema Default Mismatches

### 1. skipUnknownCGroupIDs

**Schema Definition:**
```yaml
# @schema
# type: [null, boolean]
# @schema
# -- (bool) Skip Hubble events with unknown cgroup ids
# @default -- true
skipUnknownCGroupIDs: ~
```

**Issue:**
- **Schema default**: `true`
- **Deployed value**: `false`
- **ConfigMap showed**: `hubble-skip-unknown-cgroup-ids: "false"`

**Impact:**
When set to `false`, Hubble attempts to process all events including those with unknown cgroup IDs. This causes flow tracking to fail in the connectivity tests because Hubble cannot properly correlate flows without valid cgroup information.

**Fix:**
Set `skipUnknownCGroupIDs: true` or omit it entirely to use the default value.

### 2. networkPolicyCorrelation

**Schema Definition:**
```yaml
networkPolicyCorrelation:
  # @default -- true
  enabled: true
```

**Issue:**
- **Schema default**: `true`
- **Deployed value**: `true` ✓ (Correct)
- **ConfigMap showed**: `hubble-network-policy-correlation-enabled: "true"` ✓

**Status:** This setting is correct and matches the schema default.

### 3. redact (if configured)

**Schema Definition:**
```yaml
redact:
  # @default -- true
  enabled: false
```

**Issue:**
- **Schema default**: `true`
- **User configuration**: `false`

**Impact:**
When redaction is disabled, sensitive information like HTTP headers, DNS queries, and IP addresses are included in Hubble flows. This may be intentional for debugging but should be enabled (`true`) in production.

## Root Cause Analysis

### The Real Issue: Hubble Flow Buffer Exhaustion

The flow validation failures occurred because **the Hubble flow buffer was completely full**:

```
From cilium status --verbose:
Hubble: Ok Current/Max Flows: 4095/4095 (100.00%), Flows/s: 13.60
```

**Impact:**
1. **Buffer Full**: The default flow buffer size is only 4095 flows
2. **Flow Eviction**: When the buffer is full, old flows are immediately evicted to make room for new ones
3. **Test Timing**: Cilium connectivity tests generate flows and then try to validate them via Hubble API
4. **Validation Failure**: By the time the test queries Hubble for the flows, they've already been evicted
5. **Result**: "Flow validation failed: 2 failures (first: -1, last: -1, matched: 0)"

The `(first: -1, last: -1, matched: 0)` indicates that **zero flows were matched** - not because they weren't captured, but because they were already evicted from the buffer.

### Why skipUnknownCGroupIDs Didn't Matter

Testing showed that setting `skipUnknownCGroupIDs` to either `true` or `false` produced the same errors. This confirms it was not a cgroup ID filtering issue, but rather a buffer capacity problem.

From the logs:
```
Nov 20 15:35:29.734: 127.0.0.1:8091 (world) <> 10.10.13.11 (host) pre-xlate-rev TRACED (TCP)
```

These events were being TRACED successfully - they just weren't being retained long enough for test validation.

## Solution Applied

### Primary Fix: Increase Hubble Flow Buffer Size

The key change is increasing the flow buffer from the default 4095 to a much larger value:

```yaml
hubble:
  enabled: true

  # CRITICAL FIX: Increase flow buffer size
  # Default: 4095 (too small, buffer fills immediately)
  # Recommended: 16384 for small clusters, 32768+ for large clusters
  flowBufferSize: 16384

  # This is not the issue, but set to default for completeness
  skipUnknownCGroupIDs: true

  metrics:
    enableOpenMetrics: false
    enabled:
      - dns:query;ignoreAAAA
      - drop
      - tcp
      - flow
      - icmp
      - http

  relay:
    enabled: true
    prometheus:
      enabled: true

  ui:
    enabled: true
    ingress:
      enabled: true
```

### Flow Buffer Size Recommendations

- **Small clusters (3-6 nodes)**: 16384
- **Medium clusters (6-20 nodes)**: 32768
- **Large clusters (20+ nodes)**: 65536 or higher
- **Very busy clusters**: Consider 131072

The buffer size should be balanced against memory usage:
- Each flow entry uses approximately 512 bytes
- 16384 flows ≈ 8 MB memory
- 32768 flows ≈ 16 MB memory
- 65536 flows ≈ 32 MB memory

## Testing the Fix

After applying the corrected configuration:

1. **Deploy the updated configuration**:
   ```bash
   helm upgrade cilium cilium/cilium \
     -n kube-system \
     -f cilium-hubble-fixed.yaml
   ```

2. **Wait for rollout**:
   ```bash
   kubectl -n kube-system rollout status ds/cilium
   kubectl -n kube-system rollout status deployment/hubble-relay
   ```

3. **Verify the flow buffer size increase**:
   ```bash
   kubectl -n kube-system exec -it ds/cilium -- cilium status --verbose | grep -A2 "Hubble:"
   ```

   Before fix:
   ```
   Hubble: Ok Current/Max Flows: 4095/4095 (100.00%), Flows/s: 13.60
   ```

   After fix (should show larger capacity and not 100% full):
   ```
   Hubble: Ok Current/Max Flows: 2345/16384 (14.32%), Flows/s: 13.60
   ```

4. **Check ConfigMap for hubble-ring-size**:
   ```bash
   kubectl -n kube-system get cm cilium-config -o yaml | grep hubble-ring-size
   ```

   Should show: `hubble-ring-size: "16384"` (or your configured value)

5. **Run connectivity tests**:
   ```bash
   cilium connectivity test --test no-policies/pod-to-service --test allow-all-except-world/pod-to-service
   ```

   Expected: All flow validation tests should now pass ✓

6. **Monitor flow buffer utilization**:
   ```bash
   watch -n 5 'kubectl -n kube-system exec -it ds/cilium -- cilium status | grep "Current/Max Flows"'
   ```

   The percentage should stay well below 100% during normal operations.

## Additional Recommendations

### 1. Enable Event Tracing Selectively

If you need detailed flow information, configure these BPF event settings:
```yaml
bpf:
  events:
    drop:
      enabled: true
    trace:
      enabled: true
    policyVerdict:
      enabled: true
```

### 2. Hubble Flow Export (Optional)

For integration with observability platforms (Tempo, Jaeger):
```yaml
hubble:
  export:
    fileMaxSizeMb: 10
    fileMaxBackups: 5
    dynamic:
      enabled: true
      config:
        configMapName: cilium-flowlog-config
        content:
          - name: all
            fieldMask: []
            includeFilters: []
            excludeFilters: []
```

### 3. Relay TLS Configuration

Ensure Hubble Relay has proper TLS configuration:
```yaml
hubble:
  tls:
    auto:
      enabled: true
      method: helm
      certValidityDuration: 1095  # 3 years
    enabled: true
```

## References

- [Cilium Hubble Documentation](https://docs.cilium.io/en/stable/gettingstarted/hubble/)
- [Helm Values Schema](https://github.com/cilium/cilium/blob/main/install/kubernetes/cilium/values.yaml)
- [Connectivity Testing](https://docs.cilium.io/en/stable/contributing/testing/ci/#connectivity-tests)

## Verification Commands

```bash
# Check Hubble status and flow buffer utilization
kubectl -n kube-system exec -it ds/cilium -- cilium status --verbose | grep -A5 "Hubble:"

# Observe flows in real-time
cilium hubble port-forward &
hubble observe --follow

# Check flow buffer metrics
hubble observe --print-raw-filters | grep flows

# Verify flows are being captured for pod-to-service
hubble observe --protocol tcp --port 8080 --follow

# Check flow buffer ring size in ConfigMap
kubectl -n kube-system get cm cilium-config -o yaml | grep "hubble-ring-size"

# Monitor flow buffer percentage over time
watch -n 2 'kubectl -n kube-system exec -it ds/cilium -- cilium status | grep "Current/Max Flows"'

# Run specific failing tests
cilium connectivity test \
  --test no-policies/pod-to-service \
  --test allow-all-except-world/pod-to-service

# Verify network policy correlation is working
hubble observe --verdict DROPPED --follow
```

## Quick Fix Application

If you want to apply just the flow buffer fix to your current deployment:

```bash
# Option 1: Via Helm (recommended)
helm upgrade cilium cilium/cilium \
  -n kube-system \
  --reuse-values \
  --set hubble.flowBufferSize=16384

# Option 2: Via kubectl patch ConfigMap
kubectl -n kube-system get cm cilium-config -o yaml | \
  sed 's/hubble-ring-size:.*/hubble-ring-size: "16384"/' | \
  kubectl apply -f -

# Then restart Cilium pods to pick up the change
kubectl -n kube-system rollout restart ds/cilium
```
