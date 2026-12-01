-- 011_public_beras_quota_by_kk4.sql
-- RPC publik Zero-PII untuk cek sisa kuota Beras 5kg (siklus 30 hari) via 4 digit terakhir No. KK

CREATE OR REPLACE FUNCTION public.get_public_beras_quota_by_kk4(
  p_kk4 TEXT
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
  v_clean_kk4     pg_catalog.text;
  v_match_count   pg_catalog.int4 := 0;
  v_target_no_kk  pg_catalog.text;
  v_today_wib     pg_catalog.date;
  v_window_start  pg_catalog.date;
  v_used_beras    pg_catalog.int4 := 0;
  v_oldest_beras  pg_catalog.date;
  v_rem_beras     pg_catalog.int4;
  v_rec_beras     pg_catalog.date;
  v_days_beras    pg_catalog.int4;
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

  v_clean_kk4 := pg_catalog.regexp_replace(COALESCE(p_kk4, ''), '\D', '', 'g');
  IF NOT (v_clean_kk4 ~ '^[0-9]{4}$') THEN
    RETURN pg_catalog.jsonb_build_object(
      'status', 'ERR_INVALID_KK4',
      'message', 'Masukkan tepat 4 digit terakhir Nomor Kartu Keluarga.'
    );
  END IF;

  SELECT
    COUNT(*)::pg_catalog.int4,
    MIN(pg_catalog.regexp_replace(COALESCE(c.no_kk, ''), '\D', '', 'g'))
  INTO v_match_count, v_target_no_kk
  FROM public.customers c
  WHERE pg_catalog.right(pg_catalog.regexp_replace(COALESCE(c.no_kk, ''), '\D', '', 'g'), 4) = v_clean_kk4;

  IF v_match_count = 0 OR v_target_no_kk IS NULL THEN
    RETURN pg_catalog.jsonb_build_object(
      'status', 'ERR_NOT_FOUND',
      'message', 'Nomor KK dengan 4 digit terakhir tersebut tidak ditemukan dalam data terdaftar.'
    );
  END IF;

  IF v_match_count > 1 THEN
    RETURN pg_catalog.jsonb_build_object(
      'status', 'ERR_AMBIGUOUS_KK4',
      'message', 'Ditemukan lebih dari satu KK dengan 4 digit akhir tersebut. Silakan scan QR Kartu Resmi Anda.'
    );
  END IF;

  v_today_wib    := (pg_catalog.timezone('Asia/Jakarta', pg_catalog.clock_timestamp()))::pg_catalog.date;
  v_window_start := v_today_wib - 30;

  SELECT
    COALESCE(SUM(l.qty_beras), 0)::pg_catalog.int4,
    MIN(CASE WHEN l.qty_beras > 0 THEN l.date ELSE NULL END)
  INTO v_used_beras, v_oldest_beras
  FROM public.logs l
  WHERE l.no_kk = v_target_no_kk
    AND l.status = 'COMPLETED'
    AND l.date > v_window_start
    AND l.date <= v_today_wib;

  v_rem_beras := GREATEST(0, 5 - v_used_beras);

  IF v_used_beras > 0 AND v_oldest_beras IS NOT NULL THEN
    v_rec_beras  := v_oldest_beras + 30;
    v_days_beras := GREATEST(1, (v_rec_beras - v_today_wib)::pg_catalog.int4);
  ELSE
    v_rec_beras  := NULL;
    v_days_beras := 30;
  END IF;

  RETURN pg_catalog.jsonb_build_object(
    'status', 'OK',
    'lookup_type', 'KK4',
    'cycle_days', 30,
    'reference_date', v_today_wib,
    'beras', pg_catalog.jsonb_build_object(
      'used', v_used_beras,
      'remaining', v_rem_beras,
      'max', 5,
      'days_left', v_days_beras,
      'recovery_date', v_rec_beras
    )
  );
END;
$$;

REVOKE ALL ON FUNCTION public.get_public_beras_quota_by_kk4(TEXT)
  FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.get_public_beras_quota_by_kk4(TEXT)
  TO postgres, anon;