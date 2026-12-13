-- NegoTrip CRM · migration 005 · supplier master and supplier rate upload (roadmap Step 2)
-- Safe to run again: tables use IF NOT EXISTS, functions use CREATE OR REPLACE.
-- Rules this file keeps:
--   * A rate is never edited in place. Editing or removing a rate ends the old row (active = false) and
--     writes a new row that points back to it, so every price ever used stays on record.
--   * Every upload (file or form) is a row in crm.rate_upload. A file is checked in full before anything is
--     saved; a bad row blocks the whole save.
--   * An upload cannot overlap a rate that is already active for the same item, band, meal plan, audience,
--     unit and route. The person ends the old rate first, or changes the dates.
--   * Nothing here touches the Quick Quote tables or the quotation builder.
-- A dollar sign is never written directly before a quote in this file.

-- ---------------------------------------------------------------- suppliers
CREATE TABLE IF NOT EXISTS crm.supplier (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  org_id uuid NOT NULL REFERENCES crm.org(id),
  kind text NOT NULL CHECK (kind IN ('hotel','transporter','restaurant','activity','guide','dmc')),
  name text NOT NULL,
  city text,
  state text,
  gstin text CHECK (gstin IS NULL OR gstin ~ '^[0-9]{2}[A-Z0-9]{10}[0-9A-Z]{3}($)'),
  contact_name text,
  phone_e164 text,
  email text,
  payment_terms text,
  notes text,
  active boolean NOT NULL DEFAULT true,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);
CREATE UNIQUE INDEX IF NOT EXISTS supplier_name_uq ON crm.supplier (org_id, kind, lower(name));
CREATE INDEX IF NOT EXISTS supplier_name_ix ON crm.supplier (org_id, lower(name));

