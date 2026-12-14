# Part 3: Troubleshooting log

`troubleshoot/broken-app.yaml` was applied unchanged, then fixed one layer at a time until `troubleshoot/verify.sh` printed `PASS`. The result is [`troubleshoot/fixed-app.yaml`](troubleshoot/fixed-app.yaml), applied by `scripts/30-troubleshoot.sh`.

Nine problems, in the order they surfaced. Several were hidden behind the previous one: a pod that cannot be scheduled never gets far enough to show a bad image tag, and a Service with no endpoints never gets far enough to show a wrong `targetPort`. So the approach was: fix the first blocker, re-apply, look again.

All commands ran in the toolbox (`docker compose exec toolbox bash`).

## Starting point

```console
$ kubectl apply -f troubleshoot/broken-app.yaml
$ sh troubleshoot/verify.sh
[3/7] Deployment 'web' must be fully rolled out...
FAIL: deployment/web is not ready

$ kubectl -n troubleshoot get pods -o wide
ai-inference-77cfc6f99b-csnkd   0/1   Pending   <none>
web-5c8d87f7d8-frp8f            0/1   Pending   <none>
web-5c8d87f7d8-jbmwf            0/1   Pending   <none>

$ kubectl -n troubleshoot get endpoints web-svc
web-svc   <none>
```

Everything is `Pending` and the Service has no endpoints.

---

## 1. `web`: memory request no node can satisfy

**Symptom.** Both `web` pods `Pending`, no node assigned.

**Diagnosis.**
```console
$ kubectl -n troubleshoot get events --field-selector reason=FailedScheduling
web-5c8d87f7d8-frp8f   0/5 nodes are available: 1 node(s) had untolerated taint(s), 4 Insufficient memory.

$ kubectl get nodes -o custom-columns=NODE:.metadata.name,ALLOCATABLE_MEM:.status.allocatable.memory
k3d-takehome-agent-0    14315868Ki          # ~13.6 GiB, same on every node

$ kubectl -n troubleshoot get deploy web -o jsonpath='{.spec.template.spec.containers[0].resources}'
{"limits":{"cpu":"500m","memory":"16Gi"},"requests":{"cpu":"100m","memory":"16Gi"}}
```

**Root cause.** `requests.memory: 16Gi`. The scheduler only places a pod where the request fits in allocatable memory, and no node has 16 GiB. (The fifth node is the GPU node, rejected by its taint, which is correct.)

**Fix.** `requests: 32Mi`, `limits: 128Mi`. Checked afterwards with `kubectl -n troubleshoot top pods`: nginx serving one static page uses 14–16 MiB.

## 2. `web`: volume references a ConfigMap that does not exist

**Symptom.** After fix 1 the new pod is scheduled but stays in `ContainerCreating`.

**Diagnosis.**
```console
$ kubectl -n troubleshoot describe pod web-5dc8678cf6-k6vvq
  Warning  FailedMount  kubelet  MountVolume.SetUp failed for volume "html" : configmap "web-conf" not found

$ kubectl -n troubleshoot get configmap
web-config   1
```

**Root cause.** The pod's volume points at `web-conf`; the ConfigMap is called `web-config`. Kubelet cannot mount the volume, so the container never starts.

**Fix.** The volume now references `web-config`. The ConfigMap itself is unchanged.

## 3. `web`: image tag that does not exist

**Symptom.** Next pod: `ErrImagePull`, then `ImagePullBackOff`.

**Diagnosis.**
```console
$ kubectl -n troubleshoot describe pod web-5854d8b696-dsttt
  Failed  kubelet  Failed to pull image "nginx:1.25.99": rpc error: code = NotFound
```
Checked what does exist before choosing a replacement:
```console
$ docker manifest inspect nginx:1.25.5   # exists: last 1.25 release
$ docker image inspect nginx:stable      # NGINX_VERSION=1.30.9
```

**Root cause.** `nginx:1.25.99` was never published; the 1.25 line ended at 1.25.5.

**Fix.** `nginx:1.30.9`, the current stable branch (even minor version), pinned to an exact version rather than the moving `stable` tag. `1.25.5` would be the smallest change, but that line is end-of-life.

## 4. `web`: probes on the wrong port

**Symptom.** The container starts, is never Ready, and restarts every ~30 s.

