# Part 6: Observability and load test

`./scripts/60-loadtest.sh` installs the monitoring stack, waits until Prometheus scrapes the app, runs the k6 test through the Ingress, samples the HPA and pod placement every 10 s, and fails unless all checks hold.

| What | Where |
|---|---|
| Grafana dashboard (anonymous, read-only) | http://grafana.localtest.me:8088/d/quote-api |
| Prometheus (alerts at `/alerts`) | http://prometheus.localtest.me:8088 |
| k6 scripts | [`loadtest/baseline.js`](loadtest/baseline.js), [`loadtest/quote-api.js`](loadtest/quote-api.js) |
| ServiceMonitor, alert rule, dashboard | [`charts/quote-api/templates/`](charts/quote-api/templates/), [`dashboards/quote-api.json`](charts/quote-api/dashboards/quote-api.json) |
| Stack values | [`platform/kube-prometheus-stack-values.yaml`](platform/kube-prometheus-stack-values.yaml) |

![Grafana during the load test](docs/grafana-loadtest.png)

*Second run, 2026-12-14 07:37–07:45 UTC (dashboard opened on that time range). Left edge of "Replicas": the HPA scaling down from the first run, 8 → 3, with on-demand going 3 → 1 and never 0.*

## Setup

- **kube-prometheus-stack 96.2.1**, trimmed for a laptop:
  - No Alertmanager: there is nowhere to send notifications locally. Alerts are still evaluated and visible in Prometheus.
  - No k3s control-plane targets: k3s runs them in one process and does not expose them, so they would only show as down.
  - No bundled rule set.
- **The app chart ships its own monitoring objects**: ServiceMonitor, PrometheusRule, and the dashboard as a ConfigMap picked up by the Grafana sidecar. They are rendered only when the Prometheus Operator CRDs exist (`.Capabilities.APIVersions.Has`), so Part 2 deploys without the monitoring stack. Once the CRDs appear, the script hard-refreshes the ArgoCD app so ArgoCD re-renders the chart and the objects show up.
- **The app exports** `quote_api_requests_total{route,status}` and `quote_api_request_duration_seconds{route}`. The histogram buckets are 50 ms to 5 s, with `0.5` as an exact boundary (see the alert below).
- **kube-state-metrics exports the node label `acme.io/capacity`**, so the dashboard can count replicas per pool (spot / on-demand).

## Baseline first

The thresholds should come from measurements, not guesses. [`baseline.js`](loadtest/baseline.js) sends 2 req/s through the Ingress for 60 s, far below what even one pod can serve, so latency equals service time.

| | avg | med | p90 | p95 | p99 | max | errors |
|---|---|---|---|---|---|---|---|
| Baseline, 2 req/s, 121 requests | 103 ms | 102 ms | 103 ms | 105 ms | 115 ms | 167 ms | 0 |

Earlier, a single container capped at 1 CPU served ~9.5 req/s at ~102 ms of CPU per request. The request handler burns 100 ms of **CPU time** (not wall time), so CPU per request stays constant and a CPU-based HPA is a fair fit.

## Test design

[`quote-api.js`](loadtest/quote-api.js) uses an **arrival-rate** executor: k6 keeps sending at the target rate even when the service slows down, so overload shows up as latency instead of hiding as fewer requests.

The peak was chosen from the HPA settings, so the expected result is known in advance:

- One request costs ~0.1 core.
- The HPA targets 70% of the 250m CPU request, so ~175m per pod.
- At **14 req/s** that is 1.4 cores / 0.175 = **8 replicas**: well above the minimum of 3, and below `maxReplicas: 10`. A run that ends at the ceiling cannot tell "scaled enough" from "ran out of room".

Profile: ramp 2 → 14 req/s over 3 min, hold 3 min, ramp down over 1 min.

Thresholds:

| Threshold | Why |
|---|---|
| `http_req_failed < 1%` | Baseline had 0 errors; allow a little for pods joining or leaving. |
| `med < 150 ms` | Baseline median is 102 ms. If the median drifts, capacity was short for most of the run, not just a transient. |
| `p(95) < 500 ms` | ~5× the baseline p95: room for queueing while the HPA reacts, but fails if it does not scale. |

## Result

```
http_req_duration{expected_response:true}
  ✓ 'med<150'   med=102.71ms
  ✓ 'p(95)<500' p(95)=128.33ms
http_req_failed
  ✓ 'rate<0.01' rate=0.00%
http_req_duration: avg=105.44ms min=101.68ms med=102.71ms p(90)=109.81ms p(95)=128.33ms p(99)=135.14ms max=439.12ms
http_req_failed  : 0.00%  0 out of 4380
```

HPA and placement, sampled by the script (`spot` / `on-demand` = running pods per pool, `other` = pods outside the two app pools):

