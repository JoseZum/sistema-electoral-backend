/**
 * Barrido de TODOS los endpoints de lectura (k6): que ruta se satura primero y a cuanto.
 *
 * vote-load.js y capacity.js solo ejercitan POST /voting/cast. Aqui cada GET corre aislado, uno
 * tras otro, con VUs fijos: el req/s que sale es el techo de esa ruta con esa concurrencia.
 *
 * Requisitos: node loadtest/seed.mjs y el backend con RATE_LIMIT_ENABLED=false (las rutas de
 * admin usan UNA sesion; con el limitador puesto se mediria el limitador).
 *
 * Ejecutar:  k6 run loadtest/endpoints.js   [-e VUS=50] [-e SECS=4]
 */

import http from 'k6/http';
import { SharedArray } from 'k6/data';
import exec from 'k6/execution';

const voters = new SharedArray('voters', () => JSON.parse(open('./voters.json')));
const meta = JSON.parse(open('./meta.json'));
const VUS = Number(__ENV.VUS || 50);
const SECS = Number(__ENV.SECS || 4);
const e = meta.electionId;

// [nombre, ruta, sesion]
const ROUTES = [
  ['health', '/api/health', null],
  ['health_db', '/api/health/db', null],
  ['voter_elections', '/api/voting/elections', 'voter'],
  ['voter_election_detail', `/api/voting/elections/${e}`, 'voter'],
  ['voter_applications', '/api/mis-postulaciones', 'voter'],
  ['admin_dashboard', '/api/dashboard/stats', 'admin'],
  ['admin_elections', '/api/elections', 'admin'],
  ['admin_election', `/api/elections/${e}`, 'admin'],
  ['admin_monitoring', `/api/elections/${e}/monitoring`, 'admin'],
  ['admin_voters_by_sede', `/api/elections/${e}/voters-by-sede`, 'admin'],
  ['admin_students', '/api/users/students', 'admin'],
  ['admin_admins', '/api/users/admins', 'admin'],
  ['admin_tags', '/api/tags', 'admin'],
  ['admin_forms', '/api/postulaciones/formularios', 'admin'],
  ['admin_scrutiny', `/api/scrutiny/${e}`, 'admin'],
  ['admin_audit', '/api/audit', 'admin'],
];

const scenarios = {};
const thresholds = {};
ROUTES.forEach(([name], i) => {
  scenarios[name] = {
    executor: 'constant-vus',
    vus: VUS,
    duration: `${SECS}s`,
    startTime: `${i * (SECS + 1)}s`,
    gracefulStop: '1s',
    env: { ROUTE: String(i) },
  };
  // k6 solo expone submetricas por escenario si tienen un umbral asociado.
  thresholds[`http_req_duration{scenario:${name}}`] = ['max>=0'];
  thresholds[`http_reqs{scenario:${name}}`] = ['count>=0'];
  thresholds[`http_req_failed{scenario:${name}}`] = ['rate<0.01'];
});

export const options = { scenarios, thresholds, summaryTrendStats: ['med', 'p(95)', 'p(99)', 'max'] };

export default function () {
  const [, path, who] = ROUTES[Number(__ENV.ROUTE)];
  const token =
    who === 'admin' ? meta.adminToken : who && voters[exec.scenario.iterationInTest % voters.length].token;
  http.get(`${meta.baseUrl}${path}`, {
    headers: token ? { Authorization: `Bearer ${token}` } : {},
    timeout: '20s',
  });
}

export function handleSummary({ metrics }) {
  const rows = ROUTES.map(([name]) => {
    const d = metrics[`http_req_duration{scenario:${name}}`].values;
    const n = metrics[`http_reqs{scenario:${name}}`].values.count;
    const f = metrics[`http_req_failed{scenario:${name}}`].values.rate;
    const ms = (v) => (v === undefined ? '-' : v.toFixed(0)).padStart(8);
    return `${name.padEnd(24)}${(n / SECS).toFixed(0).padStart(8)}${ms(d.med)}${ms(d['p(95)'])}${ms(d.max)}${(f * 100).toFixed(1).padStart(8)}%`;
  });
  const head = `${'endpoint'.padEnd(24)}${'req/s'.padStart(8)}${'p50 ms'.padStart(8)}${'p95 ms'.padStart(8)}${'max ms'.padStart(8)}${'errores'.padStart(9)}`;
  return { stdout: `\n${VUS} VUs, ${meta.count} votantes, eleccion ${meta.mode}\n${head}\n${rows.join('\n')}\n` };
}
