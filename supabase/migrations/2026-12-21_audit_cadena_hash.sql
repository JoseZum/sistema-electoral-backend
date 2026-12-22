-- ============================================
-- BITACORA A PRUEBA DE MANIPULACION (cadena de hashes)
--
-- Cada evento guarda el hash del anterior y el suyo propio. Editar, borrar o insertar una fila por
-- fuera del sistema rompe la cadena y fn_audit_verify() lo detecta.
--
-- Limite: quien controle la base por completo puede recalcular la cadena entera. Por eso head_hash
-- debe anotarse fuera (acta de escrutinio, correo al tribunal): contra esa copia ya no puede.
-- ============================================
ALTER TABLE audit_logs
  ADD COLUMN IF NOT EXISTS seq       BIGINT,
  ADD COLUMN IF NOT EXISTS prev_hash TEXT,
  ADD COLUMN IF NOT EXISTS hash      TEXT;

CREATE UNIQUE INDEX IF NOT EXISTS uniq_audit_logs_seq ON audit_logs(seq);

-- Fila unica con el ultimo eslabon. genesis_seq marca hasta donde llega lo anterior a la cadena.
CREATE TABLE IF NOT EXISTS audit_chain_head (
    id          BOOLEAN PRIMARY KEY DEFAULT true CHECK (id),
    seq         BIGINT NOT NULL DEFAULT 0,
    hash        TEXT   NOT NULL DEFAULT 'genesis',
    genesis_seq BIGINT NOT NULL DEFAULT 0
);
INSERT INTO audit_chain_head DEFAULT VALUES ON CONFLICT DO NOTHING;
ALTER TABLE audit_chain_head ENABLE ROW LEVEL SECURITY;

-- La fecha se formatea en UTC a mano: su texto por defecto depende del TimeZone de la sesion y
-- cambiaria el hash. Sin clausulas SET porque impiden el inline y multiplican el costo por fila.
CREATE OR REPLACE FUNCTION fn_audit_hash(r audit_logs) RETURNS TEXT
LANGUAGE sql STABLE
AS $$
  SELECT encode(sha256(convert_to(jsonb_build_array(
    r.seq, r.prev_hash, r.id, r.actor_id, r.actor_carnet, r.action,
    r.resource_type, r.resource_id, r.details, r.ip_address,
    to_char(r.created_at AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.US')
  )::text, 'UTF8')), 'hex');
$$;

CREATE OR REPLACE FUNCTION fn_audit_chain() RETURNS TRIGGER
LANGUAGE plpgsql
SET search_path = public, pg_temp
AS $$
DECLARE
  v_row  audit_logs;
  v_head audit_chain_head;
BEGIN
  SELECT * INTO v_head FROM audit_chain_head FOR UPDATE;
  SELECT * INTO v_row FROM audit_logs WHERE id = NEW.id;
  IF NOT FOUND THEN RETURN NULL; END IF; -- insertada y borrada en la misma transaccion

  v_row.seq := v_head.seq + 1;
  v_row.prev_hash := v_head.hash;
  v_row.hash := fn_audit_hash(v_row);

  UPDATE audit_logs SET seq = v_row.seq, prev_hash = v_row.prev_hash, hash = v_row.hash
  WHERE id = v_row.id;
  UPDATE audit_chain_head SET seq = v_row.seq, hash = v_row.hash;
  RETURN NULL;
END;
$$;

-- Eslabona lo que ya existia, en orden cronologico.
DO $$
DECLARE
  v_row  audit_logs;
  v_head audit_chain_head;
BEGIN
  SELECT * INTO v_head FROM audit_chain_head FOR UPDATE;
  FOR v_row IN SELECT * FROM audit_logs WHERE seq IS NULL ORDER BY created_at, id LOOP
    v_row.seq := v_head.seq + 1;
    v_row.prev_hash := v_head.hash;
    v_row.hash := fn_audit_hash(v_row);
    UPDATE audit_logs SET seq = v_row.seq, prev_hash = v_row.prev_hash, hash = v_row.hash
    WHERE id = v_row.id;
    v_head.seq := v_row.seq;
    v_head.hash := v_row.hash;
  END LOOP;
  UPDATE audit_chain_head SET seq = v_head.seq, hash = v_head.hash, genesis_seq = v_head.seq
  WHERE seq < v_head.seq;
END;
$$;

-- Diferido a COMMIT: el candado sobre audit_chain_head dura un instante y se toma cuando la
-- transaccion ya tiene todos los demas, asi que no puede cruzarse con otra y bloquearse.
DROP TRIGGER IF EXISTS trg_audit_logs_chain ON audit_logs;
CREATE CONSTRAINT TRIGGER trg_audit_logs_chain
  AFTER INSERT ON audit_logs
  DEFERRABLE INITIALLY DEFERRED
  FOR EACH ROW EXECUTE FUNCTION fn_audit_chain();

-- ok = nada alterado, ningun eslabon roto y todo hueco explicado por una purga registrada.
CREATE OR REPLACE FUNCTION fn_audit_verify()
RETURNS TABLE (
  ok BOOLEAN, total BIGINT, altered BIGINT, broken_links BIGINT, unchained BIGINT,
  missing BIGINT, purged BIGINT, head_seq BIGINT, head_hash TEXT, checked_at TIMESTAMPTZ
)
LANGUAGE sql STABLE
SET search_path = public, pg_temp
AS $$
  WITH h AS (SELECT * FROM audit_chain_head),
  links AS (
    SELECT a.seq, a.hash, a.hash IS DISTINCT FROM fn_audit_hash(a) AS is_altered,
      CASE WHEN lag(a.seq) OVER w = a.seq - 1 THEN a.prev_hash IS DISTINCT FROM lag(a.hash) OVER w
           ELSE false END AS is_broken
    FROM audit_logs a WHERE a.seq IS NOT NULL
    WINDOW w AS (ORDER BY a.seq)
  ),
  s AS (
    SELECT count(*) AS total, count(*) FILTER (WHERE is_altered) AS altered,
      count(*) FILTER (WHERE is_broken) AS broken
    FROM links
  ),
  p AS (
    SELECT COALESCE(sum((a.details ->> 'deleted')::bigint), 0)::bigint AS purged
    FROM audit_logs a, h WHERE a.action = 'audit.purge' AND a.seq > h.genesis_seq
  ),
  u AS (SELECT count(*) AS unchained FROM audit_logs WHERE seq IS NULL)
  SELECT s.altered = 0 AND s.broken = 0 AND u.unchained = 0 AND h.seq - s.total = p.purged
      AND (h.seq = 0 OR EXISTS (SELECT 1 FROM links l WHERE l.seq = h.seq AND l.hash = h.hash)),
    s.total, s.altered, s.broken, u.unchained, h.seq - s.total, p.purged, h.seq, h.hash, now()
  FROM s, p, u, h;
$$;
