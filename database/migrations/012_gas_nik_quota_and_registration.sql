ALTER TABLE public.logs
  ADD COLUMN IF NOT EXISTS nik TEXT;

CREATE INDEX IF NOT EXISTS idx_logs_nik_completed_date
  ON public.logs (nik, date DESC)
  WHERE nik IS NOT NULL AND status = 'COMPLETED';

CREATE TABLE IF NOT EXISTS public.gas_customers (
  nik         TEXT PRIMARY KEY,
  member_id   TEXT NOT NULL,
  nama        TEXT NOT NULL,
  provinsi    TEXT NOT NULL DEFAULT '',
  kabupaten   TEXT NOT NULL DEFAULT '',
  kecamatan   TEXT NOT NULL DEFAULT '',
  desa        TEXT NOT NULL DEFAULT '',
  detail      TEXT NOT NULL DEFAULT '',
  created_at  TIMESTAMPTZ NOT NULL DEFAULT now()
);

ALTER TABLE public.gas_customers ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS gas_customers_select_authenticated ON public.gas_customers;
CREATE POLICY gas_customers_select_authenticated
  ON public.gas_customers
  FOR SELECT
  TO authenticated
  USING (true);

GRANT SELECT ON TABLE public.gas_customers TO authenticated;

CREATE TABLE IF NOT EXISTS public.gas_registration_requests (
  request_id          TEXT PRIMARY KEY,
  nik                 TEXT NOT NULL,
  payload_fingerprint TEXT NOT NULL,
  customer_nik        TEXT NOT NULL,
  created_by          TEXT,
  created_at          TIMESTAMPTZ NOT NULL DEFAULT now()
);

ALTER TABLE public.gas_registration_requests ENABLE ROW LEVEL SECURITY;

CREATE OR REPLACE FUNCTION public.calc_gas_quota_7d(
  p_nik TEXT,
  p_now TIMESTAMPTZ DEFAULT now()
)
RETURNS TABLE (
  used          INTEGER,
  remaining     INTEGER,
  max_quota     INTEGER,
  days_left     INTEGER,
  recovery_date DATE,
  recovery_at   TIMESTAMPTZ
)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = pg_catalog
AS $$
DECLARE
  v_clean_nik   text := pg_catalog.regexp_replace(COALESCE(p_nik, ''), '\D', '', 'g');
  v_ref_date    date := (pg_catalog.timezone('Asia/Jakarta', p_now))::date;
  v_window_from date := v_ref_date - 7;
  v_used        int4 := 0;
  v_oldest_date date;
  v_rem         int4 := 1;
  v_rec_date    date;
  v_days_left   int4 := 0;
  v_rec_at      timestamptz;
BEGIN
  SELECT
    COALESCE(SUM(l.qty_gas), 0)::int4,
    MIN(CASE WHEN COALESCE(l.qty_gas, 0) > 0 THEN l.date ELSE NULL END)
  INTO v_used, v_oldest_date
  FROM public.logs l
  WHERE pg_catalog.regexp_replace(COALESCE(l.nik, ''), '\D', '', 'g') = v_clean_nik
    AND l.status = 'COMPLETED'
    AND l.date > v_window_from
    AND l.date <= v_ref_date;

  v_rem := GREATEST(0, 1 - v_used);

  IF v_used > 0 AND v_oldest_date IS NOT NULL THEN
    v_rec_date  := v_oldest_date + 7;
    v_days_left := GREATEST(1, (v_rec_date - v_ref_date)::int4);
    v_rec_at    := (v_rec_date::timestamp AT TIME ZONE 'Asia/Jakarta');
  END IF;

  RETURN QUERY
  SELECT v_used, v_rem, 1::int4, v_days_left, v_rec_date, v_rec_at;
END;
$$;

REVOKE ALL ON FUNCTION public.calc_gas_quota_7d(TEXT, TIMESTAMPTZ)
  FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.calc_gas_quota_7d(TEXT, TIMESTAMPTZ)
  TO postgres, service_role;

