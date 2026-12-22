-- ========================================================
-- SCRIPT 04: AUDIT LOG TRIGGERS
--
-- Toda accion relevante se registra automaticamente
-- via triggers, sin consumir requests de la API.
--
-- El backend puede (opcionalmente) setear variables
-- de sesion antes de operaciones para capturar contexto:
--   SET LOCAL app.actor_id = '<uuid>';
--   SET LOCAL app.actor_carnet = '<carnet>';
--   SET LOCAL app.client_ip = '<ip>';
-- ========================================================

-- Helper: lee variables de sesion sin error si no existen.
--
-- STABLE y no IMMUTABLE a proposito: la funcion depende del estado de la
-- sesion. Marcada IMMUTABLE, PostgreSQL pliega su resultado dentro del plan
-- que cachea para el trigger y el resto de la sesion sigue viendo el primer
-- valor leido; sobre un pool de conexiones eso dejaba los modos compuestos
-- pegados y podia atribuir un evento al actor de la peticion anterior.
CREATE OR REPLACE FUNCTION _audit_get(key TEXT) RETURNS TEXT AS $$
BEGIN
  RETURN current_setting(key, true);
EXCEPTION WHEN OTHERS THEN
  RETURN NULL;
END;
$$ LANGUAGE plpgsql STABLE;

-- ============================================
-- FUNCION GENERICA DE AUDITORIA
-- ============================================
CREATE OR REPLACE FUNCTION fn_audit_log()
RETURNS TRIGGER AS $$
DECLARE
  v_action      TEXT;
  v_resource_id TEXT;
  v_resource    JSONB;
  v_details     JSONB;
  v_old         JSONB;
  v_new         JSONB;
  v_tag_name    TEXT;
  v_target_name TEXT;
  v_target_carnet TEXT;
