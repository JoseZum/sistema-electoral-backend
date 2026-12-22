import { randomUUID } from 'crypto';
import { Pool, PoolClient } from 'pg';
import { afterAll, describe, expect, it } from 'vitest';
import { env } from '../../../src/config/env';
import {
  applyReview,
  findMyApplicationsData,
  markApplicationSubmitted,
  withdrawMyApplications,
} from '../../../src/modules/postulaciones/repositories/postulacionRepository';

/**
 * Consentimiento, retiro y borrado por plazo contra PostgreSQL real: casi todo es SQL, un mock no
 * probaria nada. Cada caso corre en una transaccion que termina en ROLLBACK.
 */
const pool = new Pool({ connectionString: env.databaseUrl, max: 5 });

async function sandbox(fn: (db: PoolClient) => Promise<void>) {
  const db = await pool.connect();
  try {
    await db.query('BEGIN');
    await fn(db);
  } finally {
    await db.query('ROLLBACK');
    db.release();
  }
}

async function student(db: PoolClient) {
  const tag = randomUUID().slice(0, 12);
  const { rows } = await db.query(
    `INSERT INTO students (carnet, full_name, email, sede, career, cedula)
     VALUES ($1, 'Prueba Retiro', $2, 'Cartago', 'Computacion', '100000000') RETURNING id`,
    [tag, `${tag}@estudiantec.cr`]
  );
  return rows[0].id as string;
}

/** Crea una convocatoria cerrada hace `closedAgo` y una postulacion con datos y un adjunto. */
async function application(db: PoolClient, studentId: string, status: string, closedAgo = '1 day') {
  const form = await db.query(
    `INSERT INTO application_forms (title, status, start_time, end_time)
     VALUES ('Convocatoria', 'CLOSED', now() - interval '2 years', now() - $1::interval) RETURNING id`,
    [closedAgo]
  );
  const { rows } = await db.query(
    `INSERT INTO applications (form_id, student_id, status, last_name_1, first_name, email, national_id, phone)
     VALUES ($1, $2, $3, 'RUIZ', 'ANA', 'ana@estudiantec.cr', '100000000', '80000000') RETURNING id`,
    [form.rows[0].id, studentId, status]
  );
  await db.query(
    `INSERT INTO application_files (application_id, field_key, file_name, mime_type, size_bytes, content)
     VALUES ($1, 'id_copy', 'cedula.pdf', 'application/pdf', 4, 'x')`,
    [rows[0].id]
  );
  return rows[0].id as string;
}

const read = async (db: PoolClient, id: string) =>
  (
    await db.query(
      `SELECT a.*, (SELECT count(*)::int FROM application_files WHERE application_id = a.id) AS files
       FROM applications a WHERE id = $1`,
      [id]
    )
  ).rows[0];

const ERASED = { last_name_1: null, first_name: null, email: null, national_id: null, phone: null, files: 0 };

describe('consentimiento y borrado de postulaciones', () => {
  afterAll(async () => {
    await pool.end();
  });

  it('guarda version y fecha, y conserva la fecha al reenviar con la misma version', () =>
    sandbox(async (db) => {
      const id = await application(db, await student(db), 'DRAFT');
      expect(await markApplicationSubmitted(id, 1, db)).toMatchObject({ status: 'SUBMITTED', consent_version: 1 });

      await db.query(
        `UPDATE applications SET status = 'CONDITIONED', consent_at = '2026-01-01T00:00:00Z' WHERE id = $1`,
        [id]
      );
      const again = await markApplicationSubmitted(id, 1, db);
      expect(new Date(again!.consent_at!).toISOString()).toBe('2026-01-01T00:00:00.000Z');
    }));

  it('retira las enviadas sin datos, elimina los borradores y no toca a otra persona', () =>
    sandbox(async (db) => {
      const [me, other] = [await student(db), await student(db)];
      const rejected = await application(db, me, 'REJECTED');
      const draft = await application(db, me, 'DRAFT');
      const foreign = await application(db, other, 'SUBMITTED');

      expect(await withdrawMyApplications(me, db)).toBe(2);
      expect(await read(db, rejected)).toMatchObject({ ...ERASED, status: 'WITHDRAWN' });
      expect(await read(db, draft)).toBeUndefined();
      expect(await read(db, foreign)).toMatchObject({ status: 'SUBMITTED', phone: '80000000', files: 1 });

      // Ni un envio ni una revision que venian en camino la reviven.
      expect(await markApplicationSubmitted(rejected, 1, db)).toBeNull();
      expect(await applyReview(rejected, { decision: 'APPROVED' }, db)).toBeNull();
      expect(await withdrawMyApplications(me, db)).toBe(0);
    }));

  it('no deja los datos borrados en la bitacora', () =>
    sandbox(async (db) => {
      const me = await student(db);
      const ids = [await application(db, me, 'SUBMITTED'), await application(db, me, 'DRAFT')];
      await withdrawMyApplications(me, db);

      const { rows } = await db.query(
        `SELECT action, details::text AS details FROM audit_logs WHERE resource_id = ANY($1) ORDER BY action`,
        [ids]
      );
      expect(rows.map((row) => row.action)).toEqual(['application.delete', 'application.update']);
      for (const { details } of rows) {
        expect(details).not.toMatch(/100000000|80000000|ana@estudiantec|RUIZ/);
      }
    }));

  it('borra solo lo vencido hace 6 meses, conserva la resolucion y lo registra una vez', () =>
    sandbox(async (db) => {
      const me = await student(db);
      const old = await application(db, me, 'APPROVED', '7 months');
      const recent = await application(db, me, 'APPROVED', '5 months');
      const purge = async () => (await db.query('SELECT fn_purge_expired_applications() AS n')).rows[0].n;

      expect(await purge()).toBeGreaterThanOrEqual(1);
      expect(await read(db, old)).toMatchObject({ ...ERASED, status: 'APPROVED' });
      expect(await read(db, recent)).toMatchObject({ phone: '80000000', files: 1 });
      expect(await purge()).toBe(0);

      const mine = await findMyApplicationsData(me, db);
      expect(mine).toHaveLength(2);
      expect(mine.find((row) => row.id === recent)!.file_names).toEqual(['cedula.pdf']);
      const { rows } = await db.query(`SELECT count(*)::int AS n FROM audit_logs WHERE action = 'application.expire'`);
      expect(rows[0].n).toBe(1);
    }));
});
