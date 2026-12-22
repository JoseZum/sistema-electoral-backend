-- ===================================================================
-- SCRIPT 02: STORED PROCEDURES DE VOTACION Y GESTION DE PADRON
--
-- Contenido:
-- 1) fn_cast_vote_anonymous: registra voto anonimo usando token.
-- 2) fn_cast_vote_named: registra voto no anonimo con student_id.
-- 3) fn_import_students: importa padron con diff completo.
--
-- Comentarios:
-- Estas funciones aplican validaciones de integridad y actualizan el
-- estado de participacion en election_voters como SPs.
-- ===================================================================

-- ------------------------------------------------------------
-- 1) Registrar voto anonimo por token de votacion
-- ------------------------------------------------------------
CREATE OR REPLACE FUNCTION fn_cast_vote_anonymous(
    p_election_id UUID,
    p_option_id UUID,
    p_token_hash TEXT
)
RETURNS VOID
LANGUAGE plpgsql
AS $$
DECLARE
    v_token_record RECORD;
    v_election_record RECORD;
    v_now TIMESTAMPTZ := now();
BEGIN
    -- Bloquea contra cambios de estado concurrentes sin serializar votos entre si.
    SELECT status, allow_suboptions INTO v_election_record
    FROM elections
    WHERE id = p_election_id
    FOR SHARE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Eleccion no encontrada';
    END IF;

    IF v_election_record.status <> 'OPEN' THEN
        RAISE EXCEPTION 'La votacion no esta abierta';
    END IF;

    IF v_election_record.allow_suboptions THEN
        RAISE EXCEPTION 'La eleccion requiere votos por subopciones';
    END IF;

    -- Verifica que el token exista, pertenezca a la eleccion y no haya sido usado.
    SELECT * INTO v_token_record
    FROM voting_tokens
    WHERE election_id = p_election_id
      AND token_hash = p_token_hash
      AND used = false
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Token inválido o ya utilizado';
    END IF;

    -- Verifica que la opcion seleccionada pertenece a la eleccion.
    IF NOT EXISTS (
        SELECT 1 FROM election_options
        WHERE id = p_option_id
          AND election_id = p_election_id
          AND parent_option_id IS NULL
    ) THEN
        RAISE EXCEPTION 'Opción no pertenece a esta elección';
    END IF;

    -- Inserta el voto anonimo usando token_hash (sin student_id).
    -- created_at se trunca a la hora para que no pueda cruzarse contra los
    -- registros externos de peticiones (logs del proveedor), que si llevan identidad.
    INSERT INTO votes(election_id, option_id, token_hash, created_at)
    VALUES (p_election_id, p_option_id, p_token_hash, date_trunc('hour', v_now));

    -- Marca el token como utilizado para impedir reutilizacion.
    UPDATE voting_tokens
    -- Se trunca al dia: la hora exacta identificaria al votante al cruzarla
    -- contra votes.created_at, que se escribe en esta misma transaccion.
    SET used = true,
        used_at = date_trunc('day', v_now)
    WHERE election_id = p_election_id
      AND student_id = v_token_record.student_id;

    -- Marca al votante como participante en election_voters.
    UPDATE election_voters
    -- Truncado al dia por la misma razon que voting_tokens.used_at.
    SET token_used = true,
        token_used_at = date_trunc('day', v_now)
    WHERE election_id = p_election_id
      AND student_id = v_token_record.student_id;

    -- Elimina material sensible del token para reducir trazabilidad posterior.
    -- Conserva solamente el estado de uso y las marcas temporales requeridas.
    UPDATE voting_tokens
    SET token_hash = NULL,
        token_encrypted = NULL
    WHERE election_id = p_election_id
      AND student_id = v_token_record.student_id;
END;
$$;

-- ------------------------------------------------------------
-- 2) Registrar voto no anonimo por identidad del estudiante
-- ------------------------------------------------------------
CREATE OR REPLACE FUNCTION fn_cast_vote_named(
    p_election_id UUID,
    p_option_id UUID,
    p_student_id UUID
)
RETURNS VOID
LANGUAGE plpgsql
AS $$
DECLARE
    v_election_record RECORD;
