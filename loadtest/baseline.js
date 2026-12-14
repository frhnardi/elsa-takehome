// Baseline: low, fixed arrival rate through the Ingress, far below one pod's
// capacity (~9.5 req/s per core), so latency = service time, no queueing.
// The thresholds in quote-api.js are derived from this run (LOADTEST.md).
import http from 'k6/http';
import { check } from 'k6';

const BASE_URL = __ENV.BASE_URL || 'http://k3d-takehome-serverlb';

export const options = {
  scenarios: {
    baseline: {
      executor: 'constant-arrival-rate',
      rate: 2, timeUnit: '1s', duration: '60s',
      preAllocatedVUs: 4, maxVUs: 10,
    },
  },
  summaryTrendStats: ['avg', 'min', 'med', 'p(90)', 'p(95)', 'p(99)', 'max'],
};

export default function () {
  const res = http.get(`${BASE_URL}/api/quote`);
  check(res, { 'status is 200': (r) => r.status === 200 });
}