BEGIN
  -- Skip individual student logs during bulk import
  IF TG_ARGV[0] = 'student' AND _audit_get('app.bulk_import') = 'true' THEN
    IF TG_OP = 'DELETE' THEN RETURN OLD; ELSE RETURN NEW; END IF;
  END IF;

  IF TG_ARGV[0] = 'election_option' AND TG_OP = 'INSERT' AND _audit_get('app.compound_election_mode') = 'true' THEN
    RETURN NEW;
  END IF;

  -- Cuando se elimina una eleccion completa, el cascade FK dispara
  -- triggers de DELETE en election_options. Esos eventos son ruido:
  -- el evento de election.delete ya cuenta la historia.
  IF TG_OP = 'DELETE' AND _audit_get('app.cascade_election_delete') = 'true'
     AND TG_ARGV[0] IN ('election_option') THEN
    RETURN OLD;
  END IF;

  IF TG_ARGV[0] = 'tag_member' AND _audit_get('app.compound_tag_mode') = 'true' THEN
    IF TG_OP = 'DELETE' THEN RETURN OLD; ELSE RETURN NEW; END IF;
  END IF;

  -- Los presets de subopciones son configuracion auxiliar y no deben
  -- aparecer en la bitacora de auditoria.
  IF TG_ARGV[0] = 'suboption_preset' THEN
    IF TG_OP = 'DELETE' THEN RETURN OLD; ELSE RETURN NEW; END IF;
  END IF;

  -- Los puestos de un formulario se insertan uno por uno durante la creacion.
  -- Auditarlos por separado convertia una sola accion del administrador en N
  -- eventos; el evento de application_form.insert los resume. Los puestos que
  -- se agregan despues, sobre un formulario ya creado, si son un cambio real
  -- y se siguen auditando.
  IF TG_ARGV[0] = 'application_position' AND TG_OP = 'INSERT'
     AND _audit_get('app.compound_application_mode') = 'true' THEN
    RETURN NEW;
  END IF;

  -- Borrar un formulario arrastra en cascada sus puestos y sus postulaciones.
  -- Mismo criterio que en elecciones: el evento del formulario basta.
  IF TG_OP = 'DELETE' AND _audit_get('app.cascade_application_form_delete') = 'true'
     AND TG_ARGV[0] IN ('application_position', 'application') THEN
    RETURN OLD;
  END IF;

  -- Accion
  v_action := TG_ARGV[0] || '.' || lower(TG_OP);

  -- Resource ID
  IF TG_OP = 'DELETE' THEN
    v_resource := to_jsonb(OLD);
  ELSE
    v_resource := to_jsonb(NEW);
  END IF;

  v_resource_id := COALESCE(
    v_resource ->> 'id',
    CASE
      WHEN v_resource ? 'election_id' AND v_resource ? 'student_id' THEN
        concat(v_resource ->> 'election_id', ':', v_resource ->> 'student_id')
      WHEN v_resource ? 'election_id' AND v_resource ? 'member_id' THEN
        concat(v_resource ->> 'election_id', ':', v_resource ->> 'member_id')
      WHEN v_resource ? 'tag_id' AND v_resource ? 'student_id' THEN
        concat(v_resource ->> 'tag_id', ':', v_resource ->> 'student_id')
      ELSE NULL
    END
  );

  -- Detalle: old/new segun operacion
  IF TG_OP = 'INSERT' THEN
    v_details := jsonb_build_object('new', to_jsonb(NEW));
  ELSIF TG_OP = 'DELETE' THEN
    v_details := jsonb_build_object('old', to_jsonb(OLD));
  ELSE -- UPDATE
    v_old := to_jsonb(OLD);
    v_new := to_jsonb(NEW);
    -- Solo guardar campos que cambiaron. updated_at lo mueve el trigger de
    -- timestamp en cada guardado, asi que por si solo no cuenta como cambio:
    -- registrarlo dejaba eventos que la pantalla mostraba vacios.
    SELECT jsonb_object_agg(key, value)
    INTO v_details
    FROM jsonb_each(v_new)
    WHERE v_new -> key IS DISTINCT FROM v_old -> key
      AND key <> 'updated_at';

    IF v_details IS NULL THEN
      -- Nada cambio, no loguear
      IF TG_OP = 'DELETE' THEN RETURN OLD; ELSE RETURN NEW; END IF;
    END IF;

    v_details := jsonb_build_object('changes', v_details, 'previous', (
      SELECT jsonb_object_agg(key, v_old -> key)
      FROM jsonb_each(v_details)
    ));
  END IF;

  IF TG_ARGV[0] = 'admin' THEN
    SELECT s.full_name, s.carnet
    INTO v_target_name, v_target_carnet
    FROM students s
    WHERE s.id::TEXT = v_resource ->> 'students_id';

    v_details := COALESCE(v_details, '{}'::jsonb) || jsonb_strip_nulls(
      jsonb_build_object(
        'target_name', v_target_name,
        'target_carnet', v_target_carnet
      )
    );
  END IF;

  IF TG_ARGV[0] = 'election_option' THEN
    v_details := (
      (
        (
          (
            COALESCE(v_details, '{}'::jsonb)
            #- '{new,image_url}'
          )
          #- '{old,image_url}'
        )
        #- '{changes,image_url}'
      )
      #- '{previous,image_url}'
    );

    IF TG_OP = 'UPDATE'
       AND jsonb_typeof(COALESCE(v_details -> 'changes', '{}'::jsonb)) = 'object'
       AND COALESCE(v_details -> 'changes', '{}'::jsonb) = '{}'::jsonb THEN
      RETURN NEW;
    END IF;
  END IF;

  -- ==========================================================
  -- APPLICATIONS
  -- La bitacora es visible para cualquier admin, asi que nunca
  -- debe contener datos personales sensibles del postulante.
  -- Se eliminan de todas las ramas del detalle y se enriquece
  -- con el titulo del formulario. La identidad de la persona
  -- viaja aparte, resuelta contra el padron.
  -- ==========================================================
  IF TG_ARGV[0] = 'application' THEN
    DECLARE
      v_pii_fields TEXT[] := ARRAY[
        'national_id', 'phone', 'email', 'first_name', 'last_name_1', 'last_name_2'
      ];
      v_slot  TEXT;
      v_field TEXT;
    BEGIN
      v_details := COALESCE(v_details, '{}'::jsonb);

      FOREACH v_field IN ARRAY v_pii_fields LOOP
        FOREACH v_slot IN ARRAY ARRAY['new', 'old', 'changes', 'previous'] LOOP
          v_details := v_details #- ARRAY[v_slot, v_field];
        END LOOP;
      END LOOP;
    END;

    -- Si lo unico que cambio era PII, no queda nada que registrar.
    IF TG_OP = 'UPDATE'
       AND jsonb_typeof(COALESCE(v_details -> 'changes', '{}'::jsonb)) = 'object'
       AND COALESCE(v_details -> 'changes', '{}'::jsonb) = '{}'::jsonb THEN
      RETURN NEW;
    END IF;

    DECLARE
      v_form_title    TEXT;
      v_position_name TEXT;
      v_student_name  TEXT;
      v_student_carnet TEXT;
    BEGIN
      SELECT af.title INTO v_form_title
      FROM application_forms af
      WHERE af.id::TEXT = v_resource ->> 'form_id';

      SELECT ap.name INTO v_position_name
      FROM application_positions ap
      WHERE ap.id::TEXT = v_resource ->> 'position_id';

      SELECT s.full_name, s.carnet INTO v_student_name, v_student_carnet
      FROM students s
      WHERE s.id::TEXT = v_resource ->> 'student_id';

      v_details := COALESCE(v_details, '{}'::jsonb) || jsonb_strip_nulls(
        jsonb_build_object(
          'form_title', v_form_title,
          'position_name', v_position_name,
          'target_name', v_student_name,
          'target_carnet', v_student_carnet
        )
      );
    END;
  END IF;

  -- Titulo legible del formulario de postulacion
  IF TG_ARGV[0] = 'application_form' THEN
    v_details := COALESCE(v_details, '{}'::jsonb) || jsonb_strip_nulls(
      jsonb_build_object(
        'form_title', v_resource ->> 'title'
      )
    );
  END IF;

  -- Un puesto solo tiene sentido dentro de su convocatoria: sin el titulo
  -- del formulario el evento no le dice nada a quien lee la bitacora.
  IF TG_ARGV[0] = 'application_position' THEN
    DECLARE
      v_form_title TEXT;
    BEGIN
      SELECT af.title INTO v_form_title
      FROM application_forms af
      WHERE af.id::TEXT = v_resource ->> 'form_id';

      v_details := COALESCE(v_details, '{}'::jsonb) || jsonb_strip_nulls(
        jsonb_build_object(
          'form_title', v_form_title,
          'position_name', v_resource ->> 'name'
        )
      );
    END;
  END IF;

  -- Enriquecimiento para ELECTIONS: incluir titulo legible y, al cerrar, el conteo agregado
  IF TG_ARGV[0] = 'election' THEN
    v_details := COALESCE(v_details, '{}'::jsonb) || jsonb_strip_nulls(
      jsonb_build_object(
        'election_title', v_resource ->> 'title'
      )
    );

    IF TG_OP = 'UPDATE'
       AND (v_new ->> 'status') IS DISTINCT FROM (v_old ->> 'status')
       AND (v_new ->> 'status') = 'CLOSED' THEN
      DECLARE
        v_ballots_count BIGINT;
      BEGIN
        SELECT count(*) INTO v_ballots_count
        FROM election_voters
        WHERE election_id::TEXT = v_resource ->> 'id'
          AND token_used = true;

        v_details := v_details || jsonb_build_object('ballots_count', v_ballots_count);
      END;
    END IF;
  END IF;

  -- Enriquecimiento para SCRUTINY_KEYS: nombre de eleccion y titular de la llave
  IF TG_ARGV[0] = 'scrutiny_key' THEN
    DECLARE
      v_election_title TEXT;
      v_holder_name    TEXT;
      v_holder_carnet  TEXT;
    BEGIN
      SELECT e.title INTO v_election_title
      FROM elections e
      WHERE e.id::TEXT = v_resource ->> 'election_id';

      SELECT s.full_name, s.carnet INTO v_holder_name, v_holder_carnet
      FROM students s
      WHERE s.id::TEXT = v_resource ->> 'member_id';

      v_details := COALESCE(v_details, '{}'::jsonb) || jsonb_strip_nulls(
        jsonb_build_object(
          'election_title', v_election_title,
          'holder_name', v_holder_name,
          'holder_carnet', v_holder_carnet
        )
      );
    END;
  END IF;

  IF TG_ARGV[0] = 'tag_member' THEN
    SELECT t.name
    INTO v_tag_name
    FROM tags t
    WHERE t.id::TEXT = v_resource ->> 'tag_id';

    SELECT s.full_name, s.carnet
    INTO v_target_name, v_target_carnet
    FROM students s
    WHERE s.id::TEXT = v_resource ->> 'student_id';

    IF TG_OP = 'INSERT' THEN
      v_details := jsonb_set(
        COALESCE(v_details, '{}'::jsonb),
        '{new}',
        COALESCE(v_details -> 'new', '{}'::jsonb) || jsonb_strip_nulls(
          jsonb_build_object(
            'tag_name', v_tag_name,
            'student_name', v_target_name,
            'student_carnet', v_target_carnet
          )
        )
      );
    ELSIF TG_OP = 'DELETE' THEN
      v_details := jsonb_set(
        COALESCE(v_details, '{}'::jsonb),
        '{old}',
        COALESCE(v_details -> 'old', '{}'::jsonb) || jsonb_strip_nulls(
          jsonb_build_object(
            'tag_name', v_tag_name,
            'student_name', v_target_name,
            'student_carnet', v_target_carnet
          )
        )
      );
    END IF;

    v_details := COALESCE(v_details, '{}'::jsonb) || jsonb_strip_nulls(
      jsonb_build_object(
        'tag_name', v_tag_name,
        'target_name', v_target_name,
        'target_carnet', v_target_carnet
      )
    );
  END IF;

  INSERT INTO audit_logs (actor_id, actor_carnet, action, resource_type, resource_id, details, ip_address)
  VALUES (
    NULLIF(_audit_get('app.actor_id'), '')::UUID,
    NULLIF(_audit_get('app.actor_carnet'), ''),
    v_action,
    TG_ARGV[0],
    v_resource_id,
    v_details,
    NULLIF(_audit_get('app.client_ip'), '')
  );

  IF TG_OP = 'DELETE' THEN RETURN OLD; ELSE RETURN NEW; END IF;
