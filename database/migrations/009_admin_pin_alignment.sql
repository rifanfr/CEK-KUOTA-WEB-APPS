BEGIN;

CREATE OR REPLACE FUNCTION public.get_supervisor_pin_status()
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog
AS $$
DECLARE
  v_raw_claims pg_catalog.text;
  v_jwt_claims pg_catalog.jsonb;
  v_jwt_role   pg_catalog.text;
  v_app_role   pg_catalog.text;
  v_actor      pg_catalog.text;
  v_exists     pg_catalog.bool;
BEGIN
  v_raw_claims := NULLIF(pg_catalog.current_setting('request.jwt.claims', true), '');
  IF v_raw_claims IS NULL THEN
    RAISE EXCEPTION 'UNAUTHORIZED: Sesi login wajib disertakan' USING ERRCODE = '42501';
  END IF;

  v_jwt_claims := v_raw_claims::pg_catalog.jsonb;
  v_jwt_role   := COALESCE(
    NULLIF(pg_catalog.current_setting('request.jwt.claim.role', true), ''),
    v_jwt_claims ->> 'role',
    ''
  );
  IF v_jwt_role IS DISTINCT FROM 'authenticated' THEN
    RAISE EXCEPTION 'UNAUTHORIZED: Sesi login wajib disertakan' USING ERRCODE = '42501';
  END IF;

  v_actor    := private_internal.assert_server_actor(v_jwt_claims);
  v_app_role := COALESCE(v_jwt_claims #>> '{app_metadata,role}', '');
  IF v_app_role NOT IN ('cashier', 'warehouse_admin', 'admin') THEN
    SELECT COALESCE(raw_app_meta_data ->> 'role', '')
    INTO v_app_role
    FROM auth.users
    WHERE id = v_actor::pg_catalog.uuid;
  END IF;

  IF v_app_role NOT IN ('cashier', 'warehouse_admin', 'admin') THEN
    RAISE EXCEPTION 'FORBIDDEN: Role tidak berwenang' USING ERRCODE = '42501';
  END IF;

  SELECT EXISTS(SELECT 1 FROM private_internal.supervisor_pin_config WHERE id = 1)
  INTO v_exists;

  RETURN pg_catalog.jsonb_build_object('configured', v_exists);
END;
$$;

REVOKE ALL ON FUNCTION public.get_supervisor_pin_status()
  FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.get_supervisor_pin_status()
  TO postgres, authenticated;

CREATE OR REPLACE FUNCTION public.set_supervisor_pin(
  p_new_pin     TEXT,
  p_current_pin TEXT DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog
AS $$
DECLARE
  v_raw_claims    pg_catalog.text;
  v_jwt_claims    pg_catalog.jsonb;
  v_jwt_role      pg_catalog.text;
  v_app_role      pg_catalog.text;
  v_actor         pg_catalog.text;
  v_clean_new     pg_catalog.text;
  v_clean_cur     pg_catalog.text;
  v_existing_hash pg_catalog.text;
BEGIN
  v_raw_claims := NULLIF(pg_catalog.current_setting('request.jwt.claims', true), '');
  IF v_raw_claims IS NULL THEN
    RAISE EXCEPTION 'UNAUTHORIZED: Sesi login wajib disertakan' USING ERRCODE = '42501';
  END IF;

  v_jwt_claims := v_raw_claims::pg_catalog.jsonb;
  v_jwt_role   := COALESCE(
    NULLIF(pg_catalog.current_setting('request.jwt.claim.role', true), ''),
    v_jwt_claims ->> 'role',
    ''
  );
  IF v_jwt_role IS DISTINCT FROM 'authenticated' THEN
    RAISE EXCEPTION 'UNAUTHORIZED: Sesi login wajib disertakan' USING ERRCODE = '42501';
  END IF;

  v_actor    := private_internal.assert_server_actor(v_jwt_claims);
  v_app_role := COALESCE(v_jwt_claims #>> '{app_metadata,role}', '');
  IF v_app_role IS DISTINCT FROM 'admin' THEN
    SELECT COALESCE(raw_app_meta_data ->> 'role', '')
    INTO v_app_role
    FROM auth.users
    WHERE id = v_actor::pg_catalog.uuid;
  END IF;

  IF v_app_role IS DISTINCT FROM 'admin' THEN
    RAISE EXCEPTION 'FORBIDDEN: Hanya akun ber-role Admin yang berwenang mengatur PIN Admin'
      USING ERRCODE = '42501';
  END IF;

  v_clean_new := pg_catalog.btrim(COALESCE(p_new_pin, ''));
  IF NOT (v_clean_new ~ '^[0-9]{4,8}$') THEN
    RAISE EXCEPTION 'VALIDATION_ERROR: PIN Admin baru harus berupa 4 hingga 8 digit angka'
      USING ERRCODE = 'P0006';
  END IF;

  SELECT pin_hash INTO v_existing_hash
  FROM private_internal.supervisor_pin_config
  WHERE id = 1;

  v_clean_cur := pg_catalog.btrim(COALESCE(p_current_pin, ''));
  IF v_existing_hash IS NOT NULL AND v_clean_cur <> '' THEN
    IF extensions.crypt(v_clean_cur, v_existing_hash) IS DISTINCT FROM v_existing_hash THEN
      RAISE EXCEPTION 'VALIDATION_ERROR: PIN Admin saat ini tidak cocok'
        USING ERRCODE = 'P0006';
    END IF;
  END IF;

  INSERT INTO private_internal.supervisor_pin_config (id, pin_hash, updated_at, updated_by)
  VALUES (1, extensions.crypt(v_clean_new, extensions.gen_salt('bf', 10)), pg_catalog.now(), v_actor)
  ON CONFLICT (id) DO UPDATE
  SET pin_hash   = EXCLUDED.pin_hash,
      updated_at = EXCLUDED.updated_at,
      updated_by = EXCLUDED.updated_by;

  RETURN pg_catalog.jsonb_build_object('status', 'OK', 'configured', true);
END;
$$;

REVOKE ALL ON FUNCTION public.set_supervisor_pin(TEXT, TEXT)
  FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.set_supervisor_pin(TEXT, TEXT)
  TO postgres, authenticated;

CREATE OR REPLACE FUNCTION public.verify_supervisor_pin(
  p_pin TEXT
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog
AS $$
DECLARE
  v_raw_claims pg_catalog.text;
  v_jwt_claims pg_catalog.jsonb;
  v_jwt_role   pg_catalog.text;
  v_app_role   pg_catalog.text;
  v_actor      pg_catalog.text;
  v_bucket_key pg_catalog.text;
  v_hits       pg_catalog.int4 := 0;
  v_pin_hash   pg_catalog.text;
  v_clean_pin  pg_catalog.text;
BEGIN
  v_raw_claims := NULLIF(pg_catalog.current_setting('request.jwt.claims', true), '');
  IF v_raw_claims IS NULL THEN
    RAISE EXCEPTION 'UNAUTHORIZED: Sesi login wajib disertakan' USING ERRCODE = '42501';
  END IF;

  v_jwt_claims := v_raw_claims::pg_catalog.jsonb;
  v_jwt_role   := COALESCE(
    NULLIF(pg_catalog.current_setting('request.jwt.claim.role', true), ''),
    v_jwt_claims ->> 'role',
    ''
  );
  IF v_jwt_role IS DISTINCT FROM 'authenticated' THEN
    RAISE EXCEPTION 'UNAUTHORIZED: Sesi login wajib disertakan' USING ERRCODE = '42501';
  END IF;

  v_actor    := private_internal.assert_server_actor(v_jwt_claims);
  v_app_role := COALESCE(v_jwt_claims #>> '{app_metadata,role}', '');
  IF v_app_role NOT IN ('cashier', 'warehouse_admin', 'admin') THEN
    SELECT COALESCE(raw_app_meta_data ->> 'role', '')
    INTO v_app_role
    FROM auth.users
    WHERE id = v_actor::pg_catalog.uuid;
  END IF;

  IF v_app_role NOT IN ('cashier', 'warehouse_admin', 'admin') THEN
    RAISE EXCEPTION 'FORBIDDEN: Role tidak berwenang' USING ERRCODE = '42501';
  END IF;

  v_bucket_key := 'pin:' || v_actor;

  SELECT hit_count INTO v_hits
  FROM public.kiosk_rate_limits
  WHERE bucket_key = v_bucket_key
    AND window_started_at >= (pg_catalog.clock_timestamp() - INTERVAL '60 seconds');

  IF COALESCE(v_hits, 0) >= 5 THEN
    RETURN pg_catalog.jsonb_build_object(
      'ok', false,
      'code', 'RATE_LIMITED',
      'retry_after_seconds', 60,
      'message', 'Terlalu banyak percobaan PIN salah. Coba lagi dalam 60 detik.'
    );
  END IF;

  SELECT pin_hash INTO v_pin_hash
  FROM private_internal.supervisor_pin_config
  WHERE id = 1;

  IF v_pin_hash IS NULL THEN
    RETURN pg_catalog.jsonb_build_object(
      'ok', false,
      'code', 'PIN_NOT_CONFIGURED',
      'message', 'PIN Admin belum diatur di server.'
    );
  END IF;

  v_clean_pin := pg_catalog.btrim(COALESCE(p_pin, ''));
  IF v_clean_pin = '' OR pg_catalog.length(v_clean_pin) > 32
     OR extensions.crypt(v_clean_pin, v_pin_hash) IS DISTINCT FROM v_pin_hash THEN
    INSERT INTO public.kiosk_rate_limits (bucket_key, window_started_at, hit_count)
    VALUES (v_bucket_key, pg_catalog.clock_timestamp(), 1)
    ON CONFLICT (bucket_key) DO UPDATE
    SET hit_count = CASE
          WHEN public.kiosk_rate_limits.window_started_at < (pg_catalog.clock_timestamp() - INTERVAL '60 seconds') THEN 1
          ELSE public.kiosk_rate_limits.hit_count + 1
        END,
        window_started_at = CASE
          WHEN public.kiosk_rate_limits.window_started_at < (pg_catalog.clock_timestamp() - INTERVAL '60 seconds') THEN pg_catalog.clock_timestamp()
          ELSE public.kiosk_rate_limits.window_started_at
        END;

    RETURN pg_catalog.jsonb_build_object(
      'ok', false,
      'code', 'INVALID_PIN',
      'message', 'PIN Admin salah.'
    );
  END IF;

  DELETE FROM public.kiosk_rate_limits WHERE bucket_key = v_bucket_key;

  RETURN pg_catalog.jsonb_build_object('ok', true);
END;
$$;

REVOKE ALL ON FUNCTION public.verify_supervisor_pin(TEXT)
  FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.verify_supervisor_pin(TEXT)
  TO postgres, authenticated;

COMMIT;

NOTIFY pgrst, 'reload schema';