**Diagnosis.**
```console
$ kubectl -n troubleshoot describe pod web-7d86c75cdc-vxklt
  Warning  Unhealthy  Liveness probe failed: Get "http://10.42.1.42:8080/": connect: connection refused
  Normal   Killing    Container nginx failed liveness probe, will be restarted

$ kubectl -n troubleshoot exec web-7d86c75cdc-vxklt -- grep -n listen /etc/nginx/conf.d/default.conf
2:    listen       80;
```

**Root cause.** nginx listens on 80 (`containerPort: 80` agrees). Both probes check 8080. The failing readiness probe keeps the pod out of the Service, and the failing liveness probe makes kubelet kill it in a loop.

**Fix.** The container port is named `http`, and both probes use `port: http`. One source of truth: the next port change cannot leave the probes behind.

After fixes 1–4: `web` 2/2 Running. Kubelet probes work even under the default-deny policy; NetworkPolicy does not apply to kubelet health checks on this setup.

## 5 + 6. `ai-inference`: wrong label key and no toleration

**Symptom.** `Pending` from the start.

**Diagnosis.**
```console
$ kubectl -n troubleshoot get events --field-selector reason=FailedScheduling
ai-inference-…   0/5 nodes are available: 1 node(s) had untolerated taint(s), 4 node(s) didn't match Pod's node affinity/selector.

$ kubectl -n troubleshoot get deploy ai-inference \
    -o jsonpath='{.spec.template.spec.nodeSelector} {.spec.template.spec.tolerations}'
{"node-type":"gpu"}

$ kubectl get nodes --show-labels | tr ',' '\n' | grep -i gpu
acme.io/node-type=gpu

$ kubectl get nodes -l acme.io/node-type=gpu -o jsonpath='{.items[0].spec.taints}'
[{"effect":"NoSchedule","key":"nvidia.com/gpu","value":"true"}]
```

The one event line names two separate problems:

- **5. Wrong label key.** The selector asks for `node-type=gpu`; the node is labeled `acme.io/node-type=gpu`. No node matches, hence "4 didn't match" (the 5th is excluded by its taint).
- **6. Missing toleration.** The GPU node has `nvidia.com/gpu=true:NoSchedule`, and the pod tolerates nothing.

**Why both fixes are needed.** A toleration only *permits* a pod onto a tainted node; it does not *attract* it there. Fixing only the selector: the pod is still rejected by the taint. Adding only the toleration: the pod could land on any untainted node, which fails `verify.sh` step 5.

**Fix.** `nodeSelector: {acme.io/node-type: gpu}` plus a toleration for `nvidia.com/gpu`, `operator: Exists`, `effect: NoSchedule`. `Exists` keeps working if the taint's value changes. Result: Running on `k3d-takehome-agent-3`, the GPU node, logging `inference engine warm`. Labels and taints untouched.

## 7. `web-svc`: selector matches no pod

**Symptom.** `verify.sh` now fails at step 6/7: `Service 'web-svc' has no endpoints`.

**Diagnosis.**
```console
$ kubectl -n troubleshoot get svc web-svc -o jsonpath='{.spec.selector}'
{"app":"webapp"}
$ kubectl -n troubleshoot get pods -l app=web --show-labels
web-9df6b9c45-kvnxl   app=web,pod-template-hash=9df6b9c45
$ kubectl -n troubleshoot get endpointslices -l kubernetes.io/service-name=web-svc -o jsonpath='{.items[0].endpoints}'
null
```

**Root cause.** The Service selects `app=webapp`; the pods are `app=web`.

**Fix.** `selector: {app: web}`.

## 8. `web-svc`: targetPort points at nothing

**Symptom.** After fix 7, endpoints exist and step 6/7 passes. The traffic would still fail, hidden behind the NetworkPolicy that blocks the smoke test anyway. I checked it separately so the two causes would not mix.

**Diagnosis.** `kubectl port-forward svc/...` uses the Service's `targetPort` but enters the pod through kubelet, so it is not subject to NetworkPolicy. That isolates the port question:
```console
$ kubectl -n troubleshoot get endpointslices -l kubernetes.io/service-name=web-svc -o jsonpath='{.items[0].ports[0].port}'
8080
$ kubectl -n troubleshoot port-forward svc/web-svc 18080:80 & curl localhost:18080/
error forwarding port 8080 to pod …: connection refused
```

