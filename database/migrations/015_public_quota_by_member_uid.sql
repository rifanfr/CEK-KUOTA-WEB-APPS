CREATE OR REPLACE FUNCTION public.get_public_quota_by_member_uid(
  p_uid TEXT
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
  v_bucket_ip     pg_catalog.text;
  v_hits_ip       pg_catalog.int4;
  v_clean_uid     pg_catalog.text;
  v_cust_member   pg_catalog.text;
  v_cust_kk       pg_catalog.text;
  v_today_wib     pg_catalog.date;
  v_win_beras     pg_catalog.date;
  v_win_gas       pg_catalog.date;
  v_used_beras    pg_catalog.int4 := 0;
  v_oldest_beras  pg_catalog.date;
  v_rem_beras     pg_catalog.int4;
  v_rec_beras     pg_catalog.date;
  v_days_beras    pg_catalog.int4;
  v_gas_nik_list  pg_catalog.jsonb := '[]'::pg_catalog.jsonb;
  v_used_gas      pg_catalog.int4 := 0;
  v_oldest_gas    pg_catalog.date;
  v_rem_gas       pg_catalog.int4;
  v_rec_gas       pg_catalog.date;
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

  v_bucket_ip := 'ip:' || pg_catalog.encode(extensions.digest(v_client_ip::pg_catalog.text, 'sha256'::pg_catalog.text), 'hex');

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

  v_clean_uid := pg_catalog.upper(pg_catalog.btrim(COALESCE(p_uid, '')));
  IF v_clean_uid = '' OR pg_catalog.length(v_clean_uid) < 5 OR pg_catalog.length(v_clean_uid) > 64 OR NOT (v_clean_uid ~ '^[A-Z0-9]+(-[A-Z0-9]+)+$') THEN
    RETURN pg_catalog.jsonb_build_object(
      'status', 'ERR_INVALID_UID',
      'message', 'UID kartu tidak valid.'
    );
  END IF;

  SELECT
    c.member_id,
    pg_catalog.regexp_replace(COALESCE(c.no_kk, ''), '\D', '', 'g')
  INTO v_cust_member, v_cust_kk
  FROM public.customers c
  WHERE pg_catalog.upper(pg_catalog.btrim(COALESCE(c.member_id, ''))) = v_clean_uid
  LIMIT 1;

  IF v_cust_member IS NULL THEN
    RETURN pg_catalog.jsonb_build_object(
      'status', 'ERR_NOT_FOUND',
      'message', 'UID kartu tersebut tidak ditemukan dalam data terdaftar.'
    );
  END IF;

  v_today_wib := (pg_catalog.timezone('Asia/Jakarta', pg_catalog.clock_timestamp()))::pg_catalog.date;
  v_win_beras := v_today_wib - 30;
  v_win_gas   := v_today_wib - 7;

  -- 1. Beras 5kg: siklus 30 hari berdasarkan No. KK / UID kartu
  SELECT
    COALESCE(SUM(l.qty_beras), 0)::pg_catalog.int4,
    MIN(CASE WHEN l.qty_beras > 0 THEN l.date ELSE NULL END)
  INTO v_used_beras, v_oldest_beras
  FROM public.logs l
  WHERE l.status = 'COMPLETED'
    AND l.date > v_win_beras
    AND l.date <= v_today_wib
    AND (
      (v_cust_kk <> '' AND pg_catalog.regexp_replace(COALESCE(l.no_kk, ''), '\D', '', 'g') = v_cust_kk)
      OR pg_catalog.upper(pg_catalog.btrim(COALESCE(l.member_id, ''))) = v_clean_uid
    );

  v_rem_beras := GREATEST(0, 5 - v_used_beras);
  IF v_used_beras > 0 AND v_oldest_beras IS NOT NULL THEN
    v_rec_beras  := v_oldest_beras + 30;
    v_days_beras := GREATEST(1, (v_rec_beras - v_today_wib)::pg_catalog.int4);
  ELSE
    v_rec_beras  := NULL;
    v_days_beras := 30;
  END IF;

  -- 2. Gas LPG 3kg: siklus 7 hari dipecah per NIK KTP yang terhubung ke UID/KK (maks 1 tabung per NIK)
  WITH linked_niks AS (
    SELECT DISTINCT pg_catalog.regexp_replace(COALESCE(ref_l.nik, ''), '\D', '', 'g') AS nik_clean
    FROM public.logs ref_l
    WHERE pg_catalog.regexp_replace(COALESCE(ref_l.nik, ''), '\D', '', 'g') <> ''
      AND (
        (v_cust_kk <> '' AND pg_catalog.regexp_replace(COALESCE(ref_l.no_kk, ''), '\D', '', 'g') = v_cust_kk)
        OR pg_catalog.upper(pg_catalog.btrim(COALESCE(ref_l.member_id, ''))) = v_clean_uid
      )
  ),
  per_nik_gas AS (
    SELECT
      ln.nik_clean,
      COALESCE(SUM(CASE WHEN l.status = 'COMPLETED' AND l.date > v_win_gas AND l.date <= v_today_wib THEN l.qty_gas ELSE 0 END), 0)::pg_catalog.int4 AS used_qty,
      MIN(CASE WHEN l.status = 'COMPLETED' AND l.date > v_win_gas AND l.date <= v_today_wib AND l.qty_gas > 0 THEN l.date ELSE NULL END) AS oldest_dt
    FROM linked_niks ln
    LEFT JOIN public.logs l
      ON pg_catalog.regexp_replace(COALESCE(l.nik, ''), '\D', '', 'g') = ln.nik_clean
    GROUP BY ln.nik_clean
    ORDER BY ln.nik_clean ASC
  )
  SELECT COALESCE(
    pg_catalog.jsonb_agg(
      pg_catalog.jsonb_build_object(
        'nik_masked', '••••' || pg_catalog.right(p.nik_clean, 4),
        'used', p.used_qty,
        'remaining', GREATEST(0, 1 - p.used_qty),
        'max', 1,
        'days_left', CASE WHEN p.used_qty > 0 AND p.oldest_dt IS NOT NULL THEN GREATEST(1, ((p.oldest_dt + 7) - v_today_wib)::pg_catalog.int4) ELSE 7 END,
        'recovery_date', CASE WHEN p.used_qty > 0 AND p.oldest_dt IS NOT NULL THEN (p.oldest_dt + 7) ELSE NULL END
      )
    ),
    '[]'::pg_catalog.jsonb
  )
  INTO v_gas_nik_list
  FROM per_nik_gas p;

  -- Fallback agregat Gas jika belum ada log ber-NIK (tetap 0/1 tabung per NIK)
  IF pg_catalog.jsonb_array_length(v_gas_nik_list) = 0 THEN
    SELECT
      COALESCE(SUM(l.qty_gas), 0)::pg_catalog.int4,
      MIN(CASE WHEN l.qty_gas > 0 THEN l.date ELSE NULL END)
    INTO v_used_gas, v_oldest_gas
    FROM public.logs l
    WHERE l.status = 'COMPLETED'
      AND l.date > v_win_gas
      AND l.date <= v_today_wib
      AND (
        (v_cust_kk <> '' AND pg_catalog.regexp_replace(COALESCE(l.no_kk, ''), '\D', '', 'g') = v_cust_kk)
        OR pg_catalog.upper(pg_catalog.btrim(COALESCE(l.member_id, ''))) = v_clean_uid
      );

    v_rem_gas := GREATEST(0, 1 - v_used_gas);
    IF v_used_gas > 0 AND v_oldest_gas IS NOT NULL THEN
      v_rec_gas  := v_oldest_gas + 7;
      v_days_gas := GREATEST(1, (v_rec_gas - v_today_wib)::pg_catalog.int4);
    ELSE
      v_rec_gas  := NULL;
      v_days_gas := 7;
    END IF;
  ELSE
    SELECT
      COALESCE((elem ->> 'used')::pg_catalog.int4, 0),
      COALESCE((elem ->> 'remaining')::pg_catalog.int4, 1),
      COALESCE((elem ->> 'days_left')::pg_catalog.int4, 7),
      NULLIF(elem ->> 'recovery_date', '')::pg_catalog.date
    INTO v_used_gas, v_rem_gas, v_days_gas, v_rec_gas
    FROM pg_catalog.jsonb_array_elements(v_gas_nik_list) elem
    LIMIT 1;
  END IF;

  RETURN pg_catalog.jsonb_build_object(
    'status', 'OK',
    'lookup_type', 'UID',
    'card_uid', v_cust_member,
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
      'max', 1,
      'days_left', v_days_gas,
      'recovery_date', v_rec_gas
    ),
    'gas_by_nik', v_gas_nik_list
  );
END;
$$;

REVOKE ALL ON FUNCTION public.get_public_quota_by_member_uid(TEXT)
  FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.get_public_quota_by_member_uid(TEXT)
  TO postgres, anon;

NOTIFY pgrst, 'reload schema';