BEGIN
    -- Bloquea contra cambios de estado concurrentes sin serializar votos entre si.
    SELECT status, allow_suboptions INTO v_election_record
    FROM elections
    WHERE id = p_election_id
    FOR SHARE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Eleccion no encontrada';
    END IF;

    IF v_election_record.status <> 'OPEN' THEN
        RAISE EXCEPTION 'La votacion no esta abierta';
    END IF;

    IF v_election_record.allow_suboptions THEN
        RAISE EXCEPTION 'La eleccion requiere votos por subopciones';
    END IF;

    -- Verifica que el estudiante este habilitado para votar en la eleccion.
    IF NOT EXISTS (
        SELECT 1 FROM election_voters
        WHERE election_id = p_election_id
          AND student_id = p_student_id
    ) THEN
        RAISE EXCEPTION 'Votante no es elegible para esta elección';
    END IF;

    -- Verifica que la opcion seleccionada pertenece a la eleccion.
    IF NOT EXISTS (
        SELECT 1 FROM election_options
        WHERE id = p_option_id
          AND election_id = p_election_id
          AND parent_option_id IS NULL
    ) THEN
        RAISE EXCEPTION 'Opción no pertenece a esta elección';
    END IF;

    -- Inserta el voto vinculado al student_id.
    -- La restriccion UNIQUE de la tabla votes previene doble voto.
    INSERT INTO votes(election_id, option_id, student_id)
    VALUES (p_election_id, p_option_id, p_student_id);

    -- Marca al votante como participante en election_voters.
    UPDATE election_voters
    SET token_used = true, token_used_at = now()
    WHERE election_id = p_election_id
      AND student_id = p_student_id;
END;
$$;

-- ------------------------------------------------------------
-- 2.1) Registrar votos anonimos por subopciones
-- ------------------------------------------------------------
CREATE OR REPLACE FUNCTION fn_cast_suboption_votes_anonymous(
    p_election_id UUID,
    p_votes JSONB,
    p_token_hash TEXT
)
RETURNS VOID
LANGUAGE plpgsql
AS $$
DECLARE
    v_token_record RECORD;
    v_election_record RECORD;
    v_now TIMESTAMPTZ := now();
    v_expected_parent_count INT;
    v_payload_count INT;
    v_distinct_parent_count INT;
    v_invalid_selection BOOLEAN;
