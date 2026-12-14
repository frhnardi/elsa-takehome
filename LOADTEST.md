# Part 6: Load test, scaling and observability

![Grafana during the load test](docs/grafana-loadtest.png)

*Dashboard [`quote-api`](charts/quote-api/dashboards/quote-api.json) during `60-loadtest.sh` (left edge: the HPA scaling down from the previous run, on-demand never 0).*

**Method.** All load goes through the Ingress, from k6 in the toolbox, using arrival-rate executors (overload shows up as latency, not as fewer requests).
- [`baseline.js`](loadtest/baseline.js): 2 req/s, no queueing. Result: p50 102 ms, p95 105 ms, p99 115 ms, 0 errors. The thresholds come from this.
- [`quote-api.js`](loadtest/quote-api.js) (run by `60-loadtest.sh`): 2 → 14 req/s, sized so the HPA should settle at **8 replicas** (0.1 core per request ÷ 175m per pod at the 70% target).
- [`capacity.js`](loadtest/capacity.js) (manual): steps of 20/40/…/120 req/s to find the ceiling.

**Scale-out (`60-loadtest.sh`, two runs).**
- HPA 3 → **8**, holding at 70–73% CPU.
- Placement held at every 10 s sample: 5 spot / 3 on-demand, never 0 on-demand, 0 Pending, nothing on the GPU or server node.
- k6: p95 128 / 132 ms, 0 errors out of ~4,380 requests.
- Thresholds: `med < 150 ms` (baseline 102 ms), `p(95) < 500 ms` (~5× baseline: room for HPA reaction time, fails if it does not scale), errors < 1%.

**Max sustainable throughput on this machine** (16-core WSL2 laptop, shared with other containers):

| offered req/s | served req/s | p95 (server) | replicas | app CPU |
|---:|---:|---:|---:|---:|
| 40 | 40 | 0.21 s | 10 | 4.0 cores |
| 80 | 80 | 0.30 s | 10 | 8.0 cores |
| 100 | **~95** | 0.62 s | 10 | 9.3 cores |
| 120 | ~95 | 0.63 s | 10 | 9.2 cores |

**~80 req/s sustained with p95 ≤ 0.3 s; the ceiling is ~95 req/s.** Above that the excess queues and clients time out; the pods stay up.

**Bottleneck: app CPU at the HPA ceiling.** 10 replicas × 1-core limit ≈ 10 cores, at ~0.1 core per request ≈ 95 req/s. It is not the ingress (Traefik used 0.16 core) and not the nodes (all containers together used ~9.5 of 16 cores).

The first capacity run found a worse bottleneck: **the service collapsed to 0 req/s at 80 req/s offered**.
- Health probes shared the 4 request threads, timed out behind queued requests, and liveness restarted pods that were only busy.
- Probes now use their own thread and port. Same test after the fix: 0 restarts, a flat ceiling.
- Five node-exporters reading the same host were also burning ~3 cores; they are now disabled.

**What I would scale first in production.**
1. **Pods**, then nodes (Karpenter, spot-first): the work is CPU-bound and stateless, so it scales linearly, as the table shows.
2. **Before that, right-size the CPU request.** The HPA targets 70% of a 250m request while pods burst to 1 core, so the HPA scales early but the scheduler packs pods as if each needed only 250m. A request near real use (~700m) makes bin-packing honest, and Karpenter then adds nodes before the existing ones are oversubscribed.
3. **Load shedding at the ingress** (an in-flight limit returning 429) so overload fails fast instead of queueing.

**Alert `QuoteApiLatencyHigh`: p95 of `/api/quote` > 0.5 s for 2 m** ([rule](charts/quote-api/templates/prometheusrule.yaml)).
- Every healthy run, including the scale-out ramp and the 80 req/s step, kept the 1-minute p95 at or below 0.3 s. 0.5 s is far above that, and it is a histogram bucket boundary, so there is no interpolation error.
- `for: 2m` rides out pod start-up spikes.
- Checked in the capacity test: it went *pending* at 10:24:56 once the 100 req/s step pushed p95 past 0.5 s, and *fired* two minutes later. It never triggered at 80 req/s or below.

*Notes:* Alertmanager is not installed (alerts are visible in Prometheus `/alerts`). The latency panel interpolates inside the 0.10–0.15 s bucket, so it shows p50 ≈ 125 ms where k6 measures 102 ms.