END;
$$ LANGUAGE plpgsql;

-- ============================================
-- TRIGGERS: STUDENTS (padrón)
-- ============================================
CREATE TRIGGER trg_students_insert
  AFTER INSERT ON students
  FOR EACH ROW EXECUTE FUNCTION fn_audit_log('student');

CREATE TRIGGER trg_students_update
  AFTER UPDATE ON students
  FOR EACH ROW EXECUTE FUNCTION fn_audit_log('student');

CREATE TRIGGER trg_students_delete
  AFTER DELETE ON students
  FOR EACH ROW EXECUTE FUNCTION fn_audit_log('student');

-- ============================================
-- TRIGGERS: ADMINS
-- ============================================
CREATE TRIGGER trg_admins_insert
  AFTER INSERT ON admins
  FOR EACH ROW EXECUTE FUNCTION fn_audit_log('admin');

CREATE TRIGGER trg_admins_update
  AFTER UPDATE ON admins
  FOR EACH ROW EXECUTE FUNCTION fn_audit_log('admin');

CREATE TRIGGER trg_admins_delete
  AFTER DELETE ON admins
  FOR EACH ROW EXECUTE FUNCTION fn_audit_log('admin');

-- ============================================
-- TRIGGERS: ELECTIONS
-- ============================================
CREATE TRIGGER trg_elections_insert
  AFTER INSERT ON elections
  FOR EACH ROW EXECUTE FUNCTION fn_audit_log('election');

