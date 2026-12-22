import { randomUUID } from 'crypto';
import { Pool, PoolClient } from 'pg';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { env } from '../../../src/config/env';

/**
 * Cadena de hashes de audit_logs contra PostgreSQL real (es toda SQL: un mock no probaria nada).
 *
 * Las manipulaciones se hacen dentro de una transaccion que termina en ROLLBACK, asi que la
 * bitacora de la base de pruebas queda como estaba.
 */
const pool = new Pool({ connectionString: env.databaseUrl, max: 20 });
const TAG = `chain-test-${randomUUID()}`;

const insert = (db: Pool | PoolClient, n: number) =>
  db.query(`INSERT INTO audit_logs (action, resource_type, details) VALUES ('test.event', 'test', $1)`, [
    { tag: TAG, n },
  ]);

const verify = async (db: Pool | PoolClient) => (await db.query('SELECT * FROM fn_audit_verify()')).rows[0];

/** Diferencia que introduce una manipulacion respecto del estado previo. */
async function tamper(change: (client: PoolClient) => Promise<unknown>) {
  const client = await pool.connect();
  try {
    await client.query('BEGIN');
    const before = await verify(client);
    await change(client);
    await client.query('SET CONSTRAINTS ALL IMMEDIATE');
    const after = await verify(client);
    const delta = (key: string) => Number(after[key]) - Number(before[key]);
    return { ok: after.ok, delta };
  } finally {
    await client.query('ROLLBACK');
    client.release();
  }
}

const middle = `(SELECT id FROM audit_logs WHERE details ->> 'tag' = '${TAG}' AND details ->> 'n' = '5')`;

describe('audit hash chain', () => {
  beforeAll(async () => {
    await Promise.all(Array.from({ length: 40 }, (_, n) => insert(pool, n)));
  });

  afterAll(async () => {
    await pool.end();
  });

  it('links concurrent writers without gaps, forks or deadlocks', async () => {
    const { rows } = await pool.query(
      `SELECT count(*)::int AS n, count(DISTINCT seq)::int AS seqs, count(DISTINCT prev_hash)::int AS prevs
       FROM audit_logs WHERE details ->> 'tag' = $1`,
      [TAG]
    );
    expect(rows[0]).toEqual({ n: 40, seqs: 40, prevs: 40 });
    expect(await verify(pool)).toMatchObject({ altered: '0', broken_links: '0', unchained: '0' });
  });

  it('detects an edited event', async () => {
    const { ok, delta } = await tamper((c) =>
      c.query(`UPDATE audit_logs SET actor_carnet = '2099999999' WHERE id = ${middle}`)
    );
    expect(ok).toBe(false);
    expect(delta('altered')).toBe(1);
  });

  it('detects an edited event even when its own hash was recomputed', async () => {
    const { ok, delta } = await tamper(async (c) => {
      await c.query(`UPDATE audit_logs SET actor_carnet = '2099999999' WHERE id = ${middle}`);
      await c.query(`UPDATE audit_logs a SET hash = fn_audit_hash(a) WHERE id = ${middle}`);
    });
    expect(ok).toBe(false);
    expect(delta('broken_links')).toBe(1);
  });

  it('detects a deleted event', async () => {
    const { ok, delta } = await tamper((c) => c.query(`DELETE FROM audit_logs WHERE id = ${middle}`));
    expect(ok).toBe(false);
    expect(delta('missing')).toBe(1);
  });

  it('detects an event slipped in with the trigger disabled', async () => {
    const { ok, delta } = await tamper(async (c) => {
      await c.query('ALTER TABLE audit_logs DISABLE TRIGGER trg_audit_logs_chain');
      await insert(c, 99);
      await c.query('ALTER TABLE audit_logs ENABLE TRIGGER trg_audit_logs_chain');
    });
    expect(ok).toBe(false);
    expect(delta('unchained')).toBe(1);
  });

  it('accepts a purge that was recorded', async () => {
    const { delta } = await tamper(async (c) => {
      const { rowCount } = await c.query(`DELETE FROM audit_logs WHERE details ->> 'tag' = $1`, [TAG]);
      await c.query(
        `INSERT INTO audit_logs (action, resource_type, details) VALUES ('audit.purge', 'audit', $1)`,
        [{ deleted: rowCount }]
      );
    });
    expect(delta('missing')).toBe(40);
    expect(delta('purged')).toBe(40);
    expect(delta('altered') + delta('broken_links') + delta('unchained')).toBe(0);
  });
});
