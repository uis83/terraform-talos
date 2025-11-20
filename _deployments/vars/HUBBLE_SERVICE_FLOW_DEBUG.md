# Hubble Service Flow Observation Debug Guide

## Problem

Cilium connectivity tests are failing with:
```
Flow validation failed for peer: 2 failures (first: -1, last: -1, matched: 0)
```

All failures are in **pod-to-service** tests, while connections actually work fine.

**Key Observation**: Hubble buffer shows activity (Flows/s: 25.40) but isn't capturing the specific service flows that connectivity tests are looking for.

## Diagnostic Steps

### 1. Check What Flows Hubble IS Seeing

```bash
# Port-forward to Hubble Relay
cilium hubble port-forward &

# Check all flows currently being captured
hubble observe --last 100

# Filter for flows to the test namespace
hubble observe --namespace cilium-test-1 --last 100

# Look specifically for flows to service IPs
hubble observe --to-ip 10.101.195.217 --last 100  # echo-other-node service
hubble observe --to-ip 10.101.29.200 --last 100   # echo-same-node service

# Check flows from test client pods
hubble observe --from-pod cilium-test-1/client-64d966fcbd-rl89x --last 100
```

### 2. Verify BPF Event Configuration

Your ConfigMap shows these are enabled:
```yaml
bpf-events-drop-enabled: "true"
bpf-events-policy-verdict-enabled: "true"
bpf-events-trace-enabled: "true"
```

But check the actual BPF map configuration:
```bash
kubectl -n kube-system exec -it ds/cilium -- cilium bpf events list

# Check if service flows are being monitored
kubectl -n kube-system exec -it ds/cilium -- cilium service list | grep echo
```

### 3. Check Hubble Observe Hooks

The issue might be that Hubble isn't configured to observe at the service translation layer:

```bash
# Check Hubble filters
kubectl -n kube-system exec -it ds/cilium -- cilium hubble observe --help | grep -A5 "filters"

# Test with a manual curl during observation
kubectl -n cilium-test-1 exec -it deploy/client -- curl -v http://echo-other-node:8080/

# In another terminal, watch Hubble during the curl
hubble observe --follow --namespace cilium-test-1
```

### 4. Check Service Identity and Endpoints

```bash
# Verify services exist and have endpoints
kubectl -n cilium-test-1 get svc
kubectl -n cilium-test-1 get endpoints

# Check Cilium's view of services
kubectl -n kube-system exec -it ds/cilium -- cilium service list | grep cilium-test

# Check endpoint identity
kubectl -n kube-system exec -it ds/cilium -- cilium endpoint list | grep cilium-test
```

## Potential Root Causes

### Cause 1: Hubble Not Observing Service Layer

**Symptoms**: Pod-to-pod flows work, but pod-to-service flows aren't captured.

**Possible Fix**: Enable L7 proxy or ensure BPF hooks capture service translation:

```yaml
hubble:
  enabled: true

  # Ensure service flows are captured
  eventQueueSize: 16384
  flowBufferSize: 16384

  # Enable trace points for service traffic
  skipUnknownCGroupIDs: false  # Try both true and false

  metrics:
    enabled:
      - dns:query;ignoreAAAA
      - drop
      - tcp
      - flow
      - flows-to-world  # Add this
      - httpV2:exemplars=true;labelsContext=source_ip,source_namespace,source_workload,destination_ip,destination_namespace,destination_workload,traffic_direction

# Ensure L7 proxy can observe if needed
l7Proxy: true

# Ensure BPF events are fully enabled
bpf:
  events:
    drop:
      enabled: true
    trace:
      enabled: true
    policyVerdict:
      enabled: true
```

### Cause 2: Service Flow Timing Issue with Buffer Full

**Symptoms**: Buffer at 100% (4095/4095), service flows evicted before test validation.

**Fix**: Increase buffer size (already in cilium-hubble-fixed.yaml):

```yaml
hubble:
  flowBufferSize: 16384  # or even 32768
```

**Apply immediately**:
```bash
kubectl -n kube-system get cm cilium-config -o yaml > /tmp/cilium-config.yaml

# Edit the file to add/update: hubble-ring-size: "16384"
vi /tmp/cilium-config.yaml

kubectl apply -f /tmp/cilium-config.yaml
kubectl -n kube-system rollout restart ds/cilium
```

### Cause 3: Hubble Relay Not Aggregating Flows Properly

**Symptoms**: Individual Cilium agents see flows, but relay doesn't aggregate them.