**Root cause.** `targetPort: 8080`, but nginx listens on 80.

**Fix.** `targetPort: http`, the named container port from fix 4. Port-forward then returns `TROUBLESHOOT-OK`.

## 9. NetworkPolicy: default-deny with nothing allowed

**Symptom.** `verify.sh` step 7/7: `smoke test failed (check NetworkPolicy/DNS/Service path)`, and the job logs show `curl: (7) Failed to connect to web-svc.troubleshoot.svc.cluster.local port 80 after 0 ms`.

**Diagnosis.** `default-deny` selects every pod (`podSelector: {}`) for both Ingress and Egress, so the smoke client can neither resolve names nor reach `web`. I tested from a debug pod carrying the smoke job's label:

```console
$ kubectl -n troubleshoot run np-debug --image=curlimages/curl:8.7.1 --labels=app=smoke-client --command -- sleep 600
$ kubectl -n troubleshoot exec np-debug -- curl -sS --max-time 4 http://<web pod IP>/       # exit 7: blocked
$ kubectl -n troubleshoot exec np-debug -- nslookup kubernetes.default 10.43.0.10           # Connection refused
$ kubectl -n troubleshoot exec np-debug -- nslookup kubernetes.default <CoreDNS pod IP>      # timed out
```

**A wrong assumption I had to correct.** The error code was `(7) Failed to connect`, not `(6) Could not resolve host`, so DNS looked like it worked, and my first `nslookup` from the debug pod did succeed. Re-running the same query a minute later failed. A fresh pod showed why:

```console
$ kubectl -n troubleshoot run np-race --labels=app=smoke-client … -- sh -c 'nslookup web-svc…; sleep 5; nslookup web-svc…'
Address: 10.43.16.35                                   # at pod start: resolves
nslookup: write to '10.43.0.10': Connection refused    # 5 s later: blocked
```

k3s's NetworkPolicy controller (kube-router) needs a moment to program rules for a new pod, so its very first packets go through. The smoke job's curl resolved the name in that window and cached it; the connection attempt came after the rules were in place. DNS **is** blocked by `default-deny`, and a fix that relied on that race would break on any other CNI, or on a slower start.

**Root cause.** Default-deny with no allow rules.

**Fix.** `default-deny` stays. Three allow rules, each the narrowest that works:

| Policy | Pods selected | Allows | Port |
|---|---|---|---|
| `smoke-client-allow-dns` | `app=smoke-client` | egress to `k8s-app=kube-dns` in `kube-system` | 53 UDP + TCP |
| `smoke-client-allow-egress-to-web` | `app=smoke-client` | egress to `app=web` | 80 TCP |
| `web-allow-ingress-from-smoke-client` | `app=web` | ingress from `app=smoke-client` | 80 TCP |

Not granted, on purpose: DNS for `web` and `ai-inference` (they never look anything up), any egress for `web`, any network access for `ai-inference`, anything to or from outside the namespace except DNS. Ports are the pod ports (80), because policies are evaluated after the Service has translated 80 → `targetPort`.

**Checked from the other side.** Negative tests, each from a fresh pod that waits 8 s to get past the start-up window:

| Test | Result |
|---|---|
| `smoke-client` → `web-svc` by name | `TROUBLESHOOT-OK` |
| any other pod → `web-svc` | blocked |
| any other pod → DNS | blocked |
| `smoke-client` → internet (1.1.1.1:443) | blocked |

## Result

```console
$ ./scripts/30-troubleshoot.sh
[1/7] default-deny NetworkPolicy must still exist ...
...
[7/7] In-cluster smoke test through the Service...
PASS
```

Tested three ways: on top of `broken-app.yaml`, re-run on an already fixed namespace, and in a fresh namespace. PASS each time.

## Notes on the provided files

- `verify.sh` uses `kubectl get endpoints`, deprecated since Kubernetes 1.33 (a warning, not an error). The script hides only that warning line and leaves `verify.sh` unchanged.
- `prepare.sh` labels the first four non-control-plane nodes in API order and leaves the k3d server node unlabeled but schedulable. That matters for Part 2: workloads without a required node affinity can land on it. The Part 2 chart requires `acme.io/capacity In (spot, on-demand)`.