CREATE TRIGGER trg_elections_update
  AFTER UPDATE ON elections
  FOR EACH ROW EXECUTE FUNCTION fn_audit_log('election');

CREATE TRIGGER trg_elections_delete
  AFTER DELETE ON elections
  FOR EACH ROW EXECUTE FUNCTION fn_audit_log('election');

-- ============================================
-- TRIGGERS: TAGS
-- ============================================
CREATE TRIGGER trg_tags_insert
  AFTER INSERT ON tags
  FOR EACH ROW EXECUTE FUNCTION fn_audit_log('tag');

CREATE TRIGGER trg_tags_update
  AFTER UPDATE ON tags
  FOR EACH ROW EXECUTE FUNCTION fn_audit_log('tag');

CREATE TRIGGER trg_tags_delete
  AFTER DELETE ON tags
  FOR EACH ROW EXECUTE FUNCTION fn_audit_log('tag');

CREATE TRIGGER trg_suboption_presets_insert
  AFTER INSERT ON suboption_presets
  FOR EACH ROW EXECUTE FUNCTION fn_audit_log('suboption_preset');

CREATE TRIGGER trg_suboption_presets_update
  AFTER UPDATE ON suboption_presets
  FOR EACH ROW EXECUTE FUNCTION fn_audit_log('suboption_preset');