-- ---------------------------------------------------------------- uploads (every file or form save is a version)
CREATE TABLE IF NOT EXISTS crm.rate_upload (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  org_id uuid NOT NULL REFERENCES crm.org(id),
  rate_type text NOT NULL,
  source text NOT NULL CHECK (source IN ('file','form')),
  file_name text,
  row_count integer NOT NULL DEFAULT 0 CHECK (row_count >= 0),
  saved_by_staff_id uuid REFERENCES crm.staff(id),
  saved_by_label text,
  created_at timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS rate_upload_ix ON crm.rate_upload (org_id, created_at DESC);

-- ---------------------------------------------------------------- rates (one table; type-specific fields in extra)
CREATE TABLE IF NOT EXISTS crm.rate (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  org_id uuid NOT NULL REFERENCES crm.org(id),
  rate_type text NOT NULL CHECK (rate_type IN ('hotel_room','meal','taxi','activity','entry_ticket','guide','surcharge')),
  supplier_id uuid REFERENCES crm.supplier(id),
  item text NOT NULL,
  band text,
  meal_plan text,
  audience text NOT NULL DEFAULT 'all' CHECK (audience IN ('all','b2c','b2b')),
  unit text NOT NULL CHECK (unit IN ('per_room_night','per_person','per_group','per_day','per_transfer','per_half_day','per_full_day','percent')),
  price numeric(12,2) NOT NULL CHECK (price >= 0),
  currency text NOT NULL DEFAULT 'INR',
  valid_from date NOT NULL,
  valid_to date NOT NULL,
  extra jsonb NOT NULL DEFAULT '{}'::jsonb,
  upload_id uuid REFERENCES crm.rate_upload(id),
  replaces_id uuid REFERENCES crm.rate(id),
  active boolean NOT NULL DEFAULT true,
  ended_at timestamptz,
  created_by_label text,
  created_at timestamptz NOT NULL DEFAULT now(),
  CHECK (valid_to >= valid_from)
);
CREATE INDEX IF NOT EXISTS rate_lookup_ix ON crm.rate (org_id, rate_type, item);
CREATE INDEX IF NOT EXISTS rate_supplier_ix ON crm.rate (supplier_id);

-- ---------------------------------------------------------------- rules per rate type (one place; the page reads it too)
CREATE OR REPLACE FUNCTION crm.fn_rate_spec(p_type text) RETURNS jsonb LANGUAGE sql IMMUTABLE AS $fn$
  SELECT CASE p_type
    WHEN 'hotel_room' THEN '{"label":"Hotel rooms","item_label":"Room category","supplier":"required","supplier_kinds":["hotel"],"items":null,"units":["per_room_night"],"bands":["single","double","extra_bed","child_with_bed","child_no_bed"],"band_required":true,"meal_plans":["EP","CP","MAP","AP","AI","AI_HD","AI_PREMIUM"],"extra_keys":[]}'::jsonb
    WHEN 'meal' THEN '{"label":"Meals","item_label":"Meal","supplier":"required","supplier_kinds":["hotel","restaurant"],"items":["breakfast","lunch","dinner","evening_snacks","gala_dinner"],"units":["per_person"],"bands":[],"band_required":false,"meal_plans":[],"extra_keys":["compulsory_dates"]}'::jsonb
    WHEN 'taxi' THEN '{"label":"Taxis","item_label":"Vehicle type","supplier":"required","supplier_kinds":["transporter"],"items":null,"units":["per_day","per_transfer"],"bands":[],"band_required":false,"meal_plans":[],"extra_keys":["km_limit","extra_km_rate","driver_allowance","night_halt","tolls_parking","route"]}'::jsonb
    WHEN 'activity' THEN '{"label":"Activities","item_label":"Activity","supplier":"required","supplier_kinds":["activity","dmc"],"items":null,"units":["per_person","per_group"],"bands":[],"band_required":false,"meal_plans":[],"extra_keys":[]}'::jsonb
    WHEN 'entry_ticket' THEN '{"label":"Entry tickets","item_label":"Sightseeing place","supplier":"none","supplier_kinds":[],"items":null,"units":["per_person","per_group"],"bands":["indian_adult","indian_child","foreign_adult","foreign_child","camera"],"band_required":true,"meal_plans":[],"extra_keys":[]}'::jsonb
    WHEN 'guide' THEN '{"label":"Guides","item_label":"Guide type","supplier":"optional","supplier_kinds":["guide","dmc"],"items":null,"units":["per_half_day","per_full_day"],"bands":[],"band_required":false,"meal_plans":[],"extra_keys":[]}'::jsonb
    WHEN 'surcharge' THEN '{"label":"Surcharges","item_label":"Surcharge name","supplier":"optional","supplier_kinds":null,"items":null,"units":["per_room_night","per_person","percent"],"bands":[],"band_required":false,"meal_plans":[],"extra_keys":["applies_to"]}'::jsonb
    ELSE NULL
  END
$fn$;

CREATE OR REPLACE FUNCTION crm.fn_can_edit_rates(p_role text) RETURNS boolean LANGUAGE sql IMMUTABLE AS $fn$
  SELECT p_role IN ('super_admin', 'company_admin', 'supplier_manager', 'branch_manager')
$fn$;

-- ---------------------------------------------------------------- checking a batch of rows (no writes)
-- Each row uses the same flat keys as the upload template: supplier, item, band, meal_plan, unit, price,
-- currency, audience, valid_from, valid_to, plus the type's extra keys. Returns every row with its errors.
CREATE OR REPLACE FUNCTION crm.fn_rate_check(p_org uuid, p_type text, p_rows jsonb, p_exclude uuid DEFAULT NULL) RETURNS jsonb LANGUAGE plpgsql AS $fn$
DECLARE
  spec jsonb := crm.fn_rate_spec(p_type);
  rec record; r jsonb; i int := 0; k text;
  errs jsonb; out jsonb := '[]'::jsonb; seen jsonb := '[]'::jsonb;
  v_item text; v_band text; v_meal text; v_unit text; v_aud text; v_cur text; v_raw text; v_price numeric;
  v_from date; v_to date; v_sup_name text; v_sup uuid; v_kind text; v_extra jsonb; v_key text; v_route text;
  v_norm jsonb; s jsonb;
  v_err_count int := 0; v_ok_count int := 0;
BEGIN
  IF spec IS NULL THEN PERFORM crm.fn_fail(400, 'unknown_rate_type', 'That rate type is not known.'); END IF;
  IF jsonb_typeof(p_rows) <> 'array' THEN PERFORM crm.fn_fail(400, 'bad_rows', 'Send the rows as a list.'); END IF;
  IF jsonb_array_length(p_rows) = 0 THEN PERFORM crm.fn_fail(400, 'no_rows', 'The file has no rows to save.'); END IF;
  IF jsonb_array_length(p_rows) > 2000 THEN PERFORM crm.fn_fail(400, 'too_many_rows', 'Save at most 2000 rows at a time. Split the file and upload it in parts.'); END IF;

  FOR rec IN SELECT e.value AS r, e.ord FROM jsonb_array_elements(p_rows) WITH ORDINALITY AS e(value, ord) ORDER BY e.ord LOOP
    r := rec.r; i := rec.ord::int; errs := '[]'::jsonb; v_sup := NULL; v_extra := '{}'::jsonb;
    IF jsonb_typeof(r) <> 'object' THEN
      errs := jsonb_build_array(jsonb_build_object('field', 'row', 'message', 'This row is not a set of columns.'));
      out := out || jsonb_build_array(jsonb_build_object('row', i, 'ok', false, 'errors', errs, 'value', NULL));
      v_err_count := v_err_count + 1; CONTINUE;
    END IF;

    -- item (sightseeing place, room category, vehicle, meal slot, activity, guide type, surcharge name)
    v_item := crm.fn_s(r->>'item', 160);
    IF jsonb_typeof(spec->'items') = 'array' AND v_item IS NOT NULL THEN
      v_item := lower(replace(v_item, ' ', '_'));
    END IF;
    IF v_item IS NULL THEN
      errs := errs || jsonb_build_array(jsonb_build_object('field', 'item', 'message', 'Enter the ' || lower(spec->>'item_label') || '.'));
    ELSIF spec->'items' IS NOT NULL AND jsonb_typeof(spec->'items') = 'array' AND NOT (spec->'items') ? v_item THEN
      errs := errs || jsonb_build_array(jsonb_build_object('field', 'item', 'message', 'Use one of: ' || array_to_string(ARRAY(SELECT jsonb_array_elements_text(spec->'items')), ', ') || '.'));
    END IF;

    -- supplier
    v_sup_name := crm.fn_s(r->>'supplier', 160);
    IF spec->>'supplier' = 'required' AND v_sup_name IS NULL THEN
      errs := errs || jsonb_build_array(jsonb_build_object('field', 'supplier', 'message', 'Enter the supplier name, as it appears in the supplier list.'));
    END IF;
    IF spec->>'supplier' <> 'none' AND v_sup_name IS NOT NULL THEN
      SELECT s2.id, s2.kind INTO v_sup, v_kind FROM crm.supplier s2
      WHERE s2.org_id = p_org AND s2.active AND lower(s2.name) = lower(v_sup_name) ORDER BY s2.created_at LIMIT 1;
      IF v_sup IS NULL THEN
        errs := errs || jsonb_build_array(jsonb_build_object('field', 'supplier', 'message', 'Supplier "' || v_sup_name || '" is not in the supplier list. Add the supplier first.'));
      ELSIF jsonb_typeof(spec->'supplier_kinds') = 'array' AND jsonb_array_length(spec->'supplier_kinds') > 0 AND NOT (spec->'supplier_kinds') ? v_kind THEN
        errs := errs || jsonb_build_array(jsonb_build_object('field', 'supplier', 'message', '"' || v_sup_name || '" is a ' || v_kind || ', but this rate needs a ' || array_to_string(ARRAY(SELECT jsonb_array_elements_text(spec->'supplier_kinds')), ' or ') || '.'));
      END IF;
    END IF;
    IF spec->>'supplier' = 'none' THEN v_sup := NULL; END IF;

    -- band (occupancy, pax class)
    v_band := lower(crm.fn_s(r->>'band', 40));
    IF spec->'bands' IS NOT NULL AND jsonb_array_length(spec->'bands') > 0 THEN
      IF v_band IS NULL AND (spec->>'band_required')::boolean THEN
        errs := errs || jsonb_build_array(jsonb_build_object('field', 'band', 'message', 'Enter the ' || CASE WHEN p_type = 'hotel_room' THEN 'occupancy' ELSE 'guest type' END || '.'));
      ELSIF v_band IS NOT NULL AND NOT (spec->'bands') ? v_band THEN
        errs := errs || jsonb_build_array(jsonb_build_object('field', 'band', 'message', 'Use one of: ' || array_to_string(ARRAY(SELECT jsonb_array_elements_text(spec->'bands')), ', ') || '.'));
      END IF;
    ELSE
      v_band := NULL;
    END IF;

    -- meal plan (hotel rooms only)
    v_meal := upper(crm.fn_s(r->>'meal_plan', 20));
    IF p_type = 'hotel_room' THEN
      IF v_meal IS NULL OR NOT (spec->'meal_plans') ? v_meal THEN
        errs := errs || jsonb_build_array(jsonb_build_object('field', 'meal_plan', 'message', 'Use one of: ' || array_to_string(ARRAY(SELECT jsonb_array_elements_text(spec->'meal_plans')), ', ') || '.'));
      END IF;
    ELSE
      v_meal := NULL;
    END IF;

    -- unit
    v_unit := lower(crm.fn_s(r->>'unit', 40));
    IF v_unit IS NULL OR NOT (spec->'units') ? v_unit THEN
      errs := errs || jsonb_build_array(jsonb_build_object('field', 'unit', 'message', 'Use one of: ' || array_to_string(ARRAY(SELECT jsonb_array_elements_text(spec->'units')), ', ') || '.'));
    END IF;

    -- price
    v_raw := btrim(COALESCE(r->>'price', ''));
    IF v_raw = '' THEN
      errs := errs || jsonb_build_array(jsonb_build_object('field', 'price', 'message', 'The price is missing.'));
      v_price := NULL;
    ELSIF replace(v_raw, ',', '') ~ '^[0-9]{1,9}([.][0-9]{1,2})?($)' THEN
      v_price := replace(v_raw, ',', '')::numeric;
      IF v_unit = 'percent' AND v_price > 100 THEN
        errs := errs || jsonb_build_array(jsonb_build_object('field', 'price', 'message', 'A percentage cannot be more than 100.'));
      END IF;
    ELSE
      errs := errs || jsonb_build_array(jsonb_build_object('field', 'price', 'message', 'The price must be a number, for example 2500 or 2,500.50.'));
      v_price := NULL;
    END IF;

    -- currency and audience
    v_cur := upper(COALESCE(crm.fn_s(r->>'currency', 3), 'INR'));
    IF v_cur !~ '^[A-Z]{3}($)' THEN
      errs := errs || jsonb_build_array(jsonb_build_object('field', 'currency', 'message', 'Use a three-letter currency code, such as INR.'));
    END IF;
    v_aud := lower(COALESCE(crm.fn_s(r->>'audience', 10), 'all'));
    IF v_aud NOT IN ('all', 'b2c', 'b2b') THEN
      errs := errs || jsonb_build_array(jsonb_build_object('field', 'audience', 'message', 'Audience must be all, b2c or b2b.'));
    END IF;

    -- dates
    v_from := crm.fn_date(r->>'valid_from');
    v_to := crm.fn_date(r->>'valid_to');
    IF v_from IS NULL THEN
      errs := errs || jsonb_build_array(jsonb_build_object('field', 'valid_from', 'message', 'Enter the first valid date as 2026-12-01.'));
    END IF;
    IF v_to IS NULL THEN
      errs := errs || jsonb_build_array(jsonb_build_object('field', 'valid_to', 'message', 'Enter the last valid date as 2026-12-31.'));
    END IF;
    IF v_from IS NOT NULL AND v_to IS NOT NULL AND v_to < v_from THEN
      errs := errs || jsonb_build_array(jsonb_build_object('field', 'valid_to', 'message', 'The last valid date is before the first.'));
    END IF;

    -- type-specific extra fields
    FOR k IN SELECT jsonb_array_elements_text(spec->'extra_keys') LOOP
      s := NULL;
      IF r ? k AND btrim(COALESCE(r->>k, '')) <> '' THEN
        IF k IN ('km_limit', 'extra_km_rate', 'driver_allowance', 'night_halt') THEN
          IF crm.fn_num(r->>k) IS NULL THEN
            errs := errs || jsonb_build_array(jsonb_build_object('field', k, 'message', 'This must be a number.'));
          ELSE
            v_extra := v_extra || jsonb_build_object(k, crm.fn_num(r->>k));
          END IF;
        ELSIF k = 'tolls_parking' THEN
          IF lower(btrim(r->>k)) NOT IN ('included', 'extra') THEN
            errs := errs || jsonb_build_array(jsonb_build_object('field', k, 'message', 'Use included or extra.'));
          ELSE
            v_extra := v_extra || jsonb_build_object(k, lower(btrim(r->>k)));
          END IF;
        ELSIF k = 'compulsory_dates' THEN
          IF btrim(r->>k) !~ '^[0-9]{2}-[0-9]{2}([;][0-9]{2}-[0-9]{2})*($)' THEN
            errs := errs || jsonb_build_array(jsonb_build_object('field', k, 'message', 'Write the dates as 24-12;31-12 (day-month, separated by semicolons).'));
          ELSE
            v_extra := v_extra || jsonb_build_object(k, btrim(r->>k));
          END IF;
        ELSE
          v_extra := v_extra || jsonb_build_object(k, left(btrim(r->>k), 160));
        END IF;
      END IF;
    END LOOP;
    v_route := v_extra->>'route';

    -- build the normalised row
    v_norm := jsonb_build_object('item', v_item, 'supplier_id', v_sup, 'supplier', v_sup_name, 'band', v_band, 'meal_plan', v_meal,
      'unit', v_unit, 'price', v_price, 'currency', v_cur, 'audience', v_aud, 'valid_from', v_from, 'valid_to', v_to, 'extra', v_extra);

    IF jsonb_array_length(errs) = 0 THEN
      v_key := COALESCE(v_sup::text, '') || '|' || v_item || '|' || COALESCE(v_band, '') || '|' || COALESCE(v_meal, '') || '|' || v_aud || '|' || v_unit || '|' || COALESCE(v_route, '');
      -- overlap with another row in this same file
      SELECT jsonb_build_object('field', 'valid_from', 'message', 'Overlaps row ' || (x->>'row') || ' for the same rate and dates. Keep one of them.')
        INTO s
        FROM jsonb_array_elements(seen) x
        WHERE x->>'key' = v_key AND (x->>'from')::date <= v_to AND (x->>'to')::date >= v_from
        LIMIT 1;
      IF s IS NOT NULL THEN errs := errs || jsonb_build_array(s); END IF;
      -- overlap with a rate already saved
      IF EXISTS (
        SELECT 1 FROM crm.rate x
        WHERE x.org_id = p_org AND x.rate_type = p_type AND x.active
          AND x.id IS DISTINCT FROM p_exclude
          AND x.item = v_item AND COALESCE(x.supplier_id::text, '') = COALESCE(v_sup::text, '')
          AND COALESCE(x.band, '') = COALESCE(v_band, '') AND COALESCE(x.meal_plan, '') = COALESCE(v_meal, '')
          AND x.audience = v_aud AND x.unit = v_unit AND COALESCE(x.extra->>'route', '') = COALESCE(v_route, '')
          AND x.valid_from <= v_to AND x.valid_to >= v_from) THEN
        errs := errs || jsonb_build_array(jsonb_build_object('field', 'valid_from', 'message', 'A rate for these dates is already saved. End that rate first, or change these dates.'));
      END IF;
      IF jsonb_array_length(errs) = 0 THEN
        seen := seen || jsonb_build_array(jsonb_build_object('key', v_key, 'from', v_from, 'to', v_to, 'row', i));
      END IF;
    END IF;

    IF jsonb_array_length(errs) = 0 THEN v_ok_count := v_ok_count + 1; ELSE v_err_count := v_err_count + 1; END IF;
    out := out || jsonb_build_array(jsonb_build_object('row', i, 'ok', jsonb_array_length(errs) = 0, 'errors', errs,
      'value', CASE WHEN jsonb_array_length(errs) = 0 THEN v_norm ELSE NULL END));
  END LOOP;

  RETURN jsonb_build_object('rate_type', p_type, 'rows', out, 'ok_count', v_ok_count, 'error_count', v_err_count);
END $fn$;

-- ---------------------------------------------------------------- saving (checks again, then writes in one step)
CREATE OR REPLACE FUNCTION crm.fn_rate_save(p_org uuid, p_type text, p_rows jsonb, p_source text, p_file text, p_staff uuid, p_label text, p_exec text, p_replaces uuid DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql AS $fn$
DECLARE chk jsonb; v_upload uuid; v_n int;
BEGIN
  PERFORM pg_advisory_xact_lock(hashtext(p_org::text || ':rates:' || p_type));
  chk := crm.fn_rate_check(p_org, p_type, p_rows, p_replaces);
  IF (chk->>'error_count')::int > 0 THEN
    PERFORM crm.fn_fail(409, 'rows_invalid', 'Some rows still have errors, so nothing was saved. Check the preview again.');
  END IF;
  IF p_replaces IS NOT NULL THEN
    IF jsonb_array_length(p_rows) <> 1 THEN PERFORM crm.fn_fail(400, 'bad_replace', 'Only one rate can replace another at a time.'); END IF;
    UPDATE crm.rate SET active = false, ended_at = clock_timestamp() WHERE id = p_replaces AND org_id = p_org AND active;
    IF NOT FOUND THEN PERFORM crm.fn_fail(409, 'rate_gone', 'That rate was already ended by someone else. Reload and try again.'); END IF;
  END IF;
  v_n := jsonb_array_length(p_rows);
  INSERT INTO crm.rate_upload (org_id, rate_type, source, file_name, row_count, saved_by_staff_id, saved_by_label)
  VALUES (p_org, p_type, p_source, left(p_file, 200), v_n, p_staff, p_label) RETURNING id INTO v_upload;
  INSERT INTO crm.rate (org_id, rate_type, supplier_id, item, band, meal_plan, audience, unit, price, currency, valid_from, valid_to, extra, upload_id, replaces_id, created_by_label)
  SELECT p_org, p_type, (e.x->'value'->>'supplier_id')::uuid, e.x->'value'->>'item', e.x->'value'->>'band', e.x->'value'->>'meal_plan',
         e.x->'value'->>'audience', e.x->'value'->>'unit', (e.x->'value'->>'price')::numeric, e.x->'value'->>'currency',
         (e.x->'value'->>'valid_from')::date, (e.x->'value'->>'valid_to')::date, COALESCE(e.x->'value'->'extra', '{}'::jsonb),
         v_upload, p_replaces, p_label
  FROM jsonb_array_elements(chk->'rows') AS e(x);
  PERFORM crm.fn_event(p_org, 'rate.saved', NULL, p_label, NULL, NULL, NULL,
    jsonb_build_object('upload_id', v_upload, 'rate_type', p_type, 'rows', v_n, 'source', p_source, 'file', p_file, 'replaces', p_replaces),
    true, 'TRAVELCRM-API-001', p_exec);
  RETURN jsonb_build_object('upload_id', v_upload, 'saved', v_n);
END $fn$;

-- ---------------------------------------------------------------- API actions
CREATE OR REPLACE FUNCTION crm.api_rate_spec() RETURNS jsonb LANGUAGE sql IMMUTABLE AS $fn$
  SELECT jsonb_build_object('types', jsonb_build_object(
    'hotel_room', crm.fn_rate_spec('hotel_room'), 'meal', crm.fn_rate_spec('meal'), 'taxi', crm.fn_rate_spec('taxi'),
    'activity', crm.fn_rate_spec('activity'), 'entry_ticket', crm.fn_rate_spec('entry_ticket'), 'guide', crm.fn_rate_spec('guide'),
    'surcharge', crm.fn_rate_spec('surcharge')))
$fn$;

CREATE OR REPLACE FUNCTION crm.api_supplier_list(st crm.staff, b jsonb) RETURNS jsonb LANGUAGE plpgsql STABLE AS $fn$
DECLARE v_kind text := crm.fn_s(b->>'kind', 20); v_q text := crm.fn_s(b->>'q', 80); v_all boolean := COALESCE((b->>'include_inactive')::boolean, false);
BEGIN
  RETURN jsonb_build_object('suppliers', COALESCE((
    SELECT jsonb_agg(to_jsonb(x) ORDER BY x.name) FROM (
      SELECT s.id, s.kind, s.name, s.city, s.state, s.gstin, s.contact_name, s.phone_e164, s.email, s.payment_terms, s.active,
             (SELECT count(*)::int FROM crm.rate r WHERE r.supplier_id = s.id AND r.active) AS rates_active
      FROM crm.supplier s
      WHERE s.org_id = st.org_id AND (v_all OR s.active)
        AND (v_kind IS NULL OR s.kind = v_kind)
        AND (v_q IS NULL OR s.name ILIKE '%' || v_q || '%' OR s.city ILIKE '%' || v_q || '%')
      ORDER BY s.name LIMIT 500) x), '[]'::jsonb));
END $fn$;

CREATE OR REPLACE FUNCTION crm.api_supplier_get(st crm.staff, b jsonb) RETURNS jsonb LANGUAGE plpgsql STABLE AS $fn$
DECLARE v_id uuid := crm.fn_uuid(b->>'id'); v_sup jsonb;
BEGIN
  SELECT to_jsonb(x) INTO v_sup FROM (SELECT s.* FROM crm.supplier s WHERE s.id = v_id AND s.org_id = st.org_id) x;
  IF v_sup IS NULL THEN PERFORM crm.fn_fail(404, 'not_found', 'That supplier was not found.'); END IF;
  RETURN jsonb_build_object('supplier', v_sup, 'rates', COALESCE((
    SELECT jsonb_agg(to_jsonb(x) ORDER BY x.rate_type, x.item, x.valid_from) FROM (
      SELECT r.id, r.rate_type, r.item, r.band, r.meal_plan, r.audience, r.unit, r.price, r.currency, r.valid_from, r.valid_to,
             r.extra, r.active, r.ended_at
      FROM crm.rate r WHERE r.supplier_id = v_id AND r.org_id = st.org_id AND r.active
      ORDER BY r.rate_type, r.item, r.valid_from LIMIT 1000) x), '[]'::jsonb));
END $fn$;

CREATE OR REPLACE FUNCTION crm.api_supplier_save(st crm.staff, b jsonb, p_exec text) RETURNS jsonb LANGUAGE plpgsql AS $fn$
DECLARE v_id uuid := crm.fn_uuid(b->>'id'); v_kind text := crm.fn_s(b->>'kind', 20); v_name text := crm.fn_s(b->>'name', 160);
  v_gst text := upper(crm.fn_s(b->>'gstin', 15)); v_phone text; v_email text; v_out uuid; v_old jsonb;
BEGIN
  IF NOT crm.fn_can_edit_rates(st.role) THEN PERFORM crm.fn_fail(403, 'read_only', 'Your role can view suppliers but not change them.'); END IF;
  IF v_kind IS NULL OR v_kind NOT IN ('hotel', 'transporter', 'restaurant', 'activity', 'guide', 'dmc') THEN
    PERFORM crm.fn_fail(400, 'bad_kind', 'Choose what kind of supplier this is.'); END IF;
  IF v_name IS NULL THEN PERFORM crm.fn_fail(400, 'missing_name', 'Enter the supplier name.'); END IF;
  IF v_gst IS NOT NULL AND v_gst !~ '^[0-9]{2}[A-Z0-9]{10}[0-9A-Z]{3}($)' THEN
    PERFORM crm.fn_fail(400, 'bad_gstin', 'That GSTIN does not look right. It has 15 characters.'); END IF;
  IF crm.fn_s(b->>'phone', 30) IS NOT NULL THEN
    v_phone := crm.fn_norm_phone(b->>'phone');
    IF v_phone IS NULL THEN PERFORM crm.fn_fail(400, 'bad_phone', 'That phone number does not look right.'); END IF;
  END IF;
  IF crm.fn_s(b->>'email', 160) IS NOT NULL THEN
    v_email := crm.fn_norm_email(b->>'email');
    IF v_email IS NULL THEN PERFORM crm.fn_fail(400, 'bad_email', 'That email address does not look right.'); END IF;
  END IF;
  IF EXISTS (SELECT 1 FROM crm.supplier s WHERE s.org_id = st.org_id AND s.kind = v_kind AND lower(s.name) = lower(v_name) AND s.id IS DISTINCT FROM v_id) THEN
    PERFORM crm.fn_fail(409, 'duplicate', 'A supplier of this kind with this name already exists.'); END IF;
  IF v_id IS NULL THEN
    INSERT INTO crm.supplier (org_id, kind, name, city, state, gstin, contact_name, phone_e164, email, payment_terms, notes, active)
    VALUES (st.org_id, v_kind, v_name, crm.fn_s(b->>'city', 80), crm.fn_s(b->>'state', 80), v_gst, crm.fn_s(b->>'contact_name', 120),
            v_phone, v_email, crm.fn_s(b->>'payment_terms', 200), crm.fn_s(b->>'notes', 2000), COALESCE((b->>'active')::boolean, true))
    RETURNING id INTO v_out;
  ELSE
    SELECT to_jsonb(s) INTO v_old FROM crm.supplier s WHERE s.id = v_id AND s.org_id = st.org_id;
    IF v_old IS NULL THEN PERFORM crm.fn_fail(404, 'not_found', 'That supplier was not found.'); END IF;
    UPDATE crm.supplier SET kind = v_kind, name = v_name, city = crm.fn_s(b->>'city', 80), state = crm.fn_s(b->>'state', 80),
      gstin = v_gst, contact_name = crm.fn_s(b->>'contact_name', 120), phone_e164 = v_phone, email = v_email,
      payment_terms = crm.fn_s(b->>'payment_terms', 200), notes = crm.fn_s(b->>'notes', 2000),
      active = COALESCE((b->>'active')::boolean, active), updated_at = now()
    WHERE id = v_id RETURNING id INTO v_out;
    PERFORM crm.fn_event(st.org_id, 'supplier.changed', st.id, st.full_name, NULL, NULL, NULL,
      jsonb_build_object('supplier_id', v_out, 'before', v_old->>'name', 'after', v_name), true, 'TRAVELCRM-API-001', p_exec);
  END IF;
  RETURN jsonb_build_object('id', v_out);
END $fn$;

CREATE OR REPLACE FUNCTION crm.api_rate_list(st crm.staff, b jsonb) RETURNS jsonb LANGUAGE plpgsql STABLE AS $fn$
DECLARE v_type text := crm.fn_s(b->>'rate_type', 20); v_sup uuid := crm.fn_uuid(b->>'supplier_id'); v_q text := crm.fn_s(b->>'q', 80);
  v_lim int := COALESCE(crm.fn_int(b->>'limit', 1, 1000), 200);
BEGIN
  RETURN jsonb_build_object('rates', COALESCE((
    SELECT jsonb_agg(to_jsonb(x) ORDER BY x.rate_type, x.item, x.valid_from) FROM (
      SELECT r.id, r.rate_type, r.supplier_id, s.name AS supplier, r.item, r.band, r.meal_plan, r.audience, r.unit, r.price, r.currency,
             r.valid_from, r.valid_to, r.extra, r.active, r.upload_id
      FROM crm.rate r LEFT JOIN crm.supplier s ON s.id = r.supplier_id
      WHERE r.org_id = st.org_id AND r.active
        AND (v_type IS NULL OR r.rate_type = v_type)
        AND (v_sup IS NULL OR r.supplier_id = v_sup)
        AND (v_q IS NULL OR r.item ILIKE '%' || v_q || '%' OR s.name ILIKE '%' || v_q || '%')
      ORDER BY r.rate_type, r.item, r.valid_from LIMIT v_lim) x), '[]'::jsonb));
END $fn$;

CREATE OR REPLACE FUNCTION crm.api_rate_preview(st crm.staff, b jsonb) RETURNS jsonb LANGUAGE plpgsql STABLE AS $fn$
DECLARE v_type text := crm.fn_s(b->>'rate_type', 20);
BEGIN
  IF NOT crm.fn_can_edit_rates(st.role) THEN PERFORM crm.fn_fail(403, 'read_only', 'Your role can view rates but not upload them.'); END IF;
  RETURN crm.fn_rate_check(st.org_id, v_type, COALESCE(b->'rows', '[]'::jsonb), NULL);
END $fn$;

CREATE OR REPLACE FUNCTION crm.api_rate_save(st crm.staff, b jsonb, p_exec text) RETURNS jsonb LANGUAGE plpgsql AS $fn$
DECLARE v_type text := crm.fn_s(b->>'rate_type', 20); v_src text := CASE WHEN b->>'source' = 'form' THEN 'form' ELSE 'file' END;
BEGIN
  IF NOT crm.fn_can_edit_rates(st.role) THEN PERFORM crm.fn_fail(403, 'read_only', 'Your role can view rates but not upload them.'); END IF;
  IF crm.fn_rate_spec(v_type) IS NULL THEN PERFORM crm.fn_fail(400, 'unknown_rate_type', 'That rate type is not known.'); END IF;
  RETURN crm.fn_rate_save(st.org_id, v_type, COALESCE(b->'rows', '[]'::jsonb), v_src, crm.fn_s(b->>'file_name', 200),
                          st.id, st.full_name, p_exec, NULL);
END $fn$;

-- Edit = end the old rate and save the new one (the old row is kept). Pass id of the rate being changed.
-- Without id this is a plain add.
CREATE OR REPLACE FUNCTION crm.api_rate_edit(st crm.staff, b jsonb, p_exec text) RETURNS jsonb LANGUAGE plpgsql AS $fn$
DECLARE v_type text := crm.fn_s(b->>'rate_type', 20); v_id uuid := crm.fn_uuid(b->>'id'); v_row jsonb; v_msg text;
BEGIN
  IF NOT crm.fn_can_edit_rates(st.role) THEN PERFORM crm.fn_fail(403, 'read_only', 'Your role can view rates but not change them.'); END IF;
  IF crm.fn_rate_spec(v_type) IS NULL THEN PERFORM crm.fn_fail(400, 'unknown_rate_type', 'That rate type is not known.'); END IF;
  IF v_id IS NOT NULL AND NOT EXISTS (SELECT 1 FROM crm.rate WHERE id = v_id AND org_id = st.org_id AND active AND rate_type = v_type) THEN
    PERFORM crm.fn_fail(404, 'not_found', 'That rate was not found, or it was already ended.'); END IF;
  v_row := COALESCE(b->'row', '{}'::jsonb);
  IF crm.fn_rate_spec(v_type)->>'supplier' = 'none' THEN v_row := v_row - 'supplier'; END IF;
  -- a form save names the first problem in plain words, so the person sees what to change
  SELECT string_agg(x->>'message', ' ') INTO v_msg
  FROM jsonb_array_elements(COALESCE(crm.fn_rate_check(st.org_id, v_type, jsonb_build_array(v_row), v_id)->'rows'->0->'errors', '[]'::jsonb)) x;
  IF v_msg IS NOT NULL THEN PERFORM crm.fn_fail(422, 'row_invalid', v_msg); END IF;
  RETURN crm.fn_rate_save(st.org_id, v_type, jsonb_build_array(v_row), 'form', 'Form entry', st.id, st.full_name, p_exec, v_id);
END $fn$;

CREATE OR REPLACE FUNCTION crm.api_rate_deactivate(st crm.staff, b jsonb, p_exec text) RETURNS jsonb LANGUAGE plpgsql AS $fn$
DECLARE v_id uuid := crm.fn_uuid(b->>'id'); v_rate crm.rate%ROWTYPE;
BEGIN
  IF NOT crm.fn_can_edit_rates(st.role) THEN PERFORM crm.fn_fail(403, 'read_only', 'Your role can view rates but not change them.'); END IF;
  UPDATE crm.rate SET active = false, ended_at = clock_timestamp() WHERE id = v_id AND org_id = st.org_id AND active RETURNING * INTO v_rate;
  IF v_rate.id IS NULL THEN PERFORM crm.fn_fail(404, 'not_found', 'That rate was not found, or it was already ended.'); END IF;
  PERFORM crm.fn_event(st.org_id, 'rate.ended', st.id, st.full_name, NULL, NULL, NULL,
    jsonb_build_object('rate_id', v_rate.id, 'rate_type', v_rate.rate_type, 'item', v_rate.item), true, 'TRAVELCRM-API-001', p_exec);
  RETURN jsonb_build_object('id', v_rate.id, 'active', false);
END $fn$;

CREATE OR REPLACE FUNCTION crm.api_upload_list(st crm.staff, b jsonb) RETURNS jsonb LANGUAGE plpgsql STABLE AS $fn$
DECLARE v_type text := crm.fn_s(b->>'rate_type', 20);
BEGIN
  RETURN jsonb_build_object('uploads', COALESCE((
    SELECT jsonb_agg(to_jsonb(x) ORDER BY x.created_at DESC) FROM (
      SELECT u.id, u.rate_type, u.source, u.file_name, u.row_count, u.saved_by_label, u.created_at,
             (SELECT count(*)::int FROM crm.rate r WHERE r.upload_id = u.id AND r.active) AS rates_active
      FROM crm.rate_upload u WHERE u.org_id = st.org_id AND (v_type IS NULL OR u.rate_type = v_type)
      ORDER BY u.created_at DESC LIMIT 100) x), '[]'::jsonb));
END $fn$;

-- ---------------------------------------------------------------- dispatcher (replaces the 002 version; same cases plus the rate actions)
CREATE OR REPLACE FUNCTION crm.api(p jsonb) RETURNS jsonb LANGUAGE plpgsql AS $fn$
DECLARE
  ctx jsonb := COALESCE(p->'ctx', '{}'::jsonb); v_action text := crm.fn_s(p->>'action', 40);
  b jsonb := CASE WHEN jsonb_typeof(p->'body') = 'object' THEN p->'body' ELSE '{}'::jsonb END;
  v_exec text := crm.fn_s(p->>'execution_id', 60); v_email text := crm.fn_norm_email(ctx->>'email');
  v_org uuid; st crm.staff%ROWTYPE; res jsonb; v_parts text[]; v_state text; v_msg text; v_where text; l crm.lead%ROWTYPE;
BEGIN
  IF v_email IS NULL THEN RETURN jsonb_build_object('status', 401, 'body', jsonb_build_object('error', 'signed_out', 'message', 'Sign in to NegoTrip HQ first.')); END IF;
  SELECT id INTO v_org FROM crm.org WHERE code = 'NEGOTRIP';
  INSERT INTO crm.staff (org_id, email, full_name, role, hq_member_id, last_seen_at)
  VALUES (v_org, v_email, COALESCE(crm.fn_s(ctx->>'name', 120), v_email),
          CASE ctx->>'hq_role' WHEN 'owner' THEN 'super_admin' WHEN 'manager' THEN 'sales_manager' ELSE 'sales_executive' END,
          crm.fn_s(ctx->>'hq_id', 60), now())
  ON CONFLICT (org_id, lower(email)) DO UPDATE SET last_seen_at = now(), hq_member_id = EXCLUDED.hq_member_id,
    role = CASE WHEN EXCLUDED.role = 'super_admin' THEN 'super_admin' ELSE crm.staff.role END,
    active = CASE WHEN EXCLUDED.role = 'super_admin' THEN true ELSE crm.staff.active END
  RETURNING * INTO st;
  IF NOT st.active THEN
    RETURN jsonb_build_object('status', 403, 'body', jsonb_build_object('error', 'paused', 'message', 'Your CRM access is paused. Ask the owner to turn it back on.'));
  END IF;

  BEGIN
    CASE v_action
      WHEN 'bootstrap' THEN res := crm.api_bootstrap(st);
      WHEN 'leads_list' THEN res := crm.api_leads_list(st, b);
      WHEN 'lead_create' THEN res := crm.api_lead_create(st, b, v_exec);
      WHEN 'lead_get' THEN res := crm.api_lead_get(st, b);
      WHEN 'lead_update' THEN res := crm.api_lead_update(st, b, v_exec);
      WHEN 'lead_set_status' THEN res := crm.api_lead_set_status(st, b, v_exec);
      WHEN 'lead_assign' THEN res := crm.api_lead_assign(st, b, v_exec);
      WHEN 'lead_note_add' THEN res := crm.api_lead_note_add(st, b, v_exec);
      WHEN 'lead_rescore' THEN
        l := crm.fn_lead_guard(st, crm.fn_uuid(b->>'id'), true);
        res := jsonb_build_object('score', crm.fn_lead_score(l.id));
      WHEN 'duplicate_decide' THEN res := crm.api_duplicate_decide(st, b, v_exec);
      WHEN 'tasks_list' THEN res := crm.api_tasks_list(st, b);
      WHEN 'task_create' THEN res := crm.api_task_create(st, b, v_exec);
      WHEN 'task_update' THEN res := crm.api_task_update(st, b, v_exec);
      WHEN 'customers_list' THEN res := crm.api_customers_list(st, b);
      WHEN 'customer_get' THEN res := crm.api_customer_get(st, b);
      WHEN 'customer_update' THEN res := crm.api_customer_update(st, b, v_exec);
      WHEN 'traveller_save' THEN res := crm.api_traveller_save(st, b, v_exec);
      WHEN 'staff_admin_list' THEN res := crm.api_staff_admin_list(st);
      WHEN 'staff_update' THEN res := crm.api_staff_update(st, b, v_exec);
      WHEN 'rate_spec' THEN res := crm.api_rate_spec();
      WHEN 'supplier_list' THEN res := crm.api_supplier_list(st, b);
      WHEN 'supplier_get' THEN res := crm.api_supplier_get(st, b);
      WHEN 'supplier_save' THEN res := crm.api_supplier_save(st, b, v_exec);
      WHEN 'rate_list' THEN res := crm.api_rate_list(st, b);
      WHEN 'rate_preview' THEN res := crm.api_rate_preview(st, b);
      WHEN 'rate_save' THEN res := crm.api_rate_save(st, b, v_exec);
      WHEN 'rate_edit' THEN res := crm.api_rate_edit(st, b, v_exec);
      WHEN 'rate_deactivate' THEN res := crm.api_rate_deactivate(st, b, v_exec);
      WHEN 'upload_list' THEN res := crm.api_upload_list(st, b);
      ELSE RETURN jsonb_build_object('status', 400, 'body', jsonb_build_object('error', 'unknown_action', 'message', 'The CRM does not know that request.'));
    END CASE;
  EXCEPTION
    WHEN SQLSTATE 'CRM01' THEN
      v_parts := string_to_array(SQLERRM, '|');
      RETURN jsonb_build_object('status', COALESCE(crm.fn_int(v_parts[1], 400, 599), 400),
        'body', jsonb_build_object('error', COALESCE(v_parts[2], 'failed'), 'message', COALESCE(array_to_string(v_parts[3:], '|'), 'That did not work.')));
    WHEN OTHERS THEN
      GET STACKED DIAGNOSTICS v_state = RETURNED_SQLSTATE, v_msg = MESSAGE_TEXT, v_where = PG_EXCEPTION_CONTEXT;
      INSERT INTO crm.error_log (org_id, workflow, execution_id, node, error_class, http_status, message, detail)
      VALUES (v_org, 'TRAVELCRM-API-001', v_exec, 'crm.api', 'database', 500, left(v_msg, 1500),
              jsonb_build_object('action', v_action, 'sqlstate', v_state, 'where', left(v_where, 1500), 'staff_id', st.id));
      RETURN jsonb_build_object('status', 500, 'body', jsonb_build_object('error', 'server_error', 'message', 'Something went wrong on our side. It has been logged.'));
  END;
  RETURN jsonb_build_object('status', 200, 'body', jsonb_build_object('ok', true) || res);
END $fn$;

INSERT INTO crm.schema_migration (filename, note) VALUES ('005_supplier_rates.sql', 'Roadmap Step 2: supplier master, rate upload with checks and versions, rate edits that keep history, rate actions in crm.api')
ON CONFLICT (filename) DO NOTHING;
