CREATE OR REPLACE FUNCTION public.process_quota_dispense(
  p_request_id    text,
  p_no_kk         text,
  p_nama          text,
  p_member_id     text,
  p_qty_beras     integer,
  p_qty_gas       integer,
  p_tx_date       date DEFAULT CURRENT_DATE,
  p_operator_id   text DEFAULT NULL::text,
  p_custom_log_id text DEFAULT NULL::text,
  p_provinsi      text DEFAULT ''::text,
  p_kabupaten     text DEFAULT ''::text,
  p_kecamatan     text DEFAULT ''::text,
  p_desa          text DEFAULT ''::text,
  p_detail        text DEFAULT ''::text,
  p_nik           text DEFAULT NULL::text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog
AS $fn$
DECLARE
  v_clean_no_kk         text;
  v_clean_nik           text;
  v_clean_nama          text;
  v_clean_member_id     text;
  v_clean_custom_log_id text;
  v_today_wib           date;
  v_log_id              text;
  v_existing_log        RECORD;
  v_cust_check          RECORD;
  v_used_beras          int4 := 0;
  v_used_gas            int4 := 0;
  v_rem_gas_7d          int4 := 1;
  v_stock_beras         int4 := 0;
  v_stock_gas           int4 := 0;
  v_actor               text;
  v_op_email            text;
  v_op_role             text;
  v_masked_ref          text;
  v_total_pcs           int4;
  v_raw_claims          text;
  v_jwt_claims          jsonb;
  v_jwt_role            text;
  v_jwt_sub             text;
  v_app_role            text;
BEGIN
  v_raw_claims := NULLIF(pg_catalog.current_setting('request.jwt.claims', true), '');
  v_jwt_claims := v_raw_claims::jsonb;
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

  IF NOT (pg_catalog.btrim(COALESCE(p_request_id, '')) ~ '^[A-Za-z0-9._:-]{1,64}$') THEN
    RAISE EXCEPTION 'VALIDATION_ERROR: Format request_id tidak valid (wajib 1-64 karakter alfanumerik/._:-)'
      USING ERRCODE = 'P0005';
  END IF;

  IF p_tx_date IS NULL THEN
    RAISE EXCEPTION 'VALIDATION_ERROR: Tanggal transaksi (p_tx_date) tidak boleh NULL'
      USING ERRCODE = 'P0006';
  END IF;

  v_today_wib := (pg_catalog.now() AT TIME ZONE 'Asia/Jakarta')::date;
  IF p_tx_date > v_today_wib THEN
    RAISE EXCEPTION 'VALIDATION_ERROR: Tanggal transaksi (%) tidak boleh melebihi tanggal hari ini WIB (%)',
      p_tx_date, v_today_wib
      USING ERRCODE = 'P0006';
  END IF;

  IF v_app_role <> 'admin' AND p_tx_date < (v_today_wib - INTERVAL '7 days')::date THEN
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
    RAISE EXCEPTION 'VALIDATION_ERROR: Format Member ID (p_member_id) tidak valid'
      USING ERRCODE = 'P0006';
  END IF;

  v_clean_custom_log_id := pg_catalog.btrim(COALESCE(p_custom_log_id, ''));
  IF v_clean_custom_log_id <> '' AND NOT (v_clean_custom_log_id ~ '^[A-Za-z0-9._:-]{1,64}$') THEN
    RAISE EXCEPTION 'VALIDATION_ERROR: Format Custom Log ID (p_custom_log_id) tidak valid'
      USING ERRCODE = 'P0006';
  END IF;

  v_clean_no_kk := pg_catalog.regexp_replace(COALESCE(p_no_kk, ''), '\D', '', 'g');
  v_clean_nik   := pg_catalog.regexp_replace(COALESCE(p_nik, ''), '\D', '', 'g');

  IF pg_catalog.length(v_clean_nik) > 0 AND pg_catalog.length(v_clean_nik) <> 16 THEN
    RAISE EXCEPTION 'VALIDATION_ERROR: NIK KTP harus tepat 16 digit numerik (diterima: %)', p_nik
      USING ERRCODE = 'P0006';
  END IF;

  IF pg_catalog.length(v_clean_nik) = 16 THEN
    IF pg_catalog.length(v_clean_no_kk) = 0 THEN
      v_clean_no_kk := 'NIK-' || v_clean_nik;
    END IF;
  ELSIF pg_catalog.length(v_clean_no_kk) <> 16 THEN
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

  PERFORM pg_catalog.set_config('app.current_request_id', pg_catalog.btrim(p_request_id), true);
  PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended('REQ:' || pg_catalog.btrim(p_request_id), 0));

  SELECT id, request_id, operator_id, operator_email, operator_role,
         date, member_id, nama, no_kk, nik, qty_beras, qty_gas, total_pcs, status, created_at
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

  IF pg_catalog.length(v_clean_nik) = 16 THEN
    PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended('GAS_NIK:' || v_clean_nik, 0));
  ELSE
    PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended('KK:' || v_clean_no_kk, 0));

    SELECT no_kk, member_id, nama INTO v_cust_check
    FROM public.customers
    WHERE no_kk = v_clean_no_kk
    FOR UPDATE;

    IF FOUND THEN
      IF pg_catalog.normalize(v_cust_check.nama, 'NFC') <> v_clean_nama OR
         pg_catalog.normalize(v_cust_check.member_id, 'NFC') <> v_clean_member_id THEN
        RAISE EXCEPTION 'CUSTOMER_CONFLICT: Identitas pemohon (Nama: %, Member: %) tidak cocok dengan data master terdaftar (Nama: %, Member: %).',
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
  END IF;

  IF p_qty_beras > 0 THEN
    PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended('STOCK:BERAS', 0));
  END IF;
  IF p_qty_gas > 0 THEN
    PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended('STOCK:GAS', 0));
  END IF;

  IF pg_catalog.length(v_clean_nik) = 16 THEN
    SELECT q.used, q.remaining
    INTO v_used_gas, v_rem_gas_7d
    FROM public.calc_gas_quota_7d(v_clean_nik, pg_catalog.clock_timestamp()) AS q;

    IF p_qty_gas > 0 AND (COALESCE(v_used_gas, 0) + p_qty_gas) > 1 THEN
      RAISE EXCEPTION 'QUOTA_LIMIT_EXCEEDED: Sisa kuota Gas 7 hari tersisa %, permintaan % (Maks. 1 tabung / 7 hari)',
        COALESCE(v_rem_gas_7d, 0), p_qty_gas
        USING ERRCODE = 'P0002';
    END IF;

    IF p_qty_beras > 0 THEN
      SELECT COALESCE(SUM(qty_beras), 0)
      INTO v_used_beras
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
    END IF;
  ELSE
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
  END IF;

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

  v_log_id := COALESCE(
    NULLIF(v_clean_custom_log_id, ''),
    'LOG-' || pg_catalog.upper(pg_catalog.substr(pg_catalog.md5(pg_catalog.random()::text || pg_catalog.clock_timestamp()::text), 1, 8))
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
  WHERE u.id = v_actor::uuid;
  v_op_email := NULLIF(v_op_email, '');

  IF pg_catalog.length(v_clean_nik) = 16 THEN
    v_masked_ref := pg_catalog.substr(v_clean_nik, 1, 4) || ' •••• •••• ' || pg_catalog.substr(v_clean_nik, 13, 4);
  ELSE
    v_masked_ref := pg_catalog.substr(v_clean_no_kk, 1, 4) || ' •••• •••• ' || pg_catalog.substr(v_clean_no_kk, 13, 4);
  END IF;

  BEGIN
    INSERT INTO public.logs (
      id, request_id, operator_id, operator_email, operator_role,
      date, time, member_id, nama, no_kk, nik, qty_beras, qty_gas, total_pcs, status
    ) VALUES (
      v_log_id, p_request_id, v_actor, v_op_email, v_op_role,
      p_tx_date, pg_catalog.to_char(pg_catalog.clock_timestamp() AT TIME ZONE 'Asia/Jakarta', 'HH24:MI'),
      v_clean_member_id, v_clean_nama,
      v_clean_no_kk, NULLIF(v_clean_nik, ''), p_qty_beras, p_qty_gas, v_total_pcs, 'COMPLETED'
    );
  EXCEPTION WHEN unique_violation THEN
    SELECT id, request_id, operator_id, operator_email, operator_role,
           date, member_id, nama, no_kk, nik, qty_beras, qty_gas, total_pcs, status, created_at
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

  IF p_qty_beras > 0 THEN
    INSERT INTO public.warehouse_logs (
      id, request_id, operator_id, operator_email, operator_role,
      date, type, item, qty, ref, log_id, is_void
    ) VALUES (
      'WH-GI-' || v_log_id || '-BERAS',
      'REQ-WH-BERAS-' || p_request_id,
      v_actor, v_op_email, v_op_role,
      p_tx_date, 'GI-WARGA', 'beras', p_qty_beras,
      v_clean_nama || ' (' || v_masked_ref || ')', v_log_id, false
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
      v_clean_nama || ' (' || v_masked_ref || ')', v_log_id, false
    );
  END IF;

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
      'time', pg_catalog.to_char(pg_catalog.clock_timestamp() AT TIME ZONE 'Asia/Jakarta', 'HH24:MI'),
      'member_id', v_clean_member_id,
      'nama', v_clean_nama,
      'no_kk', v_clean_no_kk,
      'nik', NULLIF(v_clean_nik, ''),
      'qty_beras', p_qty_beras,
      'qty_gas', p_qty_gas,
      'total_pcs', v_total_pcs,
      'status', 'COMPLETED'
    ),
    'remaining_quota', pg_catalog.jsonb_build_object(
      'beras', CASE WHEN pg_catalog.length(v_clean_nik) = 16 THEN GREATEST(0, 5 - v_used_beras) ELSE 5 - (v_used_beras + p_qty_beras) END,
      'gas', CASE WHEN pg_catalog.length(v_clean_nik) = 16 THEN GREATEST(0, 1 - (COALESCE(v_used_gas, 0) + p_qty_gas)) ELSE 5 - (v_used_gas + p_qty_gas) END
    ),
    'remaining_stock', pg_catalog.jsonb_build_object(
      'beras', v_stock_beras - p_qty_beras,
      'gas', v_stock_gas - p_qty_gas
    )
  );
END;
$fn$;

REVOKE ALL ON FUNCTION public.process_quota_dispense(text, text, text, text, integer, integer, date, text, text, text, text, text, text, text, text)
  FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.process_quota_dispense(text, text, text, text, integer, integer, date, text, text, text, text, text, text, text, text)
  TO authenticated;

NOTIFY pgrst, 'reload schema';