BEGIN
    SELECT status, allow_suboptions INTO v_election_record
    FROM elections
    WHERE id = p_election_id
    FOR SHARE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Eleccion no encontrada';
    END IF;

    IF v_election_record.status <> 'OPEN' THEN
        RAISE EXCEPTION 'La votacion no esta abierta';
    END IF;

    IF NOT v_election_record.allow_suboptions THEN
        RAISE EXCEPTION 'La eleccion no permite subopciones';
    END IF;

    IF p_votes IS NULL OR jsonb_typeof(p_votes) <> 'array' THEN
        RAISE EXCEPTION 'Selecciones de subopciones invalidas';
    END IF;

    SELECT * INTO v_token_record
    FROM voting_tokens
    WHERE election_id = p_election_id
      AND token_hash = p_token_hash
      AND used = false
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Token invÃ¡lido o ya utilizado';
    END IF;

    SELECT COUNT(*) INTO v_expected_parent_count
    FROM election_options
    WHERE election_id = p_election_id
      AND parent_option_id IS NULL;

    WITH payload AS (
        SELECT
            NULLIF(item->>'parentOptionId', '')::uuid AS parent_option_id,
            NULLIF(item->>'optionId', '')::uuid AS option_id
        FROM jsonb_array_elements(p_votes) item
    )
    SELECT COUNT(*), COUNT(DISTINCT parent_option_id)
    INTO v_payload_count, v_distinct_parent_count
    FROM payload;

    IF v_expected_parent_count = 0
       OR v_payload_count <> v_expected_parent_count
       OR v_distinct_parent_count <> v_expected_parent_count THEN
        RAISE EXCEPTION 'Debe seleccionar una subopcion por cada opcion';
    END IF;

    WITH payload AS (
        SELECT
            NULLIF(item->>'parentOptionId', '')::uuid AS parent_option_id,
            NULLIF(item->>'optionId', '')::uuid AS option_id
        FROM jsonb_array_elements(p_votes) item
    )
    SELECT EXISTS (
        SELECT 1
        FROM payload p
        LEFT JOIN election_options parent
          ON parent.id = p.parent_option_id
         AND parent.election_id = p_election_id
         AND parent.parent_option_id IS NULL
        LEFT JOIN election_options child
          ON child.id = p.option_id
         AND child.election_id = p_election_id
         AND child.parent_option_id = p.parent_option_id
        WHERE parent.id IS NULL OR child.id IS NULL
    )
    INTO v_invalid_selection;

    IF v_invalid_selection THEN
        RAISE EXCEPTION 'Subopcion no pertenece a esta eleccion';
    END IF;

    WITH payload AS (
        SELECT
            NULLIF(item->>'parentOptionId', '')::uuid AS parent_option_id,
            NULLIF(item->>'optionId', '')::uuid AS option_id
        FROM jsonb_array_elements(p_votes) item
    )
    -- created_at truncado a la hora: ver la nota de fn_cast_vote_anonymous.
    INSERT INTO votes(election_id, parent_option_id, option_id, token_hash, created_at)
    SELECT p_election_id, parent_option_id, option_id, p_token_hash, date_trunc('hour', v_now)
    FROM payload;

    UPDATE voting_tokens
    -- Se trunca al dia: la hora exacta identificaria al votante al cruzarla
    -- contra votes.created_at, que se escribe en esta misma transaccion.
    SET used = true,
        used_at = date_trunc('day', v_now)
    WHERE election_id = p_election_id
      AND student_id = v_token_record.student_id;

    UPDATE election_voters
    -- Truncado al dia por la misma razon que voting_tokens.used_at.
    SET token_used = true,
        token_used_at = date_trunc('day', v_now)
    WHERE election_id = p_election_id
      AND student_id = v_token_record.student_id;

    UPDATE voting_tokens
    SET token_hash = NULL,
        token_encrypted = NULL
    WHERE election_id = p_election_id
      AND student_id = v_token_record.student_id;
END;
$$;

-- ------------------------------------------------------------
-- 2.2) Registrar votos no anonimos por subopciones
-- ------------------------------------------------------------
CREATE OR REPLACE FUNCTION fn_cast_suboption_votes_named(
    p_election_id UUID,
    p_votes JSONB,
    p_student_id UUID
)
RETURNS VOID
LANGUAGE plpgsql
AS $$
DECLARE
    v_election_record RECORD;
    v_expected_parent_count INT;
    v_payload_count INT;
    v_distinct_parent_count INT;
    v_invalid_selection BOOLEAN;