CREATE TRIGGER trg_suboption_presets_delete
  AFTER DELETE ON suboption_presets
  FOR EACH ROW EXECUTE FUNCTION fn_audit_log('suboption_preset');

CREATE TRIGGER trg_tag_members_insert
  AFTER INSERT ON tag_members
  FOR EACH ROW EXECUTE FUNCTION fn_audit_log('tag_member');

CREATE TRIGGER trg_tag_members_delete
  AFTER DELETE ON tag_members
  FOR EACH ROW EXECUTE FUNCTION fn_audit_log('tag_member');

-- ============================================
-- TRIGGERS: ELECTION_OPTIONS
-- ============================================
CREATE TRIGGER trg_election_options_insert
  AFTER INSERT ON election_options
  FOR EACH ROW EXECUTE FUNCTION fn_audit_log('election_option');

CREATE TRIGGER trg_election_options_update
  AFTER UPDATE ON election_options
  FOR EACH ROW EXECUTE FUNCTION fn_audit_log('election_option');

CREATE TRIGGER trg_election_options_delete
  AFTER DELETE ON election_options
  FOR EACH ROW EXECUTE FUNCTION fn_audit_log('election_option');

-- ============================================
-- PRIVACIDAD: NO se auditan eventos individuales de voto/canjeo
-- de token. Esos triggers fueron eliminados a proposito para
-- evitar trazabilidad de votantes. La auditoria solo expone el
-- conteo agregado al cerrar la eleccion (ver fn_audit_log para
-- 'election' con status CLOSED).
-- ============================================

-- ============================================
-- TRIGGERS: SCRUTINY_KEYS
-- ============================================
CREATE TRIGGER trg_scrutiny_keys_insert
  AFTER INSERT ON scrutiny_keys
  FOR EACH ROW EXECUTE FUNCTION fn_audit_log('scrutiny_key');

CREATE TRIGGER trg_scrutiny_keys_update
  AFTER UPDATE ON scrutiny_keys
  FOR EACH ROW
  WHEN (OLD.has_submitted IS DISTINCT FROM NEW.has_submitted)
  EXECUTE FUNCTION fn_audit_log('scrutiny_key');

-- ============================================
-- TRIGGERS: PADRON_UPLOADS
-- ============================================
CREATE TRIGGER trg_padron_uploads_insert
  AFTER INSERT ON padron_uploads
  FOR EACH ROW EXECUTE FUNCTION fn_audit_log('padron_upload');

-- ============================================
-- TRIGGERS: APPLICATION_FORMS
-- ============================================
CREATE TRIGGER trg_application_forms_insert
  AFTER INSERT ON application_forms
  FOR EACH ROW EXECUTE FUNCTION fn_audit_log('application_form');