**Check**:
```bash
# Check relay logs
kubectl -n kube-system logs deployment/hubble-relay --tail=100

# Check if relay is connecting to all agents
kubectl -n kube-system logs deployment/hubble-relay | grep -i "connected\|peer"

# Verify relay can reach Cilium agents
kubectl -n kube-system exec -it deployment/hubble-relay -- /bin/sh
# Inside the pod:
nc -zv hubble-peer.kube-system.svc.cluster.local 4244
```

**Fix**: Ensure Hubble peer service is working:
```bash
kubectl -n kube-system get svc hubble-peer
kubectl -n kube-system get endpoints hubble-peer
```

### Cause 4: Service Traffic on Wrong Interface/Datapath

**Your suspicion about "kubedns local on the dummy interface"** could be related.

**Check**:
```bash
# Check what devices Cilium is monitoring
kubectl -n kube-system get cm cilium-config -o yaml | grep devices

# Your config shows: devices: eth+
# This might miss service traffic if it's on cilium_host, cilium_vxlan, or lxc interfaces
```

**Potential Fix**: Monitor additional interfaces:

```yaml
# Instead of:
devices: [eth+]

# Try:
devices:
  - eth+
  - cilium_+  # Cilium internal interfaces
  - lxc+      # Container interfaces
```

Or use empty list to monitor all:
```yaml
devices: []  # Monitor all interfaces
```

### Cause 5: Hubble Filter Configuration

The connectivity test might be querying Hubble with filters that don't match how flows are being recorded.

**Test without filters**:
```bash
# During a connectivity test, observe everything
hubble observe --follow --output compact

# Or with debug output
kubectl -n kube-system exec -it ds/cilium -- cilium-dbg monitor --type trace
```

## Immediate Debug Steps

Run these commands to gather diagnostic information:

```bash
# 1. Check current flow buffer utilization
kubectl -n kube-system exec -it ds/cilium -- cilium status | grep "Current/Max Flows"

# 2. Start observing ALL Hubble flows
cilium hubble port-forward &
hubble observe --follow > /tmp/hubble-flows.log &

# 3. Run a single failing test
cilium connectivity test --test no-policies/pod-to-service

# 4. Stop observation and check what was captured
kill %2  # Stop the hubble observe background job
cat /tmp/hubble-flows.log | grep -E "cilium-test|10.101.195.217|10.101.29.200"

# 5. Check if flows exist but with different identities
cat /tmp/hubble-flows.log | grep -E "10.201.3.223|10.201.3.10|10.201.5.98"
```

## Quick Test: Bypass Service with Direct Pod IP

To confirm this is specifically a service flow observation issue:

```bash
# Get pod IP of echo server
ECHO_POD_IP=$(kubectl -n cilium-test-1 get pod -l name=echo-same-node -o jsonpath='{.items[0].status.podIP}')

# Test direct pod-to-pod (this should work and be observed)
kubectl -n cilium-test-1 exec deploy/client -- curl http://$ECHO_POD_IP:8080/

# Check if Hubble saw it
hubble observe --from-pod cilium-test-1/client --to-ip $ECHO_POD_IP --last 10
```

If this shows flows but service IPs don't, it confirms Hubble isn't capturing service translation layer.

## Recommended Next Steps

1. **First**: Apply the buffer size fix and restart Cilium
2. **Then**: Enable additional BPF event monitoring
3. **Check**: Device configuration to include all Cilium interfaces
4. **Verify**: Hubble relay logs for connectivity issues
5. **Test**: With direct pod IPs to isolate the service layer issue

## Configuration to Test

Combine all potential fixes:

```yaml
# In your Cilium values.yaml
devices: []  # Monitor all interfaces, not just eth+

hubble:
  enabled: true
  flowBufferSize: 32768  # Larger buffer
  eventQueueSize: 16384
  skipUnknownCGroupIDs: true

  relay:
    enabled: true
    replicas: 1

  ui:
    enabled: true

bpf:
  events:
    drop:
      enabled: true
    trace:
      enabled: true
    policyVerdict:
      enabled: true

# Enable L7 proxy observation
l7Proxy: true
```

Deploy and test:
```bash
helm upgrade cilium cilium/cilium \
  -n kube-system \
  -f cilium-hubble-fixed.yaml \
  --set devices='{}' \
  --set hubble.flowBufferSize=32768

kubectl -n kube-system rollout status ds/cilium
cilium connectivity test --test no-policies/pod-to-service
```