CREATE OR REPLACE FUNCTION public.register_gas_customer(
  p_request_id  TEXT,
  p_nik         TEXT,
  p_member_id   TEXT,
  p_nama        TEXT,
  p_provinsi    TEXT DEFAULT ''::TEXT,
  p_kabupaten   TEXT DEFAULT ''::TEXT,
  p_kecamatan   TEXT DEFAULT ''::TEXT,
  p_desa        TEXT DEFAULT ''::TEXT,
  p_detail      TEXT DEFAULT ''::TEXT
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog
AS $$
DECLARE
  v_clean_nik       text;
  v_clean_nama      text;
  v_clean_member_id text;
  v_fingerprint     text;
  v_existing_req    RECORD;
  v_existing_cust   RECORD;
  v_result          RECORD;
  v_actor           text;
  v_raw_claims      text;
  v_jwt_claims      jsonb;
  v_jwt_role        text;
  v_app_role        text;
BEGIN
  v_raw_claims := NULLIF(pg_catalog.current_setting('request.jwt.claims', true), '');
  v_jwt_claims := v_raw_claims::jsonb;
  v_jwt_role   := COALESCE(
    NULLIF(pg_catalog.current_setting('request.jwt.claim.role', true), ''),
    v_jwt_claims ->> 'role',
    ''
  );
  IF v_jwt_role IS DISTINCT FROM 'authenticated' THEN
    RAISE EXCEPTION 'UNAUTHORIZED: Registrasi pelanggan Gas mewajibkan sesi login petugas resmi'
      USING ERRCODE = '42501';
  END IF;

  v_app_role := COALESCE(v_jwt_claims #>> '{app_metadata,role}', '');
  IF v_app_role NOT IN ('cashier', 'supervisor', 'admin') THEN
    RAISE EXCEPTION 'FORBIDDEN: Pengguna dengan role "%" tidak berwenang mendaftarkan pelanggan Gas', v_app_role
      USING ERRCODE = '42501';
  END IF;

  IF NOT (pg_catalog.btrim(COALESCE(p_request_id, '')) ~ '^[A-Za-z0-9._:-]{1,64}$') THEN
    RAISE EXCEPTION 'VALIDATION_ERROR: Format request_id tidak valid'
      USING ERRCODE = 'P0005';
  END IF;

  v_clean_nik := pg_catalog.regexp_replace(COALESCE(p_nik, ''), '\D', '', 'g');
  IF pg_catalog.length(v_clean_nik) <> 16 THEN
    RAISE EXCEPTION 'VALIDATION_ERROR: NIK KTP harus tepat 16 digit numerik (diterima: %)', p_nik
      USING ERRCODE = 'P0006';
  END IF;

  v_clean_nama := private_internal.sanitize_person_text(p_nama, 120);
  IF v_clean_nama = '' THEN
    RAISE EXCEPTION 'VALIDATION_ERROR: Nama pembeli Gas (p_nama) wajib diisi'
      USING ERRCODE = 'P0006';
  END IF;

  v_clean_member_id := pg_catalog.normalize(pg_catalog.btrim(COALESCE(p_member_id, '')), 'NFC');
  IF v_clean_member_id = '' OR NOT (v_clean_member_id ~ '^[A-Za-z0-9._:-]{1,64}$') THEN
    RAISE EXCEPTION 'VALIDATION_ERROR: Format Member ID (p_member_id) tidak valid'
      USING ERRCODE = 'P0006';
  END IF;

  v_actor := private_internal.assert_server_actor(v_jwt_claims);

  v_fingerprint := pg_catalog.encode(
    pg_catalog.sha256(
      pg_catalog.convert_to(
        pg_catalog.btrim(p_request_id) || '|' || v_actor || '|' || v_clean_nik || '|' ||
        v_clean_member_id || '|' || v_clean_nama || '|' ||
        pg_catalog.btrim(COALESCE(p_provinsi, '')) || '|' ||
        pg_catalog.btrim(COALESCE(p_kabupaten, '')) || '|' ||
        pg_catalog.btrim(COALESCE(p_kecamatan, '')) || '|' ||
        pg_catalog.btrim(COALESCE(p_desa, '')) || '|' ||
        pg_catalog.btrim(COALESCE(p_detail, '')),
        'UTF8'
      )
    ),
    'hex'
  );

  PERFORM pg_catalog.set_config('app.current_request_id', pg_catalog.btrim(p_request_id), true);
  PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended('GAS_CUST_REQ:' || pg_catalog.btrim(p_request_id), 0));

  SELECT request_id, nik, payload_fingerprint, customer_nik
  INTO v_existing_req
  FROM public.gas_registration_requests
  WHERE request_id = p_request_id;

  IF FOUND THEN
    IF v_existing_req.payload_fingerprint = v_fingerprint THEN
      SELECT nik, member_id, nama, provinsi, kabupaten, kecamatan, desa, detail, created_at
      INTO v_existing_cust
      FROM public.gas_customers
      WHERE nik = v_existing_req.customer_nik;

      RETURN pg_catalog.jsonb_build_object(
        'status', 'SUCCESS',
        'is_idempotent_replay', true,
        'message', 'Data NIK Gas sudah tercatat sebelumnya (idempotent replay)',
        'gas_customer', pg_catalog.to_jsonb(v_existing_cust)
      );
    ELSE
      RAISE EXCEPTION 'IDEMPOTENCY_CONFLICT: request_id "%" sudah terdaftar dengan rincian berbeda', p_request_id
        USING ERRCODE = 'P0009';
    END IF;
  END IF;

  PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended('GAS_NIK:' || v_clean_nik, 0));

  SELECT nik, member_id, nama, provinsi, kabupaten, kecamatan, desa, detail, created_at
  INTO v_existing_cust
  FROM public.gas_customers
  WHERE nik = v_clean_nik
  FOR UPDATE;

  IF FOUND THEN
    IF pg_catalog.normalize(v_existing_cust.nama, 'NFC') <> v_clean_nama OR
       pg_catalog.normalize(v_existing_cust.member_id, 'NFC') <> v_clean_member_id THEN
      RAISE EXCEPTION 'CUSTOMER_CONFLICT: NIK % sudah terdaftar atas nama "%" (Member: %).',
        v_clean_nik, v_existing_cust.nama, v_existing_cust.member_id
        USING ERRCODE = 'P0014';
    END IF;

    INSERT INTO public.gas_registration_requests (
      request_id, nik, payload_fingerprint, customer_nik, created_by
    ) VALUES (
      p_request_id, v_clean_nik, v_fingerprint, v_clean_nik, v_actor
    ) ON CONFLICT (request_id) DO NOTHING;

    RETURN pg_catalog.jsonb_build_object(
      'status', 'SUCCESS',
      'is_idempotent_replay', true,
      'message', 'Data NIK Gas identik sudah terdaftar di master cloud',
      'gas_customer', pg_catalog.to_jsonb(v_existing_cust)
    );
  END IF;

  INSERT INTO public.gas_customers (
    nik, member_id, nama, provinsi, kabupaten, kecamatan, desa, detail
  ) VALUES (
    v_clean_nik, v_clean_member_id, v_clean_nama,
    private_internal.sanitize_person_text(p_provinsi, 80),
    private_internal.sanitize_person_text(p_kabupaten, 80),
    private_internal.sanitize_person_text(p_kecamatan, 80),
    private_internal.sanitize_person_text(p_desa, 80),
    private_internal.sanitize_person_text(p_detail, 160)
  )
  RETURNING nik, member_id, nama, provinsi, kabupaten, kecamatan, desa, detail, created_at
  INTO v_result;

  INSERT INTO public.gas_registration_requests (
    request_id, nik, payload_fingerprint, customer_nik, created_by
  ) VALUES (
    p_request_id, v_clean_nik, v_fingerprint, v_clean_nik, v_actor
  );

  RETURN pg_catalog.jsonb_build_object(
    'status', 'SUCCESS',
    'is_idempotent_replay', false,
    'message', 'Data NIK Gas berhasil didaftarkan di master cloud',
    'gas_customer', pg_catalog.to_jsonb(v_result)
  );
