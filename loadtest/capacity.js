// Capacity test: step the arrival rate up until the system stops keeping up.
// Not part of run-all (it deliberately overloads the cluster); run manually:
//   docker compose exec toolbox k6 run loadtest/capacity.js
// Each step: 30 s ramp + 90 s hold, long enough for the HPA to react.
// Read the result per step in Grafana / LOADTEST.md, not from one summary.
import http from 'k6/http';
import { check } from 'k6';

const BASE_URL = __ENV.BASE_URL || 'http://k3d-takehome-serverlb';
const STEPS = (__ENV.STEPS || '20,40,60,80,100,120').split(',').map(Number);

export const options = {
  scenarios: {
    steps: {
      executor: 'ramping-arrival-rate',
      startRate: 10, timeUnit: '1s',
      preAllocatedVUs: 50, maxVUs: 600,
      stages: STEPS.flatMap((r) => [
        { target: r, duration: '30s' },
        { target: r, duration: '90s' },
      ]),
    },
  },
  summaryTrendStats: ['med', 'p(95)', 'p(99)', 'max'],
};

export default function () {
  const res = http.get(`${BASE_URL}/api/quote`, { timeout: '10s' });
  check(res, { 'status is 200': (r) => r.status === 200 });
}
