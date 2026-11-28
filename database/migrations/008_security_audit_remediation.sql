-- =============================================================================
-- MIGRATION 008: SECURITY AUDIT REMEDIATION & SERVER-SIDE SUPERVISOR PIN
-- =============================================================================

BEGIN;

-- 1. Pembersihan defensif terhadap sisa objek lama dari skrip awal
DROP FUNCTION IF EXISTS public.cancel_log_with_supervisor_pin(TEXT, TEXT);
DROP POLICY IF EXISTS "Allow anon delete logs" ON public.logs;
DROP POLICY IF EXISTS "Allow anon update logs" ON public.logs;
DROP POLICY IF EXISTS "Allow anon insert logs" ON public.logs;
DROP POLICY IF EXISTS "Allow anon read logs" ON public.logs;
DROP POLICY IF EXISTS "Allow anon all warehouse" ON public.warehouse_logs;
DROP POLICY IF EXISTS "Allow anon read audit" ON public.transaction_audit_trail;

ALTER TABLE IF EXISTS public.logs ENABLE ROW LEVEL SECURITY;
ALTER TABLE IF EXISTS public.warehouse_logs ENABLE ROW LEVEL SECURITY;
ALTER TABLE IF EXISTS public.customers ENABLE ROW LEVEL SECURITY;
ALTER TABLE IF EXISTS public.transaction_audit_trail ENABLE ROW LEVEL SECURITY;

-- 2. Helper internal: strict server actor & sanitasi teks
CREATE SCHEMA IF NOT EXISTS private_internal;
REVOKE ALL ON SCHEMA private_internal FROM PUBLIC, anon, authenticated;
GRANT USAGE ON SCHEMA private_internal TO postgres, service_role;

CREATE OR REPLACE FUNCTION private_internal.assert_server_actor(
  p_jwt_claims JSONB
)
RETURNS TEXT
LANGUAGE plpgsql
STABLE
SET search_path = pg_catalog
AS $$
DECLARE
  v_sub pg_catalog.text;
BEGIN
  v_sub := NULLIF(COALESCE(
    NULLIF(pg_catalog.current_setting('request.jwt.claim.sub', true), ''),
    p_jwt_claims ->> 'sub'
  ), '');
  IF v_sub IS NULL OR v_sub !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' THEN
    RAISE EXCEPTION 'FORBIDDEN: JWT sub (auth.uid) wajib ada dan berformat UUID valid'
      USING ERRCODE = '42501';
  END IF;
  RETURN pg_catalog.lower(v_sub);
END;
$$;

REVOKE ALL ON FUNCTION private_internal.assert_server_actor(JSONB)
  FROM PUBLIC, anon, authenticated, service_role;

CREATE OR REPLACE FUNCTION private_internal.sanitize_person_text(
  p_raw TEXT,
  p_max_len INT DEFAULT 120
)
RETURNS TEXT
LANGUAGE plpgsql
IMMUTABLE
SET search_path = pg_catalog
AS $$
DECLARE
  v_clean pg_catalog.text;
BEGIN
  v_clean := pg_catalog.normalize(pg_catalog.btrim(COALESCE(p_raw, '')), 'NFC');
  v_clean := pg_catalog.regexp_replace(v_clean, '[<>"''`;/]|&#|--', '', 'g');
  v_clean := pg_catalog.regexp_replace(v_clean, '\s+', ' ', 'g');
  v_clean := pg_catalog.substr(v_clean, 1, p_max_len);
  RETURN pg_catalog.btrim(v_clean);
END;
$$;

REVOKE ALL ON FUNCTION private_internal.sanitize_person_text(TEXT, INT)
  FROM PUBLIC, anon, authenticated, service_role;

-- 3. Konfigurasi & Verifikasi PIN Supervisor Server-Side (AUTH-01)
CREATE TABLE IF NOT EXISTS private_internal.supervisor_pin_config (
  id         INT PRIMARY KEY DEFAULT 1 CHECK (id = 1),
  pin_hash   TEXT NOT NULL,
  updated_at TIMESTAMPTZ NOT NULL DEFAULT pg_catalog.now(),
  updated_by TEXT
);

ALTER TABLE private_internal.supervisor_pin_config ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE private_internal.supervisor_pin_config
  FROM PUBLIC, anon, authenticated, service_role;
GRANT ALL ON TABLE private_internal.supervisor_pin_config TO postgres;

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
  v_exists     pg_catalog.bool;