END;
$$;

REVOKE ALL ON FUNCTION public.register_gas_customer(TEXT, TEXT, TEXT, TEXT, TEXT, TEXT, TEXT, TEXT, TEXT)
  FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.register_gas_customer(TEXT, TEXT, TEXT, TEXT, TEXT, TEXT, TEXT, TEXT, TEXT)
  TO authenticated;

CREATE OR REPLACE FUNCTION public.get_public_gas_quota_by_nik(
  p_nik TEXT
)
RETURNS JSONB
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = pg_catalog
AS $$
DECLARE
  v_clean_nik    text := pg_catalog.regexp_replace(COALESCE(p_nik, ''), '\D', '', 'g');
  v_now          timestamptz := pg_catalog.clock_timestamp();
  v_ref_date     date := (pg_catalog.timezone('Asia/Jakarta', v_now))::date;
  v_has_customer boolean := FALSE;
  v_has_pending  boolean := FALSE;
  v_q            RECORD;
  v_recovery_dt  text := NULL;
BEGIN
  IF pg_catalog.length(v_clean_nik) <> 16 THEN
    RETURN pg_catalog.jsonb_build_object(
      'status', 'ERR_INVALID_NIK',
      'reference_date', pg_catalog.to_char(v_ref_date, 'YYYY-MM-DD'),
      'message', 'NIK KTP harus tepat 16 digit angka.'
    );
  END IF;

  SELECT EXISTS (
    SELECT 1
    FROM public.gas_customers gc
    WHERE pg_catalog.regexp_replace(COALESCE(gc.nik, ''), '\D', '', 'g') = v_clean_nik
  ) INTO v_has_customer;

  IF NOT v_has_customer THEN
    SELECT EXISTS (
      SELECT 1
      FROM public.gas_registration_requests gr
      WHERE pg_catalog.regexp_replace(COALESCE(gr.nik, ''), '\D', '', 'g') = v_clean_nik
         OR pg_catalog.regexp_replace(COALESCE(gr.customer_nik, ''), '\D', '', 'g') = v_clean_nik
    ) INTO v_has_pending;

    IF v_has_pending THEN
      RETURN pg_catalog.jsonb_build_object(
        'status', 'PENDING_APPROVAL',
        'reference_date', pg_catalog.to_char(v_ref_date, 'YYYY-MM-DD'),
        'message', 'Pendaftaran NIK Anda sedang menunggu verifikasi petugas.'
      );
    END IF;

    RETURN pg_catalog.jsonb_build_object(
      'status', 'NOT_REGISTERED',
      'reference_date', pg_catalog.to_char(v_ref_date, 'YYYY-MM-DD'),
      'message', 'NIK KTP Anda belum terdaftar sebagai penerima kuota Gas LPG 3kg.'
    );
  END IF;

  SELECT *
  INTO v_q
  FROM public.calc_gas_quota_7d(v_clean_nik, v_now);

  IF v_q.recovery_date IS NOT NULL THEN
    v_recovery_dt := pg_catalog.to_char(v_q.recovery_date, 'YYYY-MM-DD');
  END IF;

  RETURN pg_catalog.jsonb_build_object(
    'status', 'OK',
    'reference_date', pg_catalog.to_char(v_ref_date, 'YYYY-MM-DD'),
    'cycle_days', 7,
    'gas', pg_catalog.jsonb_build_object(
      'used', COALESCE(v_q.used, 0),
      'remaining', COALESCE(v_q.remaining, 1),
      'max', COALESCE(v_q.max_quota, 1),
      'days_left', COALESCE(v_q.days_left, 0),
      'recovery_date', v_recovery_dt,
      'recovery_at', v_q.recovery_at
    )
  );
END;
$$;

REVOKE ALL ON FUNCTION public.get_public_gas_quota_by_nik(TEXT)
  FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.get_public_gas_quota_by_nik(TEXT)
  TO anon, authenticated;

NOTIFY pgrst, 'reload schema';