BEGIN
    SELECT status, allow_suboptions INTO v_election_record
    FROM elections
    WHERE id = p_election_id
    FOR SHARE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Eleccion no encontrada';
    END IF;

    IF v_election_record.status <> 'OPEN' THEN
        RAISE EXCEPTION 'La votacion no esta abierta';
    END IF;

    IF NOT v_election_record.allow_suboptions THEN
        RAISE EXCEPTION 'La eleccion no permite subopciones';
    END IF;

    IF p_votes IS NULL OR jsonb_typeof(p_votes) <> 'array' THEN
        RAISE EXCEPTION 'Selecciones de subopciones invalidas';
    END IF;

    IF NOT EXISTS (
        SELECT 1 FROM election_voters
        WHERE election_id = p_election_id
          AND student_id = p_student_id
          AND token_used = false
    ) THEN
        RAISE EXCEPTION 'Votante no es elegible para esta elecciÃ³n';
    END IF;

    SELECT COUNT(*) INTO v_expected_parent_count
    FROM election_options
    WHERE election_id = p_election_id
      AND parent_option_id IS NULL;

    WITH payload AS (
        SELECT
            NULLIF(item->>'parentOptionId', '')::uuid AS parent_option_id,
            NULLIF(item->>'optionId', '')::uuid AS option_id
        FROM jsonb_array_elements(p_votes) item
    )
    SELECT COUNT(*), COUNT(DISTINCT parent_option_id)
    INTO v_payload_count, v_distinct_parent_count
    FROM payload;

    IF v_expected_parent_count = 0
       OR v_payload_count <> v_expected_parent_count
       OR v_distinct_parent_count <> v_expected_parent_count THEN
        RAISE EXCEPTION 'Debe seleccionar una subopcion por cada opcion';
    END IF;

    WITH payload AS (
        SELECT
            NULLIF(item->>'parentOptionId', '')::uuid AS parent_option_id,
            NULLIF(item->>'optionId', '')::uuid AS option_id
        FROM jsonb_array_elements(p_votes) item
    )
    SELECT EXISTS (
        SELECT 1
        FROM payload p
        LEFT JOIN election_options parent
          ON parent.id = p.parent_option_id
         AND parent.election_id = p_election_id
         AND parent.parent_option_id IS NULL
        LEFT JOIN election_options child
          ON child.id = p.option_id
         AND child.election_id = p_election_id
         AND child.parent_option_id = p.parent_option_id
        WHERE parent.id IS NULL OR child.id IS NULL
    )
    INTO v_invalid_selection;

    IF v_invalid_selection THEN
        RAISE EXCEPTION 'Subopcion no pertenece a esta eleccion';
    END IF;

    WITH payload AS (
        SELECT
            NULLIF(item->>'parentOptionId', '')::uuid AS parent_option_id,
            NULLIF(item->>'optionId', '')::uuid AS option_id
        FROM jsonb_array_elements(p_votes) item
    )
    INSERT INTO votes(election_id, parent_option_id, option_id, student_id)
    SELECT p_election_id, parent_option_id, option_id, p_student_id
    FROM payload;

    UPDATE election_voters
    SET token_used = true, token_used_at = now()
    WHERE election_id = p_election_id
      AND student_id = p_student_id;
END;
$$;

-- ------------------------------------------------------------
-- 3) Importar padron con diff completo
-- ------------------------------------------------------------
-- Estrategia aplicada:
-- - Inserta estudiantes nuevos.
-- - Actualiza estudiantes existentes.
-- - Reactiva estudiantes que estaban inactivos y reaparecen.
-- - Desactiva estudiantes activos que no vienen en el padron importado.
-- - Resuelve conflictos con la restriccion UNIQUE de email antes del
--   upsert (ver pasos A y B), que de otro modo abortaban la importacion
--   completa con error 23505 sobre students_email_key.
-- - Registra una unica traza de auditoria con resumen de resultados.
CREATE OR REPLACE FUNCTION fn_import_students(p_data jsonb)
RETURNS jsonb
LANGUAGE plpgsql
AS $$
DECLARE
    v_new INT := 0;
    v_updated INT := 0;
    v_reactivated INT := 0;
    v_deactivated INT := 0;
    v_total INT := 0;
    v_carnet_migrated INT := 0;
    v_email_swapped INT := 0;
    v_incoming_carnets TEXT[];
    v_actor_carnet TEXT;
