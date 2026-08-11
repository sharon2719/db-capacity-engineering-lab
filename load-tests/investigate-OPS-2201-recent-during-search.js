// Ad-hoc investigation script (not part of the official suite).
// Runs the OPS-2201 search storm and the "recent patients" panel concurrently
// to test the reporter's claim that recent-patients "is always fast, even
// when search is dying."
import http from 'k6/http';
import { check } from 'k6';
import { Trend } from 'k6/metrics';

const BASE_URL = __ENV.BASE_URL || 'http://localhost:3000';
const searchDuration = new Trend('search_duration');
const recentDuration = new Trend('recent_duration');

export const options = {
  scenarios: {
    shift_change_search: {
      executor: 'constant-vus',
      vus: 200,
      duration: '30s',
      exec: 'search',
    },
    recent_patients_panel: {
      executor: 'constant-vus',
      vus: 5,
      duration: '30s',
      exec: 'recent',
    },
  },
};

export function search() {
  const res = http.get(`${BASE_URL}/api/patients/search?lastName=Smith`, { tags: { name: 'search' } });
  searchDuration.add(res.timings.duration);
  check(res, { 'search status is 200': (r) => r.status === 200 });
}

export function recent() {
  const res = http.get(`${BASE_URL}/api/patients/recent`, { tags: { name: 'recent' } });
  recentDuration.add(res.timings.duration);
  check(res, { 'recent status is 200': (r) => r.status === 200 });
}