CREATE TRIGGER trg_application_forms_update
  AFTER UPDATE ON application_forms
  FOR EACH ROW EXECUTE FUNCTION fn_audit_log('application_form');

CREATE TRIGGER trg_application_forms_delete
  AFTER DELETE ON application_forms
  FOR EACH ROW EXECUTE FUNCTION fn_audit_log('application_form');

-- ============================================
-- TRIGGERS: APPLICATIONS
--
-- Solo se auditan los cambios de estado (envío y resolución).
-- El tecleo de un borrador no es un evento de interés y además
-- llenaría la bitácora de datos personales.
-- ============================================
CREATE TRIGGER trg_applications_update
  AFTER UPDATE ON applications
  FOR EACH ROW
  WHEN (OLD.status IS DISTINCT FROM NEW.status)
  EXECUTE FUNCTION fn_audit_log('application');

CREATE TRIGGER trg_applications_delete
  AFTER DELETE ON applications
  FOR EACH ROW EXECUTE FUNCTION fn_audit_log('application');

-- ============================================
-- TRIGGERS: APPLICATION_POSITIONS
-- ============================================
CREATE TRIGGER trg_application_positions_insert
  AFTER INSERT ON application_positions
  FOR EACH ROW EXECUTE FUNCTION fn_audit_log('application_position');

CREATE TRIGGER trg_application_positions_update
  AFTER UPDATE ON application_positions
  FOR EACH ROW EXECUTE FUNCTION fn_audit_log('application_position');

CREATE TRIGGER trg_application_positions_delete
  AFTER DELETE ON application_positions
  FOR EACH ROW EXECUTE FUNCTION fn_audit_log('application_position');

-- ============================================
-- PRIVACIDAD / VOLUMEN: NO hay triggers en application_files
-- (la columna content reventaría audit_logs) ni en
-- application_form_eligibility (ruido masivo, mismo criterio
-- que election_voters).
-- ============================================

-- ============================================
-- updated_at AUTO-UPDATE
-- ============================================
CREATE OR REPLACE FUNCTION fn_set_updated_at()
RETURNS TRIGGER AS $$
BEGIN
  NEW.updated_at = now();
  RETURN NEW;
END;
$$ LANGUAGE plpgsql;

CREATE TRIGGER trg_students_updated_at
  BEFORE UPDATE ON students
  FOR EACH ROW EXECUTE FUNCTION fn_set_updated_at();

CREATE TRIGGER trg_admins_updated_at
  BEFORE UPDATE ON admins
  FOR EACH ROW EXECUTE FUNCTION fn_set_updated_at();

CREATE TRIGGER trg_elections_updated_at
  BEFORE UPDATE ON elections
  FOR EACH ROW EXECUTE FUNCTION fn_set_updated_at();

CREATE TRIGGER trg_tags_updated_at
  BEFORE UPDATE ON tags
  FOR EACH ROW EXECUTE FUNCTION fn_set_updated_at();

CREATE TRIGGER trg_suboption_presets_updated_at
  BEFORE UPDATE ON suboption_presets
  FOR EACH ROW EXECUTE FUNCTION fn_set_updated_at();

CREATE TRIGGER trg_application_forms_updated_at
  BEFORE UPDATE ON application_forms
  FOR EACH ROW EXECUTE FUNCTION fn_set_updated_at();

CREATE TRIGGER trg_applications_updated_at
  BEFORE UPDATE ON applications
  FOR EACH ROW EXECUTE FUNCTION fn_set_updated_at();

CREATE TRIGGER trg_application_positions_updated_at
  BEFORE UPDATE ON application_positions
  FOR EACH ROW EXECUTE FUNCTION fn_set_updated_at();

-- Baraja la urna de las elecciones anonimas al cerrarlas. Ver
-- fn_shuffle_election_votes en 02-storedprocedures.sql.
DROP TRIGGER IF EXISTS trg_elections_shuffle_votes ON elections;
CREATE TRIGGER trg_elections_shuffle_votes
  AFTER UPDATE ON elections
  FOR EACH ROW EXECUTE FUNCTION fn_elections_shuffle_on_close();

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