BEGIN
    -- Obtiene el actor desde variables de sesion para auditoria.
    v_actor_carnet := current_setting('app.actor_carnet', true);

    -- Activa bandera de importacion masiva para evitar logs individuales
    -- por cada fila en triggers de students.
    PERFORM set_config('app.bulk_import', 'true', true);

    -- Recolecta carnets validos del JSON de entrada.
    SELECT array_agg(NULLIF(trim(x->>'Carnet'), ''))
    INTO v_incoming_carnets
    FROM jsonb_array_elements(p_data) x
    WHERE NULLIF(trim(x->>'Carnet'), '') IS NOT NULL
      AND NULLIF(trim(x->>'Nombre'), '') IS NOT NULL
      AND NULLIF(trim(x->>'Correo'), '') IS NOT NULL;

    v_total := coalesce(array_length(v_incoming_carnets, 1), 0);

    -- Si no hay datos validos, retorna resumen en cero.
    IF v_total = 0 THEN
        RETURN jsonb_build_object(
            'total', 0, 'new', 0, 'updated', 0,
            'reactivated', 0, 'deactivated', 0,
            'carnet_migrated', 0, 'email_swapped', 0
        );
    END IF;

    -- Vista normalizada de las filas validas del padron entrante.
    DROP TABLE IF EXISTS tmp_incoming;
    CREATE TEMP TABLE tmp_incoming ON COMMIT DROP AS
    SELECT DISTINCT ON (lower(trim(x->>'Correo')))
        trim(x->>'Carnet')          AS carnet,
        lower(trim(x->>'Correo'))   AS email_lower
    FROM jsonb_array_elements(p_data) x
    WHERE NULLIF(trim(x->>'Carnet'), '') IS NOT NULL
      AND NULLIF(trim(x->>'Nombre'), '') IS NOT NULL
      AND NULLIF(trim(x->>'Correo'), '') IS NOT NULL;

    -- Paso A: migracion de identidad (carnet nuevo, mismo correo).
    -- students.email es UNIQUE, pero el upsert solo resuelve conflictos
    -- por carnet. Si el correo entrante pertenece a un carnet que ya no
    -- esta en el padron, es la misma persona con carnet reasignado: se
    -- actualiza el carnet en vez de intentar crear un registro duplicado,
    -- conservando el UUID y con el sus votos, tokens y auditoria.
    WITH migrated AS (
        UPDATE students s
        SET carnet = i.carnet,
            updated_at = NOW()
        FROM tmp_incoming i
        WHERE lower(s.email) = i.email_lower
          AND s.carnet <> i.carnet
          AND s.carnet <> ALL(v_incoming_carnets)
          AND NOT EXISTS (SELECT 1 FROM students t WHERE t.carnet = i.carnet)
        RETURNING s.id
    )
    SELECT count(*) INTO v_carnet_migrated FROM migrated;

    -- Paso B: liberacion de correos en transito.
    -- Colisiones restantes: el correo entrante pertenece a otro carnet
    -- que tambien viene en el padron (correos cruzados). Se libera con
    -- un valor temporal unico; el upsert siguiente asigna el definitivo.
    WITH swapped AS (
        UPDATE students s
        SET email = '__migrating__' || s.carnet || '__' || s.id::text,
            updated_at = NOW()
        WHERE EXISTS (
            SELECT 1 FROM tmp_incoming i
            WHERE lower(s.email) = i.email_lower
              AND s.carnet <> i.carnet
        )
        RETURNING s.id
    )
    SELECT count(*) INTO v_email_swapped FROM swapped;

    -- Cuenta estudiantes realmente nuevos (carnet inexistente en BD).
    -- Se calcula DESPUES del paso A: los carnets migrados ya existen.
    SELECT count(*) INTO v_new
    FROM unnest(v_incoming_carnets) c
    WHERE NOT EXISTS (SELECT 1 FROM students s WHERE s.carnet = c);

    -- Cuenta reactivados (carnet existente con is_active = false).
    SELECT count(*) INTO v_reactivated
    FROM unnest(v_incoming_carnets) c
    JOIN students s ON s.carnet = c
    WHERE s.is_active = false;

    -- Upsert de todos los estudiantes entrantes y reactivacion implicita.
    INSERT INTO students (carnet, full_name, email, sede, career, cedula, is_active)
    SELECT
        NULLIF(trim(x->>'Carnet'), ''),
        NULLIF(trim(x->>'Nombre'), ''),
        NULLIF(trim(x->>'Correo'), ''),
        COALESCE(NULLIF(trim(x->>'Sede'), ''), 'NO_ESPECIFICADO'),
        COALESCE(NULLIF(trim(x->>'Carrera'), ''), 'NO_ESPECIFICADO'),
        COALESCE(NULLIF(trim(x->>'Grado'), ''), 'NO_ESPECIFICADO'),
        true
    FROM jsonb_array_elements(p_data) x
    WHERE NULLIF(trim(x->>'Carnet'), '') IS NOT NULL
      AND NULLIF(trim(x->>'Nombre'), '') IS NOT NULL
      AND NULLIF(trim(x->>'Correo'), '') IS NOT NULL
    ON CONFLICT (carnet) DO UPDATE
    SET
        full_name = EXCLUDED.full_name,
        email = EXCLUDED.email,
        sede = CASE
                   WHEN EXCLUDED.sede = 'NO_ESPECIFICADO' THEN students.sede
                   ELSE EXCLUDED.sede
               END,
        career = CASE
                     WHEN EXCLUDED.career = 'NO_ESPECIFICADO' THEN students.career
                     ELSE EXCLUDED.career
                 END,
        cedula = CASE
                           WHEN EXCLUDED.cedula = 'NO_ESPECIFICADO' THEN students.cedula
                           ELSE EXCLUDED.cedula
                       END,
        is_active = true,
        updated_at = NOW();

    -- Actualizados = total - nuevos - reactivados.
    -- Corresponde a registros existentes que ya estaban activos.
    v_updated := v_total - v_new - v_reactivated;

    -- Desactiva estudiantes activos que no vienen en el padron importado.
    WITH deactivated AS (
        UPDATE students
        SET is_active = false, updated_at = NOW()
        WHERE is_active = true
          AND carnet != ALL(v_incoming_carnets)
        RETURNING id
    )
    SELECT count(*) INTO v_deactivated FROM deactivated;

    DROP TABLE IF EXISTS tmp_incoming;

    -- Registra una unica entrada de auditoria con el resumen global.
    INSERT INTO audit_logs (actor_carnet, action, resource_type, details, ip_address)
    VALUES (
        v_actor_carnet,
        'padron.import',
        'padron',
        jsonb_build_object(
            'total', v_total,
            'new', v_new,
            'updated', v_updated,
            'reactivated', v_reactivated,
            'deactivated', v_deactivated,
            'carnet_migrated', v_carnet_migrated,
            'email_swapped', v_email_swapped
        ),
        current_setting('app.client_ip', true)
    );

    RETURN jsonb_build_object(
        'total', v_total,
        'new', v_new,
        'updated', v_updated,
        'reactivated', v_reactivated,
        'deactivated', v_deactivated,
        'carnet_migrated', v_carnet_migrated,
        'email_swapped', v_email_swapped
    );
