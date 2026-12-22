-- =========================================================
-- MIGRACION: CONSENTIMIENTO Y BORRADO DE DATOS DE POSTULACIONES
--
--   1. Guarda que version del aviso de privacidad acepto el postulante y cuando.
--   2. Estado WITHDRAWN: el estudiante retiro su autorizacion. La fila se conserva sin datos
--      personales; si se borrara, alguien denegado podria volver a postularse.
--   3. Borra solos los datos 6 meses despues del cierre de la convocatoria.
--
-- Va ANTES que el backend. Idempotente: se puede correr varias veces sin romper nada.
-- =========================================================
ALTER TYPE application_status ADD VALUE IF NOT EXISTS 'WITHDRAWN';

ALTER TABLE applications
  ADD COLUMN IF NOT EXISTS consent_version SMALLINT,
  ADD COLUMN IF NOT EXISTS consent_at      TIMESTAMPTZ,
  ADD COLUMN IF NOT EXISTS data_erased_at  TIMESTAMPTZ;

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
