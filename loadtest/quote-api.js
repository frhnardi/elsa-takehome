// Scale-out test for quote-api, through the Ingress. Run by scripts/60-loadtest.sh.
//
// Open model (arrival rate): k6 keeps sending at the target rate even when the
// service slows down, the way real users do, so queueing shows up as latency
// instead of being hidden by fewer requests.
//
// Profile: 2 -> 14 req/s over 3 min, hold 3 min, ramp down. Each request
// costs ~0.1 core, so 14 req/s is ~1.4 cores. The HPA targets 70% of the
// 250m CPU request (~175m per pod), so it should settle around 8 replicas:
// well beyond the minimum of 3, and below maxReplicas (10), so the test shows
// proportional scaling rather than hitting the ceiling.
//
// Thresholds come from the baseline run (loadtest/baseline.js, 2 req/s, no
// queueing): p50 102 ms, p95 105 ms, p99 115 ms, 0 errors. See LOADTEST.md.
import http from 'k6/http';
import { check } from 'k6';

const BASE_URL = __ENV.BASE_URL || 'http://k3d-takehome-serverlb';
const PEAK = Number(__ENV.PEAK_RPS || 14);

export const options = {
  scenarios: {
    ramp: {
      executor: 'ramping-arrival-rate',
      startRate: 2, timeUnit: '1s',
      preAllocatedVUs: 20, maxVUs: 200,
      stages: [
        { target: PEAK, duration: '3m' },   // slow enough for the HPA to follow
        { target: PEAK, duration: '3m' },   // steady state at peak
        { target: 0,    duration: '1m' },
      ],
    },
  },
  thresholds: {
    // Baseline had 0 errors; allow a little for pods joining/leaving.
    http_req_failed: ['rate<0.01'],
    // Most requests must stay close to the 102 ms baseline: if the median
    // drifts, capacity was short for the whole run, not just a transient.
    'http_req_duration{expected_response:true}': [
      'med<150',
      // ~5x the 105 ms baseline p95: room for queueing while the HPA reacts
      // (metrics window + scheduling + startup, ~30-45 s), but fails if it
      // does not scale out at all.
      'p(95)<500',
    ],
  },
  summaryTrendStats: ['avg', 'min', 'med', 'p(90)', 'p(95)', 'p(99)', 'max'],
};

export default function () {
  const res = http.get(`${BASE_URL}/api/quote`);
  check(res, { 'status is 200': (r) => r.status === 200 });
}