END;
$$;

-- ------------------------------------------------------------
-- 9) Barajar fisicamente la urna de una eleccion anonima
-- ------------------------------------------------------------
-- Motivo: aunque las marcas temporales esten truncadas, PostgreSQL escribe las
-- filas en orden. Cada voto inserta en votes y actualiza voting_tokens (que por
-- MVCC reescribe la fila al final de la tabla), asi que el ctid de ambas tablas
-- sigue el orden de votacion. Correlacionando por ranking de ctid se reconstruye
-- quien voto que, aunque ningun valor de columna los relacione.
--
-- Esta funcion reescribe las papeletas de la eleccion en orden fisico aleatorio,
-- lo que rompe esa correspondencia de forma definitiva. Es el equivalente a
-- agitar la urna antes del escrutinio. Se invoca desde un trigger al cerrar.
--
-- Conserva exactamente las mismas filas: mismos id y mismos valores. Solo cambia
-- el orden fisico. Es atomica e idempotente.
CREATE OR REPLACE FUNCTION fn_shuffle_election_votes(p_election_id UUID)
RETURNS INT
LANGUAGE plpgsql
SET search_path = public, pg_temp
AS $$
DECLARE
    v_rows votes[];
    v_count INT;
BEGIN
    SELECT array_agg(v ORDER BY random()) INTO v_rows
    FROM votes v
    WHERE v.election_id = p_election_id;

    IF v_rows IS NULL THEN
        RETURN 0;
    END IF;

    DELETE FROM votes WHERE election_id = p_election_id;

    INSERT INTO votes
    SELECT (unnest(v_rows)).*;

    GET DIAGNOSTICS v_count = ROW_COUNT;
    RETURN v_count;