BEGIN
  v_raw_claims := NULLIF(pg_catalog.current_setting('request.jwt.claims', true), '');
  v_jwt_claims := v_raw_claims::pg_catalog.jsonb;
  v_jwt_role   := COALESCE(
    NULLIF(pg_catalog.current_setting('request.jwt.claim.role', true), ''),
    v_jwt_claims ->> 'role',
    ''
  );
  IF v_jwt_role IS DISTINCT FROM 'authenticated' THEN
    RAISE EXCEPTION 'UNAUTHORIZED: Sesi login wajib disertakan' USING ERRCODE = '42501';
  END IF;

  v_app_role := COALESCE(v_jwt_claims #>> '{app_metadata,role}', '');
  IF v_app_role NOT IN ('cashier', 'warehouse_admin', 'supervisor', 'admin') THEN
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
  v_jwt_claims := v_raw_claims::pg_catalog.jsonb;
  v_jwt_role   := COALESCE(
    NULLIF(pg_catalog.current_setting('request.jwt.claim.role', true), ''),
    v_jwt_claims ->> 'role',
    ''
  );
  IF v_jwt_role IS DISTINCT FROM 'authenticated' THEN
    RAISE EXCEPTION 'UNAUTHORIZED: Sesi login wajib disertakan' USING ERRCODE = '42501';
  END IF;

  v_app_role := COALESCE(v_jwt_claims #>> '{app_metadata,role}', '');
  IF v_app_role IS DISTINCT FROM 'admin' THEN
    RAISE EXCEPTION 'FORBIDDEN: Hanya admin yang berwenang mengatur PIN Supervisor'
      USING ERRCODE = '42501';
  END IF;

  v_actor := private_internal.assert_server_actor(v_jwt_claims);
  v_clean_new := pg_catalog.btrim(COALESCE(p_new_pin, ''));
  IF NOT (v_clean_new ~ '^[0-9]{4,8}$') THEN
    RAISE EXCEPTION 'VALIDATION_ERROR: PIN Supervisor baru harus berupa 4 hingga 8 digit angka'
      USING ERRCODE = 'P0006';
  END IF;

  SELECT pin_hash INTO v_existing_hash
  FROM private_internal.supervisor_pin_config
  WHERE id = 1;

  IF v_existing_hash IS NOT NULL THEN
    v_clean_cur := pg_catalog.btrim(COALESCE(p_current_pin, ''));
    IF v_clean_cur = '' OR extensions.crypt(v_clean_cur, v_existing_hash) IS DISTINCT FROM v_existing_hash THEN
      RAISE EXCEPTION 'FORBIDDEN: PIN Supervisor lama tidak cocok'
        USING ERRCODE = '42501';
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
  v_clean_pin  pg_catalog.text;
  v_pin_hash   pg_catalog.text;
BEGIN
  v_raw_claims := NULLIF(pg_catalog.current_setting('request.jwt.claims', true), '');
  v_jwt_claims := v_raw_claims::pg_catalog.jsonb;
  v_jwt_role   := COALESCE(
    NULLIF(pg_catalog.current_setting('request.jwt.claim.role', true), ''),
    v_jwt_claims ->> 'role',
    ''
  );
  IF v_jwt_role IS DISTINCT FROM 'authenticated' THEN
    RAISE EXCEPTION 'UNAUTHORIZED: Sesi login wajib disertakan' USING ERRCODE = '42501';
  END IF;

  v_app_role := COALESCE(v_jwt_claims #>> '{app_metadata,role}', '');
  IF v_app_role NOT IN ('cashier', 'warehouse_admin', 'supervisor', 'admin') THEN
    RAISE EXCEPTION 'FORBIDDEN: Role tidak berwenang' USING ERRCODE = '42501';
  END IF;

  v_actor      := private_internal.assert_server_actor(v_jwt_claims);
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
      'message', 'Terlalu banyak percobaan PIN salah. Tunggu 60 detik.'
    );
  END IF;

  SELECT pin_hash INTO v_pin_hash
  FROM private_internal.supervisor_pin_config
  WHERE id = 1;

  IF v_pin_hash IS NULL THEN
    RETURN pg_catalog.jsonb_build_object(
      'ok', false,
      'code', 'PIN_NOT_CONFIGURED',
      'message', 'PIN Supervisor belum diatur di server oleh Admin.'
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
      'message', 'PIN Supervisor salah.'
    );
  END IF;

  DELETE FROM public.kiosk_rate_limits WHERE bucket_key = v_bucket_key;

  RETURN pg_catalog.jsonb_build_object(
    'ok', true,
    'verified_at', pg_catalog.clock_timestamp()
  );
END;
$$;

REVOKE ALL ON FUNCTION public.verify_supervisor_pin(TEXT)
  FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.verify_supervisor_pin(TEXT)
  TO postgres, authenticated;

-- 4. Perbaikan Kiosk Public Lookup (F-04: tolak REPLACED, F-08: trusted proxy IP only)
CREATE OR REPLACE FUNCTION public.get_public_kiosk_quota(
  p_token TEXT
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
  v_headers_raw   pg_catalog.text;
  v_headers       pg_catalog.jsonb := '{}'::pg_catalog.jsonb;
  v_client_ip     pg_catalog.text := 'unknown';
  v_clean_token   pg_catalog.text;
  v_token_hash    pg_catalog.text;
  v_bucket_ip     pg_catalog.text;
  v_hits_ip       pg_catalog.int4;
  v_tok           RECORD;
  v_today_wib     pg_catalog.date;
  v_window_start  pg_catalog.date;
  v_used_beras    pg_catalog.int4 := 0;
  v_used_gas      pg_catalog.int4 := 0;
  v_oldest_beras  pg_catalog.date;
  v_oldest_gas    pg_catalog.date;
  v_rem_beras     pg_catalog.int4;
  v_rem_gas       pg_catalog.int4;
  v_rec_beras     pg_catalog.date;
  v_rec_gas       pg_catalog.date;
  v_days_beras    pg_catalog.int4;
  v_days_gas      pg_catalog.int4;
BEGIN
  v_raw_claims := NULLIF(pg_catalog.current_setting('request.jwt.claims', true), '');
  v_jwt_claims := v_raw_claims::pg_catalog.jsonb;
  v_jwt_role   := COALESCE(
    NULLIF(pg_catalog.current_setting('request.jwt.claim.role', true), ''),
    v_jwt_claims ->> 'role',
    ''
  );
  IF v_jwt_role IS DISTINCT FROM 'anon' THEN
    RAISE EXCEPTION 'FORBIDDEN: Public kiosk lookup permitted exclusively for anon role'
      USING ERRCODE = '42501';
  END IF;

  v_headers_raw := NULLIF(pg_catalog.current_setting('request.headers', true), '');
  IF v_headers_raw IS NOT NULL THEN
    BEGIN
      v_headers := v_headers_raw::pg_catalog.jsonb;
      v_client_ip := COALESCE(
        NULLIF(pg_catalog.btrim(v_headers ->> 'cf-connecting-ip'), ''),
        'anon-client'
      );
    EXCEPTION WHEN OTHERS THEN
      v_client_ip := 'anon-client';
    END;
  END IF;

  v_clean_token := pg_catalog.btrim(COALESCE(p_token, ''));
  v_bucket_ip   := 'ip:' || pg_catalog.encode(extensions.digest(v_client_ip::pg_catalog.text, 'sha256'::pg_catalog.text), 'hex');

  INSERT INTO public.kiosk_rate_limits (bucket_key, window_started_at, hit_count)
  VALUES (v_bucket_ip, pg_catalog.clock_timestamp(), 1)
  ON CONFLICT (bucket_key) DO UPDATE
  SET hit_count = CASE
        WHEN public.kiosk_rate_limits.window_started_at < (pg_catalog.clock_timestamp() - INTERVAL '60 seconds') THEN 1
        ELSE public.kiosk_rate_limits.hit_count + 1
      END,
      window_started_at = CASE
        WHEN public.kiosk_rate_limits.window_started_at < (pg_catalog.clock_timestamp() - INTERVAL '60 seconds') THEN pg_catalog.clock_timestamp()
        ELSE public.kiosk_rate_limits.window_started_at
      END
  RETURNING hit_count INTO v_hits_ip;

  IF v_hits_ip > 50 THEN
    RETURN pg_catalog.jsonb_build_object(
      'status', 'RATE_LIMITED',
      'code', '429',
      'retry_after_seconds', 60,
      'message', 'Terlalu banyak permintaan pengecekan. Silakan tunggu 1 menit sebelum mencoba kembali.'
    );
  END IF;

  IF NOT (v_clean_token ~ '^ktk_[0-9a-f]{32}$') THEN
    RETURN pg_catalog.jsonb_build_object(
      'status', 'ERR_INVALID_OR_UNAVAILABLE',
      'message', 'Token kartu kuota tidak valid atau tidak tersedia.'
    );
  END IF;

  v_token_hash := pg_catalog.encode(extensions.digest(v_clean_token::pg_catalog.text, 'sha256'::pg_catalog.text), 'hex');

  SELECT kt.no_kk, kt.status, kt.expires_at
  INTO v_tok
  FROM public.kiosk_tokens kt
  WHERE kt.token_hash = v_token_hash;

  IF NOT FOUND
     OR v_tok.status IS DISTINCT FROM 'ACTIVE'
     OR (v_tok.expires_at IS NOT NULL AND v_tok.expires_at <= pg_catalog.clock_timestamp()) THEN
    RETURN pg_catalog.jsonb_build_object(
      'status', 'ERR_INVALID_OR_UNAVAILABLE',
      'message', 'Token kartu kuota tidak valid atau tidak tersedia.'
    );
  END IF;

  v_today_wib    := (pg_catalog.timezone('Asia/Jakarta', pg_catalog.clock_timestamp()))::pg_catalog.date;
  v_window_start := v_today_wib - 30;

  SELECT
    COALESCE(SUM(l.qty_beras), 0)::pg_catalog.int4,
    MIN(CASE WHEN l.qty_beras > 0 THEN l.date ELSE NULL END),
    COALESCE(SUM(l.qty_gas), 0)::pg_catalog.int4,
    MIN(CASE WHEN l.qty_gas > 0 THEN l.date ELSE NULL END)
  INTO v_used_beras, v_oldest_beras, v_used_gas, v_oldest_gas
  FROM public.logs l
  WHERE l.no_kk = v_tok.no_kk
    AND l.status = 'COMPLETED'
    AND l.date > v_window_start
    AND l.date <= v_today_wib;

  v_rem_beras := GREATEST(0, 5 - v_used_beras);
  v_rem_gas   := GREATEST(0, 5 - v_used_gas);

  IF v_used_beras > 0 AND v_oldest_beras IS NOT NULL THEN
    v_rec_beras  := v_oldest_beras + 30;
    v_days_beras := GREATEST(1, (v_rec_beras - v_today_wib)::pg_catalog.int4);
  ELSE
    v_rec_beras  := NULL;
    v_days_beras := 30;
  END IF;

  IF v_used_gas > 0 AND v_oldest_gas IS NOT NULL THEN
    v_rec_gas  := v_oldest_gas + 30;
    v_days_gas := GREATEST(1, (v_rec_gas - v_today_wib)::pg_catalog.int4);
  ELSE
    v_rec_gas  := NULL;
    v_days_gas := 30;
  END IF;

  RETURN pg_catalog.jsonb_build_object(
    'status', 'OK',
    'token_status', v_tok.status,
    'cycle_days', 30,
    'reference_date', v_today_wib,
    'beras', pg_catalog.jsonb_build_object(
      'used', v_used_beras,
      'remaining', v_rem_beras,
      'max', 5,
      'days_left', v_days_beras,
      'recovery_date', v_rec_beras
    ),
    'gas', pg_catalog.jsonb_build_object(
      'used', v_used_gas,
      'remaining', v_rem_gas,
      'max', 5,
      'days_left', v_days_gas,
      'recovery_date', v_rec_gas
    )
  );
END;
$$;

REVOKE ALL ON FUNCTION public.get_public_kiosk_quota(TEXT)
  FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.get_public_kiosk_quota(TEXT)
  TO postgres, anon;

-- 5. Pruning bucket rate-limit kiosk (F-14)
CREATE OR REPLACE FUNCTION public.prune_kiosk_rate_limits(
  p_older_than INTERVAL DEFAULT INTERVAL '1 hour'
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
  v_deleted    pg_catalog.int4;
BEGIN
  v_raw_claims := NULLIF(pg_catalog.current_setting('request.jwt.claims', true), '');
  v_jwt_claims := v_raw_claims::pg_catalog.jsonb;
  v_jwt_role   := COALESCE(
    NULLIF(pg_catalog.current_setting('request.jwt.claim.role', true), ''),
    v_jwt_claims ->> 'role',
    ''
  );
  IF NOT (
    (SESSION_USER = 'authenticator' AND v_jwt_role = 'service_role')
    OR (SESSION_USER IN ('postgres', 'supabase_admin') AND v_raw_claims IS NULL)
  ) THEN
    RAISE EXCEPTION 'FORBIDDEN: Hanya service_role atau admin database yang dapat melakukan pruning rate limit'
      USING ERRCODE = '42501';
  END IF;

  DELETE FROM public.kiosk_rate_limits
  WHERE window_started_at < (pg_catalog.clock_timestamp() - p_older_than);
  GET DIAGNOSTICS v_deleted = ROW_COUNT;

  RETURN pg_catalog.jsonb_build_object('status', 'OK', 'rows_deleted', v_deleted);
END;
$$;

REVOKE ALL ON FUNCTION public.prune_kiosk_rate_limits(INTERVAL)
  FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.prune_kiosk_rate_limits(INTERVAL)
  TO postgres, service_role;
-- 7. RPC Mutasi Gudang (Hardened)
CREATE OR REPLACE FUNCTION public.process_warehouse_mutation(
  p_request_id          TEXT,
  p_date                DATE,
  p_type                TEXT,
  p_item                TEXT,
  p_qty                 INT,
  p_ref                 TEXT DEFAULT '',
  p_operator_id         TEXT DEFAULT NULL,
  p_custom_mutation_id  TEXT DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog
AS $$
DECLARE
  v_clean_type      pg_catalog.text;
  v_clean_item      pg_catalog.text;
  v_wh_id           pg_catalog.text;
  v_existing_wh     RECORD;
  v_stock_available pg_catalog.int4 := 0;
  v_actor           pg_catalog.text;
  v_op_email        pg_catalog.text;
  v_op_role         pg_catalog.text;
  v_raw_claims      pg_catalog.text;
  v_jwt_claims      pg_catalog.jsonb;
  v_jwt_role        pg_catalog.text;
  v_jwt_sub         pg_catalog.text;
  v_app_role        pg_catalog.text;
  v_today_wib       pg_catalog.date;
BEGIN
  -- 1. Server-side JWT authorization without auth.role()
  v_raw_claims := NULLIF(pg_catalog.current_setting('request.jwt.claims', true), '');
  v_jwt_claims := v_raw_claims::pg_catalog.jsonb;
  v_jwt_role   := COALESCE(
    NULLIF(pg_catalog.current_setting('request.jwt.claim.role', true), ''),
    v_jwt_claims ->> 'role',
    ''
  );
  IF v_jwt_role IS DISTINCT FROM 'authenticated' THEN
    RAISE EXCEPTION 'UNAUTHORIZED: Mutasi gudang mewajibkan sesi login petugas resmi'
      USING ERRCODE = '42501';
  END IF;

  v_app_role := COALESCE(v_jwt_claims #>> '{app_metadata,role}', '');
  IF v_app_role NOT IN ('supervisor', 'warehouse_admin', 'admin') THEN
    RAISE EXCEPTION 'FORBIDDEN: Pengguna dengan role "%" tidak berwenang mengelola mutasi gudang fisik', v_app_role
      USING ERRCODE = '42501';
  END IF;

  -- 2. Parameter validation
  IF NOT (pg_catalog.btrim(COALESCE(p_request_id, '')) ~ '^[A-Za-z0-9._:-]{1,64}$') THEN
    RAISE EXCEPTION 'VALIDATION_ERROR: Format request_id mutasi gudang tidak valid (wajib 1-64 karakter alfanumerik/._:-)'
      USING ERRCODE = 'P0005';
  END IF;

  IF p_qty IS NULL OR p_qty <= 0 THEN
    RAISE EXCEPTION 'VALIDATION_ERROR: Kuantitas mutasi harus berupa bilangan bulat positif (> 0)'
      USING ERRCODE = 'P0007';
  END IF;

  IF p_qty > 100000 THEN
    RAISE EXCEPTION 'VALIDATION_ERROR: Kuantitas mutasi melebihi batas maksimum (100.000)'
      USING ERRCODE = 'P0007';
  END IF;

  IF p_date IS NULL THEN
    RAISE EXCEPTION 'VALIDATION_ERROR: Tanggal mutasi tidak boleh NULL'
      USING ERRCODE = 'P0006';
  END IF;

  v_today_wib := (pg_catalog.now() AT TIME ZONE 'Asia/Jakarta')::pg_catalog.date;
  IF p_date > v_today_wib THEN
    RAISE EXCEPTION 'VALIDATION_ERROR: Tanggal mutasi (%) tidak boleh melebihi hari ini WIB (%)', p_date, v_today_wib
      USING ERRCODE = 'P0006';
  END IF;

  IF v_app_role <> 'admin' AND p_date < (v_today_wib - INTERVAL '7 days')::pg_catalog.date THEN
    RAISE EXCEPTION 'VALIDATION_ERROR: Backdate mutasi maksimal 7 hari dari hari ini WIB (%)', v_today_wib
      USING ERRCODE = 'P0006';
  END IF;

  IF p_custom_mutation_id IS NOT NULL AND pg_catalog.btrim(p_custom_mutation_id) <> ''
     AND NOT (pg_catalog.btrim(p_custom_mutation_id) ~ '^[A-Za-z0-9._:-]{1,64}$') THEN
    RAISE EXCEPTION 'VALIDATION_ERROR: Format Custom Mutation ID tidak valid (maks 64 karakter alfanumerik/._:-)'
      USING ERRCODE = 'P0006';
  END IF;

  v_clean_type := pg_catalog.upper(pg_catalog.btrim(COALESCE(p_type, '')));
  IF v_clean_type NOT IN ('INITIAL-STOCK', 'GR', 'GI-MANUAL') THEN
    IF v_clean_type IN ('GR-BATAL', 'GR-REFUND') THEN
      RAISE EXCEPTION 'UNAUTHORIZED_MUTATION_TYPE: Tipe mutasi "%" hanya dapat diproses melalui RPC refund/batal khusus berreferensi transaksi asal', v_clean_type
        USING ERRCODE = 'P0010';
    ELSIF v_clean_type IN ('GI-WARGA', 'GI-PELANGGAN') THEN
      RAISE EXCEPTION 'UNAUTHORIZED_MUTATION_TYPE: Tipe mutasi "%" hanya dapat dibukukan melalui RPC penyaluran kuota warga (process_quota_dispense)', v_clean_type
        USING ERRCODE = 'P0010';
    ELSE
      RAISE EXCEPTION 'UNAUTHORIZED_MUTATION_TYPE: Tipe mutasi gudang "%" tidak diizinkan. Hanya INITIAL-STOCK, GR, dan GI-MANUAL yang didukung', v_clean_type
        USING ERRCODE = 'P0010';
    END IF;
  END IF;

  v_clean_item := pg_catalog.lower(pg_catalog.btrim(COALESCE(p_item, '')));
  IF v_clean_item NOT IN ('beras', 'gas') THEN
    RAISE EXCEPTION 'VALIDATION_ERROR: Komoditas "%" tidak valid (harus beras atau gas)', v_clean_item
      USING ERRCODE = 'P0006';
  END IF;

  -- 3. Lock Request ID
  PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended('WH_REQ:' || pg_catalog.btrim(p_request_id), 0));

  -- 4. Idempotency check
  SELECT id, request_id, operator_id, operator_email, operator_role,
         date, type, item, qty, ref, created_at
  INTO v_existing_wh
  FROM public.warehouse_logs
  WHERE request_id = p_request_id;

  IF FOUND THEN
    IF v_existing_wh.type <> v_clean_type OR
       v_existing_wh.item <> v_clean_item OR
       v_existing_wh.qty <> p_qty OR
       v_existing_wh.date <> p_date THEN
      RAISE EXCEPTION 'IDEMPOTENCY_CONFLICT: request_id "%" sudah terpakai dengan payload mutasi berbeda', p_request_id
        USING ERRCODE = 'P0009';
    END IF;

    RETURN pg_catalog.jsonb_build_object(
      'status', 'SUCCESS',
      'is_idempotent_replay', true,
      'message', 'Mutasi gudang sudah tercatat sebelumnya (idempotent replay)',
      'warehouse_log', pg_catalog.to_jsonb(v_existing_wh)
    );
  END IF;

  -- 5. Lock warehouse commodity
  PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended('STOCK:' || pg_catalog.upper(v_clean_item), 0));

  -- 6. INITIAL-STOCK gatekeeper
  IF v_clean_type = 'INITIAL-STOCK' THEN
    IF EXISTS (
      SELECT 1 FROM public.warehouse_logs
      WHERE item = v_clean_item AND type = 'INITIAL-STOCK' AND (is_void IS NOT TRUE)
    ) THEN
      RAISE EXCEPTION 'INITIAL_STOCK_LOCKED: Saldo awal untuk komoditas % sudah pernah didaftarkan. Penambahan stok fisik wajib menggunakan GR.',
        pg_catalog.upper(v_clean_item)
        USING ERRCODE = 'P0013';
    END IF;
  END IF;

  -- 7. GI-MANUAL deficit check
  IF v_clean_type = 'GI-MANUAL' THEN
    SELECT COALESCE(SUM(
      CASE
        WHEN type IN ('INITIAL-STOCK', 'GR', 'GR-BATAL', 'GR-REFUND') THEN qty
        WHEN type IN ('GI', 'GI-WARGA', 'GI-MANUAL', 'GI-PELANGGAN') THEN -qty
        ELSE 0
      END
    ), 0)
    INTO v_stock_available
    FROM public.warehouse_logs
    WHERE item = v_clean_item AND (is_void IS NOT TRUE);

    IF v_stock_available < p_qty THEN
      RAISE EXCEPTION 'STOCK_DEFICIT: Stok gudang % tidak mencukupi untuk GI-MANUAL (Tersedia: %, Diminta: %)',
        pg_catalog.upper(v_clean_item), v_stock_available, p_qty
        USING ERRCODE = CASE WHEN v_clean_item = 'beras' THEN 'P0003' ELSE 'P0004' END;
    END IF;
  END IF;

  -- 8. Actor (UID, role, email) & mutation ID
  v_jwt_sub := NULLIF(COALESCE(
    NULLIF(pg_catalog.current_setting('request.jwt.claim.sub', true), ''),
    v_jwt_claims ->> 'sub'
  ), '');
  v_actor   := private_internal.assert_server_actor(v_jwt_claims);
  v_op_role := NULLIF(pg_catalog.btrim(v_app_role), '');
  SELECT pg_catalog.lower(pg_catalog.btrim(u.email))
  INTO v_op_email
  FROM auth.users u
  WHERE u.id = v_actor::pg_catalog.uuid;
  v_op_email := NULLIF(v_op_email, '');

  v_wh_id := COALESCE(
    NULLIF(pg_catalog.btrim(p_custom_mutation_id), ''),
    'WH-' || (CASE WHEN v_clean_type = 'INITIAL-STOCK' THEN 'INIT' ELSE v_clean_type END) || '-' ||
      pg_catalog.upper(pg_catalog.substr(pg_catalog.md5(pg_catalog.random()::pg_catalog.text || pg_catalog.clock_timestamp()::pg_catalog.text), 1, 8))
  );

  -- 9. Atomic insert
  INSERT INTO public.warehouse_logs (
    id, request_id, operator_id, operator_email, operator_role,
    date, type, item, qty, ref, log_id, is_void
  ) VALUES (
    v_wh_id,
    p_request_id,
    v_actor, v_op_email, v_op_role,
    p_date,
    v_clean_type,
    v_clean_item,
    p_qty,
    pg_catalog.normalize(pg_catalog.btrim(COALESCE(p_ref, '')), 'NFC'),
    NULL,
    false
  );

  RETURN pg_catalog.jsonb_build_object(
    'status', 'SUCCESS',
    'is_idempotent_replay', false,
    'message', 'Mutasi gudang berhasil dibukukan secara atomik',
    'warehouse_log', pg_catalog.jsonb_build_object(
      'id', v_wh_id,
      'request_id', p_request_id,
      'operator_id', v_actor,
      'operator_email', v_op_email,
      'operator_role', v_op_role,
      'date', p_date,
      'type', v_clean_type,
      'item', v_clean_item,
      'qty', p_qty,
      'ref', pg_catalog.normalize(pg_catalog.btrim(COALESCE(p_ref, '')), 'NFC'),
      'created_at', pg_catalog.clock_timestamp()
    )
  );
END;
$$;

REVOKE ALL ON FUNCTION public.process_warehouse_mutation(
  TEXT, DATE, TEXT, TEXT, INT, TEXT, TEXT, TEXT
) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.process_warehouse_mutation(
  TEXT, DATE, TEXT, TEXT, INT, TEXT, TEXT, TEXT
) TO postgres, authenticated;

-- 8. RPC Penyaluran Kuota (Hardened)
CREATE OR REPLACE FUNCTION public.process_quota_dispense(
  p_request_id     TEXT,
  p_no_kk          TEXT,
  p_nama           TEXT,
  p_member_id      TEXT,
  p_qty_beras      INT,
  p_qty_gas        INT,
  p_tx_date        DATE DEFAULT CURRENT_DATE,
  p_operator_id    TEXT DEFAULT NULL,
  p_custom_log_id  TEXT DEFAULT NULL,
  p_provinsi       TEXT DEFAULT '',
  p_kabupaten      TEXT DEFAULT '',
  p_kecamatan      TEXT DEFAULT '',
  p_desa           TEXT DEFAULT '',
  p_detail         TEXT DEFAULT ''
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog
AS $$
DECLARE
  v_clean_no_kk         pg_catalog.text;
  v_clean_nama          pg_catalog.text;
  v_clean_member_id     pg_catalog.text;
  v_clean_custom_log_id pg_catalog.text;
  v_today_wib           pg_catalog.date;
  v_log_id              pg_catalog.text;
  v_existing_log        RECORD;
  v_cust_check          RECORD;
  v_used_beras          pg_catalog.int4 := 0;
  v_used_gas            pg_catalog.int4 := 0;
  v_stock_beras         pg_catalog.int4 := 0;
  v_stock_gas           pg_catalog.int4 := 0;
  v_actor               pg_catalog.text;
  v_op_email            pg_catalog.text;
  v_op_role             pg_catalog.text;
  v_masked_kk           pg_catalog.text;
  v_total_pcs           pg_catalog.int4;
  v_raw_claims          pg_catalog.text;
  v_jwt_claims          pg_catalog.jsonb;
  v_jwt_role            pg_catalog.text;
  v_jwt_sub             pg_catalog.text;
  v_app_role            pg_catalog.text;
BEGIN
  -- Step 1: Server-side JWT authorization without auth.role()
  v_raw_claims := NULLIF(pg_catalog.current_setting('request.jwt.claims', true), '');
  v_jwt_claims := v_raw_claims::pg_catalog.jsonb;
  v_jwt_role   := COALESCE(
    NULLIF(pg_catalog.current_setting('request.jwt.claim.role', true), ''),
    v_jwt_claims ->> 'role',
    ''
  );
  IF v_jwt_role IS DISTINCT FROM 'authenticated' THEN
    RAISE EXCEPTION 'UNAUTHORIZED: Penyaluran kuota sembako mewajibkan sesi login petugas resmi'
      USING ERRCODE = '42501';
  END IF;

  v_app_role := COALESCE(v_jwt_claims #>> '{app_metadata,role}', '');
  IF v_app_role NOT IN ('cashier', 'supervisor', 'admin') THEN
    RAISE EXCEPTION 'FORBIDDEN: Pengguna dengan role "%" tidak berwenang menyalurkan kuota', v_app_role
      USING ERRCODE = '42501';
  END IF;

  -- Step 2: Explicit validation & business constraints
  IF NOT (pg_catalog.btrim(COALESCE(p_request_id, '')) ~ '^[A-Za-z0-9._:-]{1,64}$') THEN
    RAISE EXCEPTION 'VALIDATION_ERROR: Format request_id tidak valid (wajib 1-64 karakter alfanumerik/._:-)'
      USING ERRCODE = 'P0005';
  END IF;

  IF p_tx_date IS NULL THEN
    RAISE EXCEPTION 'VALIDATION_ERROR: Tanggal transaksi (p_tx_date) tidak boleh NULL'
      USING ERRCODE = 'P0006';
  END IF;

  -- Server-side WIB date guard against 30-day quota cycle bypass
  v_today_wib := (pg_catalog.now() AT TIME ZONE 'Asia/Jakarta')::pg_catalog.date;
  IF p_tx_date > v_today_wib THEN
    RAISE EXCEPTION 'VALIDATION_ERROR: Tanggal transaksi (%) tidak boleh melebihi tanggal hari ini WIB (%)',
      p_tx_date, v_today_wib
      USING ERRCODE = 'P0006';
  END IF;

  IF v_app_role <> 'admin' AND p_tx_date < (v_today_wib - INTERVAL '7 days')::pg_catalog.date THEN
    RAISE EXCEPTION 'VALIDATION_ERROR: Role "%" hanya diizinkan melakukan backdate maksimal 7 hari dari tanggal hari ini WIB (%)',
      v_app_role, v_today_wib
      USING ERRCODE = 'P0006';
  END IF;

  v_clean_nama := private_internal.sanitize_person_text(p_nama, 120);
  IF v_clean_nama = '' THEN
    RAISE EXCEPTION 'VALIDATION_ERROR: Nama warga (p_nama) wajib diisi dan tidak boleh kosong/NULL'
      USING ERRCODE = 'P0006';
  END IF;

  v_clean_member_id := pg_catalog.normalize(pg_catalog.btrim(COALESCE(p_member_id, '')), 'NFC');
  IF v_clean_member_id = '' THEN
    RAISE EXCEPTION 'VALIDATION_ERROR: Member ID (p_member_id) wajib diisi dan tidak boleh kosong/NULL'
      USING ERRCODE = 'P0006';
  END IF;
  IF NOT (v_clean_member_id ~ '^[A-Za-z0-9._:-]{1,64}$') THEN
    RAISE EXCEPTION 'VALIDATION_ERROR: Format Member ID (p_member_id) tidak valid (hanya alfanumerik, titik, garis bawah, titik dua, atau strip, maks. 64 karakter)'
      USING ERRCODE = 'P0006';
  END IF;

  v_clean_custom_log_id := pg_catalog.btrim(COALESCE(p_custom_log_id, ''));
  IF v_clean_custom_log_id <> '' AND NOT (v_clean_custom_log_id ~ '^[A-Za-z0-9._:-]{1,64}$') THEN
    RAISE EXCEPTION 'VALIDATION_ERROR: Format Custom Log ID (p_custom_log_id) tidak valid (hanya alfanumerik, titik, garis bawah, titik dua, atau strip, maks. 64 karakter)'
      USING ERRCODE = 'P0006';
  END IF;

  v_clean_no_kk := pg_catalog.regexp_replace(COALESCE(p_no_kk, ''), '\D', '', 'g');
  IF pg_catalog.length(v_clean_no_kk) <> 16 THEN
    RAISE EXCEPTION 'VALIDATION_ERROR: Nomor KK harus tepat 16 digit numerik (diterima: %)', p_no_kk
      USING ERRCODE = 'P0006';
  END IF;

  IF p_qty_beras IS NULL OR p_qty_gas IS NULL THEN
    RAISE EXCEPTION 'VALIDATION_ERROR: Kuantitas Beras dan Gas tidak boleh bernilai NULL'
      USING ERRCODE = 'P0007';
  END IF;

  IF p_qty_beras < 0 OR p_qty_beras > 5 THEN
    RAISE EXCEPTION 'VALIDATION_ERROR: Kuantitas Beras per transaksi harus antara 0 dan 5 (diterima: %)', p_qty_beras
      USING ERRCODE = 'P0007';
  END IF;

  IF p_qty_gas < 0 OR p_qty_gas > 5 THEN
    RAISE EXCEPTION 'VALIDATION_ERROR: Kuantitas Gas per transaksi harus antara 0 dan 5 (diterima: %)', p_qty_gas
      USING ERRCODE = 'P0007';
  END IF;

  v_total_pcs := p_qty_beras + p_qty_gas;
  IF v_total_pcs <= 0 THEN
    RAISE EXCEPTION 'VALIDATION_ERROR: Minimal pembelian per transaksi adalah 1 pcs'
      USING ERRCODE = 'P0008';
  END IF;

  -- Bind transaction-local request correlation for customer audit trigger
  PERFORM pg_catalog.set_config('app.current_request_id', pg_catalog.btrim(p_request_id), true);

  -- Step 3: Level 0 Lock (Request ID)
  PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended('REQ:' || pg_catalog.btrim(p_request_id), 0));

  -- Step 4: Idempotency detection
  SELECT id, request_id, operator_id, operator_email, operator_role,
         date, member_id, nama, no_kk, qty_beras, qty_gas, total_pcs, status, created_at
  INTO v_existing_log
  FROM public.logs
  WHERE request_id = p_request_id;

  IF FOUND THEN
    IF v_existing_log.no_kk IS DISTINCT FROM v_clean_no_kk OR
       v_existing_log.date IS DISTINCT FROM p_tx_date OR
       pg_catalog.normalize(COALESCE(v_existing_log.member_id, ''), 'NFC') IS DISTINCT FROM v_clean_member_id OR
       v_existing_log.qty_beras IS DISTINCT FROM p_qty_beras OR
       v_existing_log.qty_gas IS DISTINCT FROM p_qty_gas THEN
      RAISE EXCEPTION 'IDEMPOTENCY_CONFLICT: request_id "%" sudah digunakan dengan parameter payload berbeda', p_request_id
        USING ERRCODE = 'P0009';
    END IF;

    RETURN pg_catalog.jsonb_build_object(
      'status', 'SUCCESS',
      'is_idempotent_replay', true,
      'message', 'Transaksi sudah tercatat sebelumnya (idempotent replay)',
      'log', pg_catalog.to_jsonb(v_existing_log)
    );
  END IF;

  -- Step 5: Level 1 Lock (No KK)
  PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended('KK:' || v_clean_no_kk, 0));

  -- Step 6: Atomic customer check / auto-registration
  SELECT no_kk, member_id, nama INTO v_cust_check
  FROM public.customers
  WHERE no_kk = v_clean_no_kk
  FOR UPDATE;

  IF FOUND THEN
    IF pg_catalog.normalize(v_cust_check.nama, 'NFC') <> v_clean_nama OR
       pg_catalog.normalize(v_cust_check.member_id, 'NFC') <> v_clean_member_id THEN
      RAISE EXCEPTION 'CUSTOMER_CONFLICT: Identitas pemohon (Nama: %, Member: %) tidak cocok dengan data master terdaftar (Nama: %, Member: %). Perubahan data master membutuhkan prosedur otorisasi khusus.',
        v_clean_nama, v_clean_member_id, v_cust_check.nama, v_cust_check.member_id
        USING ERRCODE = 'P0014';
    END IF;
  ELSE
    INSERT INTO public.customers (
      no_kk, member_id, nama, provinsi, kabupaten, kecamatan, desa, detail
    ) VALUES (
      v_clean_no_kk, v_clean_member_id, v_clean_nama,
      private_internal.sanitize_person_text(p_provinsi, 80),
      private_internal.sanitize_person_text(p_kabupaten, 80),
      private_internal.sanitize_person_text(p_kecamatan, 80),
      private_internal.sanitize_person_text(p_desa, 80),
      private_internal.sanitize_person_text(p_detail, 160)
    );
  END IF;

  -- Step 7: Level 3 Locks (Ordered Stock: BERAS -> GAS)
  IF p_qty_beras > 0 THEN
    PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended('STOCK:BERAS', 0));
  END IF;
  IF p_qty_gas > 0 THEN
    PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended('STOCK:GAS', 0));
  END IF;

  -- Step 8: 30-day rolling quota check
  SELECT
    COALESCE(SUM(qty_beras), 0),
    COALESCE(SUM(qty_gas), 0)
  INTO v_used_beras, v_used_gas
  FROM public.logs
  WHERE no_kk = v_clean_no_kk
    AND status = 'COMPLETED'
    AND date > (p_tx_date - INTERVAL '30 days')
    AND date <= p_tx_date;

  IF (v_used_beras + p_qty_beras) > 5 THEN
    RAISE EXCEPTION 'QUOTA_LIMIT_EXCEEDED: Sisa kuota Beras tersisa %, permintaan % (Total akumulasi: % > 5 pcs / 30 hari)',
      (5 - v_used_beras), p_qty_beras, (v_used_beras + p_qty_beras)
      USING ERRCODE = 'P0001';
  END IF;

  IF (v_used_gas + p_qty_gas) > 5 THEN
    RAISE EXCEPTION 'QUOTA_LIMIT_EXCEEDED: Sisa kuota Gas tersisa %, permintaan % (Total akumulasi: % > 5 pcs / 30 hari)',
      (5 - v_used_gas), p_qty_gas, (v_used_gas + p_qty_gas)
      USING ERRCODE = 'P0002';
  END IF;

  -- Step 9: Warehouse balance check
  SELECT COALESCE(SUM(
    CASE
      WHEN type IN ('INITIAL-STOCK', 'GR', 'GR-BATAL', 'GR-REFUND') THEN qty
      WHEN type IN ('GI', 'GI-WARGA', 'GI-MANUAL', 'GI-PELANGGAN') THEN -qty
      ELSE 0
    END
  ), 0) INTO v_stock_beras
  FROM public.warehouse_logs WHERE item = 'beras' AND (is_void IS NOT TRUE);

  SELECT COALESCE(SUM(
    CASE
      WHEN type IN ('INITIAL-STOCK', 'GR', 'GR-BATAL', 'GR-REFUND') THEN qty
      WHEN type IN ('GI', 'GI-WARGA', 'GI-MANUAL', 'GI-PELANGGAN') THEN -qty
      ELSE 0
    END
  ), 0) INTO v_stock_gas
  FROM public.warehouse_logs WHERE item = 'gas' AND (is_void IS NOT TRUE);

  IF p_qty_beras > 0 AND v_stock_beras < p_qty_beras THEN
    RAISE EXCEPTION 'STOCK_DEFICIT: Stok gudang Beras tidak mencukupi (Tersedia: %, Dibutuhkan: %)',
      v_stock_beras, p_qty_beras
      USING ERRCODE = 'P0003';
  END IF;

  IF p_qty_gas > 0 AND v_stock_gas < p_qty_gas THEN
    RAISE EXCEPTION 'STOCK_DEFICIT: Stok gudang Gas tidak mencukupi (Tersedia: %, Dibutuhkan: %)',
      v_stock_gas, p_qty_gas
      USING ERRCODE = 'P0004';
  END IF;

  -- Step 10: ID & JWT actor attribution (server-verified sub, role, and email)
  v_log_id := COALESCE(
    NULLIF(v_clean_custom_log_id, ''),
    'LOG-' || pg_catalog.upper(pg_catalog.substr(pg_catalog.md5(pg_catalog.random()::pg_catalog.text || pg_catalog.clock_timestamp()::pg_catalog.text), 1, 8))
  );

  v_jwt_sub := NULLIF(COALESCE(
    NULLIF(pg_catalog.current_setting('request.jwt.claim.sub', true), ''),
    v_jwt_claims ->> 'sub'
  ), '');
  v_actor   := private_internal.assert_server_actor(v_jwt_claims);
  v_op_role := NULLIF(pg_catalog.btrim(v_app_role), '');
  SELECT pg_catalog.lower(pg_catalog.btrim(u.email))
  INTO v_op_email
  FROM auth.users u
  WHERE u.id = v_actor::pg_catalog.uuid;
  v_op_email := NULLIF(v_op_email, '');

  v_masked_kk := pg_catalog.substr(v_clean_no_kk, 1, 4) || ' •••• •••• ' || pg_catalog.substr(v_clean_no_kk, 13, 4);

  -- Step 11: Atomic insert into public.logs
  BEGIN
    INSERT INTO public.logs (
      id, request_id, operator_id, operator_email, operator_role,
      date, member_id, nama, no_kk, qty_beras, qty_gas, total_pcs, status
    ) VALUES (
      v_log_id, p_request_id, v_actor, v_op_email, v_op_role,
      p_tx_date, v_clean_member_id, v_clean_nama,
      v_clean_no_kk, p_qty_beras, p_qty_gas, v_total_pcs, 'COMPLETED'
    );
  EXCEPTION WHEN unique_violation THEN
    SELECT id, request_id, operator_id, operator_email, operator_role,
           date, member_id, nama, no_kk, qty_beras, qty_gas, total_pcs, status, created_at
    INTO v_existing_log
    FROM public.logs WHERE request_id = p_request_id;

    IF FOUND THEN
      IF v_existing_log.no_kk IS DISTINCT FROM v_clean_no_kk OR
         v_existing_log.date IS DISTINCT FROM p_tx_date OR
         pg_catalog.normalize(COALESCE(v_existing_log.member_id, ''), 'NFC') IS DISTINCT FROM v_clean_member_id OR
         v_existing_log.qty_beras IS DISTINCT FROM p_qty_beras OR
         v_existing_log.qty_gas IS DISTINCT FROM p_qty_gas THEN
        RAISE EXCEPTION 'IDEMPOTENCY_CONFLICT: request_id "%" sudah digunakan dengan parameter payload berbeda', p_request_id
          USING ERRCODE = 'P0009';
      END IF;

      RETURN pg_catalog.jsonb_build_object(
        'status', 'SUCCESS',
        'is_idempotent_replay', true,
        'message', 'Transaksi sudah tercatat sebelumnya (idempotent replay)',
        'log', pg_catalog.to_jsonb(v_existing_log)
      );
    ELSE
      RAISE;
    END IF;
  END;

  -- Step 12: Atomic insert into public.warehouse_logs
  IF p_qty_beras > 0 THEN
    INSERT INTO public.warehouse_logs (
      id, request_id, operator_id, operator_email, operator_role,
      date, type, item, qty, ref, log_id, is_void
    ) VALUES (
      'WH-GI-' || v_log_id || '-BERAS',
      'REQ-WH-BERAS-' || p_request_id,
      v_actor, v_op_email, v_op_role,
      p_tx_date, 'GI-WARGA', 'beras', p_qty_beras,
      v_clean_nama || ' (' || v_masked_kk || ')', v_log_id, false
    );
  END IF;

  IF p_qty_gas > 0 THEN
    INSERT INTO public.warehouse_logs (
      id, request_id, operator_id, operator_email, operator_role,
      date, type, item, qty, ref, log_id, is_void
    ) VALUES (
      'WH-GI-' || v_log_id || '-GAS',
      'REQ-WH-GAS-' || p_request_id,
      v_actor, v_op_email, v_op_role,
      p_tx_date, 'GI-WARGA', 'gas', p_qty_gas,
      v_clean_nama || ' (' || v_masked_kk || ')', v_log_id, false
    );
  END IF;

  -- Step 13: Success response (exact 003/005/006c contract preserved)
  RETURN pg_catalog.jsonb_build_object(
    'status', 'SUCCESS',
    'is_idempotent_replay', false,
    'message', 'Transaksi kuota dan mutasi stok berhasil diproses secara atomik',
    'log', pg_catalog.jsonb_build_object(
      'id', v_log_id,
      'request_id', p_request_id,
      'operator_id', v_actor,
      'operator_email', v_op_email,
      'operator_role', v_op_role,
      'date', p_tx_date,
      'member_id', v_clean_member_id,
      'nama', v_clean_nama,
      'no_kk', v_clean_no_kk,
      'qty_beras', p_qty_beras,
      'qty_gas', p_qty_gas,
      'total_pcs', v_total_pcs,
      'status', 'COMPLETED'
    ),
    'remaining_quota', pg_catalog.jsonb_build_object(
      'beras', 5 - (v_used_beras + p_qty_beras),
      'gas', 5 - (v_used_gas + p_qty_gas)
    ),
    'remaining_stock', pg_catalog.jsonb_build_object(
      'beras', v_stock_beras - p_qty_beras,
      'gas', v_stock_gas - p_qty_gas
    )
  );
END;
$$;

REVOKE ALL ON FUNCTION public.process_quota_dispense(
  TEXT, TEXT, TEXT, TEXT, INT, INT, DATE, TEXT, TEXT, TEXT, TEXT, TEXT, TEXT, TEXT
) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.process_quota_dispense(
  TEXT, TEXT, TEXT, TEXT, INT, INT, DATE, TEXT, TEXT, TEXT, TEXT, TEXT, TEXT, TEXT
) TO postgres, authenticated;

-- 9. RPC Registrasi Pelanggan (Hardened)
CREATE OR REPLACE FUNCTION public.register_customer(
  p_request_id     TEXT,
  p_no_kk          TEXT,
  p_member_id      TEXT,
  p_nama           TEXT,
  p_provinsi       TEXT DEFAULT '',
  p_kabupaten      TEXT DEFAULT '',
  p_kecamatan      TEXT DEFAULT '',
  p_desa           TEXT DEFAULT '',
  p_detail         TEXT DEFAULT ''
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog
AS $$
DECLARE
  v_clean_no_kk         pg_catalog.text;
  v_clean_nama          pg_catalog.text;
  v_clean_member_id     pg_catalog.text;
  v_v2_fingerprint      pg_catalog.text;
  v_v1_fingerprint      pg_catalog.text;
  v_existing_req        RECORD;
  v_existing_cust       RECORD;
  v_result              RECORD;
  v_actor               pg_catalog.text;
  v_raw_claims          pg_catalog.text;
  v_jwt_claims          pg_catalog.jsonb;
  v_jwt_role            pg_catalog.text;
  v_jwt_sub             pg_catalog.text;
  v_app_role            pg_catalog.text;
BEGIN
  -- 1. Server-side JWT authorization without auth.role()
  v_raw_claims := NULLIF(pg_catalog.current_setting('request.jwt.claims', true), '');
  v_jwt_claims := v_raw_claims::pg_catalog.jsonb;
  v_jwt_role   := COALESCE(
    NULLIF(pg_catalog.current_setting('request.jwt.claim.role', true), ''),
    v_jwt_claims ->> 'role',
    ''
  );
  IF v_jwt_role IS DISTINCT FROM 'authenticated' THEN
    RAISE EXCEPTION 'UNAUTHORIZED: Registrasi pelanggan mewajibkan sesi login petugas resmi'
      USING ERRCODE = '42501';
  END IF;

  v_app_role := COALESCE(v_jwt_claims #>> '{app_metadata,role}', '');
  IF v_app_role NOT IN ('cashier', 'supervisor', 'admin') THEN
    RAISE EXCEPTION 'FORBIDDEN: Pengguna dengan role "%" tidak berwenang mendaftarkan pelanggan', v_app_role
      USING ERRCODE = '42501';
  END IF;

  -- 2. Parameter validation
  IF NOT (pg_catalog.btrim(COALESCE(p_request_id, '')) ~ '^[A-Za-z0-9._:-]{1,64}$') THEN
    RAISE EXCEPTION 'VALIDATION_ERROR: Format request_id registrasi tidak valid (wajib 1-64 karakter alfanumerik/._:-)'
      USING ERRCODE = 'P0005';
  END IF;

  v_clean_no_kk := pg_catalog.regexp_replace(COALESCE(p_no_kk, ''), '\D', '', 'g');
  IF pg_catalog.length(v_clean_no_kk) <> 16 THEN
    RAISE EXCEPTION 'VALIDATION_ERROR: Nomor KK harus tepat 16 digit numerik (diterima: %)', p_no_kk
      USING ERRCODE = 'P0006';
  END IF;

  v_clean_nama := private_internal.sanitize_person_text(p_nama, 120);
  IF v_clean_nama = '' THEN
    RAISE EXCEPTION 'VALIDATION_ERROR: Nama pelanggan (p_nama) wajib diisi'
      USING ERRCODE = 'P0006';
  END IF;

  v_clean_member_id := pg_catalog.normalize(pg_catalog.btrim(COALESCE(p_member_id, '')), 'NFC');
  IF v_clean_member_id = '' THEN
    RAISE EXCEPTION 'VALIDATION_ERROR: Member ID (p_member_id) wajib diisi'
      USING ERRCODE = 'P0006';
  END IF;
  IF NOT (v_clean_member_id ~ '^[A-Za-z0-9._:-]{1,64}$') THEN
    RAISE EXCEPTION 'VALIDATION_ERROR: Format Member ID (p_member_id) tidak valid (hanya alfanumerik, titik, garis bawah, titik dua, atau strip, maks. 64 karakter)'
      USING ERRCODE = 'P0006';
  END IF;

  v_jwt_sub := NULLIF(COALESCE(
    NULLIF(pg_catalog.current_setting('request.jwt.claim.sub', true), ''),
    v_jwt_claims ->> 'sub'
  ), '');
  v_actor := private_internal.assert_server_actor(v_jwt_claims);

  -- 3. Compute canonical v2 fingerprint (+ v1 legacy compat solely for pre-005 existing ledger rows)
  v_v2_fingerprint := private_internal.calculate_canonical_fingerprint_v2(
    'REGISTER_CUSTOMER',
    pg_catalog.btrim(p_request_id),
    v_actor,
    pg_catalog.jsonb_build_object(
      'p_no_kk', v_clean_no_kk,
      'p_member_id', v_clean_member_id,
      'p_nama', v_clean_nama,
      'p_provinsi', p_provinsi,
      'p_kabupaten', p_kabupaten,
      'p_kecamatan', p_kecamatan,
      'p_desa', p_desa,
      'p_detail', p_detail
    )
  );

  v_v1_fingerprint := pg_catalog.encode(
    extensions.digest(
      (v_clean_no_kk || '|' || pg_catalog.btrim(COALESCE(p_member_id, '')) || '|' || pg_catalog.btrim(COALESCE(p_nama, '')) || '|' ||
       pg_catalog.btrim(COALESCE(p_provinsi, '')) || '|' || pg_catalog.btrim(COALESCE(p_kabupaten, '')) || '|' ||
       pg_catalog.btrim(COALESCE(p_kecamatan, '')) || '|' || pg_catalog.btrim(COALESCE(p_desa, '')) || '|' ||
       pg_catalog.btrim(COALESCE(p_detail, '')))::pg_catalog.text,
      'sha256'::pg_catalog.text
    ),
    'hex'
  );

  PERFORM pg_catalog.set_config('app.current_request_id', pg_catalog.btrim(p_request_id), true);

  -- 4. Lock Request ID
  PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended('CUST_REQ:' || pg_catalog.btrim(p_request_id), 0));

  -- 5. Idempotency ledger check
  SELECT request_id, no_kk, payload_fingerprint, customer_no_kk
  INTO v_existing_req
  FROM public.customer_registration_requests
  WHERE request_id = p_request_id;

  IF FOUND THEN
    IF v_existing_req.payload_fingerprint IN (v_v2_fingerprint, v_v1_fingerprint) THEN
      SELECT no_kk, member_id, nama, provinsi, kabupaten, kecamatan, desa, detail, created_at
      INTO v_existing_cust
      FROM public.customers
      WHERE no_kk = v_existing_req.customer_no_kk;

      RETURN pg_catalog.jsonb_build_object(
        'status', 'SUCCESS',
        'is_idempotent_replay', true,
        'message', 'Data pelanggan sudah tercatat sebelumnya (idempotent replay)',
        'customer', pg_catalog.to_jsonb(v_existing_cust)
      );
    ELSE
      RAISE EXCEPTION 'IDEMPOTENCY_CONFLICT: request_id "%" sudah terdaftar dengan rincian data pelanggan berbeda', p_request_id
        USING ERRCODE = 'P0009';
    END IF;
  END IF;

  -- 6. Lock No KK
  PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended('KK:' || v_clean_no_kk, 0));

  SELECT no_kk, member_id, nama, provinsi, kabupaten, kecamatan, desa, detail, created_at
  INTO v_existing_cust
  FROM public.customers
  WHERE no_kk = v_clean_no_kk
  FOR UPDATE;

  IF FOUND THEN
    IF pg_catalog.normalize(v_existing_cust.nama, 'NFC') <> v_clean_nama OR
       pg_catalog.normalize(v_existing_cust.member_id, 'NFC') <> v_clean_member_id THEN
      RAISE EXCEPTION 'CUSTOMER_CONFLICT: Nomor KK % sudah terdaftar atas nama "%" (Member: %). Perubahan profil memerlukan RPC otorisasi khusus.',
        v_clean_no_kk, v_existing_cust.nama, v_existing_cust.member_id
        USING ERRCODE = 'P0014';
    END IF;

    INSERT INTO public.customer_registration_requests (
      request_id, no_kk, payload_fingerprint, customer_no_kk, created_by
    ) VALUES (
      p_request_id, v_clean_no_kk, v_v2_fingerprint, v_clean_no_kk, v_actor
    ) ON CONFLICT (request_id) DO NOTHING;

    RETURN pg_catalog.jsonb_build_object(
      'status', 'SUCCESS',
      'is_idempotent_replay', true,
      'message', 'Data pelanggan identik sudah terdaftar di basis data master',
      'customer', pg_catalog.to_jsonb(v_existing_cust)
    );
  END IF;

  -- 7. Register new customer (atomic audit + deferred change feed attached)
  INSERT INTO public.customers (
    no_kk, member_id, nama, provinsi, kabupaten, kecamatan, desa, detail
  ) VALUES (
    v_clean_no_kk, v_clean_member_id, v_clean_nama,
    private_internal.sanitize_person_text(p_provinsi, 80),
    private_internal.sanitize_person_text(p_kabupaten, 80),
    private_internal.sanitize_person_text(p_kecamatan, 80),
    private_internal.sanitize_person_text(p_desa, 80),
    private_internal.sanitize_person_text(p_detail, 160)
  )
  RETURNING no_kk, member_id, nama, provinsi, kabupaten, kecamatan, desa, detail, created_at
  INTO v_result;

  -- 8. Write idempotency ledger
  INSERT INTO public.customer_registration_requests (
    request_id, no_kk, payload_fingerprint, customer_no_kk, created_by
  ) VALUES (
    p_request_id, v_clean_no_kk, v_v2_fingerprint, v_clean_no_kk, v_actor
  );

  RETURN pg_catalog.jsonb_build_object(
    'status', 'SUCCESS',
    'is_idempotent_replay', false,
    'message', 'Data Kartu Keluarga berhasil didaftarkan di master cloud',
    'customer', pg_catalog.to_jsonb(v_result)
  );
END;
$$;

REVOKE ALL ON FUNCTION public.register_customer(
  TEXT, TEXT, TEXT, TEXT, TEXT, TEXT, TEXT, TEXT, TEXT
) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.register_customer(
  TEXT, TEXT, TEXT, TEXT, TEXT, TEXT, TEXT, TEXT, TEXT
) TO postgres, authenticated;

-- 6. Post-migration security assertions
DO $$
DECLARE
  v_bad INT;
BEGIN
  SELECT count(*) INTO v_bad
  FROM pg_catalog.pg_proc p
  JOIN pg_catalog.pg_namespace n ON n.oid = p.pronamespace
  WHERE n.nspname IN ('public', 'private_internal')
    AND p.prosecdef
    AND p.proconfig IS DISTINCT FROM ARRAY['search_path=pg_catalog'];
  IF v_bad > 0 THEN
    RAISE EXCEPTION 'ASSERT_FAILED: Ditemukan % fungsi SECURITY DEFINER tanpa search_path=pg_catalog', v_bad;
  END IF;

  IF pg_catalog.has_function_privilege('anon', 'public.verify_supervisor_pin(text)', 'EXECUTE')
     OR pg_catalog.has_function_privilege('anon', 'public.set_supervisor_pin(text,text)', 'EXECUTE')
     OR pg_catalog.has_function_privilege('anon', 'public.get_supervisor_pin_status()', 'EXECUTE') THEN
    RAISE EXCEPTION 'ASSERT_FAILED: RPC PIN Supervisor tidak boleh dapat dieksekusi oleh anon';
  END IF;

  IF pg_catalog.has_function_privilege('authenticated', 'public.get_public_kiosk_quota(text)', 'EXECUTE')
     OR NOT pg_catalog.has_function_privilege('anon', 'public.get_public_kiosk_quota(text)', 'EXECUTE') THEN
    RAISE EXCEPTION 'ASSERT_FAILED: ACL get_public_kiosk_quota harus anon-only';
  END IF;
END$$;

COMMIT;

NOTIFY pgrst, 'reload schema';