| t (s) | CPU vs request | desired | current | spot | on-demand | other | pending |
|---:|---:|---:|---:|---:|---:|---:|---:|
| 0 | 0% | 3 | 3 | 2 | 1 | 0 | 0 |
| 81 | 73% | 3 | 3 | 2 | 1 | 0 | 0 |
| 91 | 86% | 4 | 3 | 3 | 1 | 0 | 0 |
| 152 | 100% | 6 | 4 | 4 | 2 | 0 | 0 |
| 183 | 102% | 8 | 6 | 5 | 3 | 0 | 0 |
| 203 | 85% | 8 | 8 | 5 | 3 | 0 | 0 |
| 274–386 | 70–73% | 8 | 8 | 5 | 3 | 0 | 0 |
| 426 | 32% | 8 | 8 | 5 | 3 | 0 | 0 |

What this shows:

- **The HPA scaled 3 → 8 and settled at the target utilization** (70–73% for the whole 3-minute hold), exactly the replica count predicted from the settings.
- **Placement held during scale-out.**
  - Every new pod landed on spot or on-demand, none on the GPU node or the k3d server.
  - On-demand never dropped below 1; it rose from 1 to 3.
  - Spot took most of the pods (5 of 8): the preferred affinity works, and `maxSkew: 2` keeps the spread at 5/3.
  - No pod was Pending at any sample.
- **Latency stayed close to baseline.** The client-side p95 was 128 ms. Prometheus' 1-minute p95 peaked at 147 ms; with buckets at 0.1 / 0.15 that means "between 100 and 150 ms". The single slowest request (439 ms) fell in the first ramp, before new pods were ready.

Latency hardly rose because the HPA reacts to **utilization of the request (250m)**, while each pod may burst to its **limit (1 core)**. The three starting pods could have served ~28 req/s at their limits. The HPA added pods long before they saturated. That gap is the safety margin while new pods start (~10–20 s here): the price is paying for requests the pods do not always use.

Scale-down after the test (not shown above): the HPA waits for its 120 s stabilization window, then returns to 3. The descheduler restores at least one on-demand pod if the ReplicaSet removed the wrong ones; see Part 2.

## Alert: `QuoteApiLatencyHigh`

```promql
histogram_quantile(0.95,
  sum by (le) (rate(quote_api_request_duration_seconds_bucket{namespace="quote-api", route="/api/quote"}[1m]))
) > 0.5          for: 2m
```

**Why p95 latency and not CPU or error rate:** the work itself is a fixed ~100 ms, so any latency above that is queueing. Queueing is what users feel, and it covers every way scale-out can fail: the HPA at `maxReplicas`, new pods Pending for lack of node capacity, or the metrics pipeline broken. High CPU on its own is the HPA doing its job.

**Why 500 ms:**
- The healthy run, including the scale-out ramp, never had a 1-minute p95 above 150 ms (baseline: 105 ms). 500 ms is more than 3× the worst healthy value, so normal scale-out does not trigger it.
- At 5× the service time, a typical request is waiting behind several others: real saturation, not noise.
- `0.5` is a histogram bucket boundary, so the comparison is not distorted by interpolating inside a wide bucket.

**Why `for: 2m`:** the 439 ms outlier and the first ramp show short spikes are expected while pods start. Two minutes is longer than one HPA scale-up step plus pod start, so it fires only when scale-out did not fix it. During this run it stayed `inactive`, as it should.

The rule was checked with `promtool check rules`; the dashboard's "Latency" panel shows the same query.

## Dashboard

Four panels: request rate by status, latency p50/p95/p99, replicas per capacity pool against the HPA's desired count, and CPU per pod against its request and limit. Dashboard uid: `quote-api`.

## Notes and trade-offs

- **Grafana start-up.** Grafana 12+ downloads "preinstalled" plugins from grafana.com at start-up and serves nothing until that finishes. On this connection it was not Ready after 10 minutes, so plugin preinstall is disabled. My first memory limit (256Mi) was a guess: Grafana 13 was OOMKilled during start-up. It is now 512Mi, after measuring ~240Mi at steady state.
- **Histogram resolution.** Every request takes 100–150 ms, so all of them fall into one bucket (0.10–0.15 s). `histogram_quantile` interpolates linearly inside a bucket: on the dashboard p50 shows ~125 ms and p95 ~147 ms, while k6 measured 102 ms and 128–132 ms. The dashboard is right about *which bucket* and wrong about where inside it. That is fine for the alert (0.5 s is a boundary far from here). Finer buckets around 100 ms would sharpen the panel, at the cost of more series per pod.
- **The load generator runs on the same host as the cluster** (k6 in the toolbox). On a 16-core host at 14 req/s this does not matter, but it caps how far this setup can be pushed.
- **Reproducible.** Two runs on 2026-12-14 gave the same outcome: 3 → 8 replicas, p95 128 ms / 132 ms, 0 errors out of 4380 / 4379, on-demand never below 1. Raw results (`loadtest/results/`) are rewritten by each run and not committed; the tables above are from the first run.