END;
$$;

-- Disparador del barajado: solo elecciones anonimas y solo en la transicion
-- hacia CLOSED. Cubre por igual el cierre manual y el automatico por tiempo,
-- porque actua sobre la tabla y no sobre una ruta concreta del backend.
CREATE OR REPLACE FUNCTION fn_elections_shuffle_on_close()
RETURNS TRIGGER
LANGUAGE plpgsql
SET search_path = public, pg_temp
AS $$
BEGIN
    IF NEW.is_anonymous
       AND NEW.status = 'CLOSED'
       AND OLD.status IS DISTINCT FROM 'CLOSED' THEN
        PERFORM fn_shuffle_election_votes(NEW.id);
    END IF;

    RETURN NEW;
END;
$$;

-- ============================================
-- BORRADO DE DATOS DE POSTULACIONES
-- ============================================
-- Borra adjuntos y datos personales. Quedan el estado, el puesto y la resolucion del Tribunal.
CREATE OR REPLACE FUNCTION fn_erase_application_data(p_ids UUID[])
RETURNS VOID
LANGUAGE plpgsql
SET search_path = public, pg_temp
AS $$
BEGIN
  DELETE FROM application_files WHERE application_id = ANY(p_ids);

  UPDATE applications
  SET last_name_1 = NULL, last_name_2 = NULL, first_name = NULL, email = NULL,
      national_id = NULL, carnet = NULL, phone = NULL, sede = NULL, career = NULL,
      data_erased_at = now()
  WHERE id = ANY(p_ids);
END;
$$;

-- El plazo tambien se muestra al estudiante: findMyApplicationsData en postulacionRepository.ts
-- y el aviso de privacidad del frontend. Si cambia aqui, cambia alla.
CREATE OR REPLACE FUNCTION fn_purge_expired_applications()
RETURNS INT
LANGUAGE plpgsql
SET search_path = public, pg_temp
AS $$
DECLARE
  v_ids UUID[];
BEGIN
  SELECT array_agg(a.id) INTO v_ids
  FROM applications a
  JOIN application_forms f ON f.id = a.form_id
  WHERE f.end_time + interval '6 months' <= now()
    AND (a.data_erased_at IS NULL
         OR EXISTS (SELECT 1 FROM application_files x WHERE x.application_id = a.id));

  IF v_ids IS NULL THEN RETURN 0; END IF;

  PERFORM fn_erase_application_data(v_ids);
  INSERT INTO audit_logs (action, resource_type, details)
  VALUES ('application.expire', 'application', jsonb_build_object('count', cardinality(v_ids)));
  RETURN cardinality(v_ids);
END;
$$;

-- PostgREST publica las funciones de public: solo el backend y el cron deben poder llamarlas.
REVOKE ALL ON FUNCTION fn_erase_application_data(UUID[]), fn_purge_expired_applications() FROM PUBLIC;
DO $$
DECLARE
  v_role TEXT;
BEGIN
  FOR v_role IN SELECT rolname FROM pg_roles WHERE rolname IN ('anon', 'authenticated') LOOP
    EXECUTE format(
      'REVOKE ALL ON FUNCTION fn_erase_application_data(UUID[]), fn_purge_expired_applications() FROM %I',
      v_role);
  END LOOP;

  -- El Postgres local no trae pg_cron; en Supabase si.
  IF EXISTS (SELECT 1 FROM pg_available_extensions WHERE name = 'pg_cron') THEN
    CREATE EXTENSION IF NOT EXISTS pg_cron WITH SCHEMA pg_catalog;
    PERFORM cron.schedule(
      'borrar-postulaciones-vencidas', '0 9 * * *', 'SELECT public.fn_purge_expired_applications()');
  ELSE
    RAISE NOTICE 'pg_cron no esta disponible: fn_purge_expired_applications() no queda programada';
  END IF;
END;
$$;
