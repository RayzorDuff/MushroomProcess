-- Ingredient to ERP Item links and receipt projection (#84). Synthetic data only. Rolled back.
-- Run from the repository root: the contract example is shared with RootedOps.
\set ON_ERROR_STOP on
\set contract `cat schema/pgsql/tests/fixtures/purchase_receipt_lines.json`
BEGIN;
CREATE TEMP TABLE fx(body jsonb);
INSERT INTO fx VALUES (:'contract');
INSERT INTO public.ingredients (ingredient_id, name) VALUES
  ('ING-T122-SOY', 'T122 soy hulls'), ('ING-T122-MALT', 'T122 malt'), ('ING-T122-TWEEN', 'T122 tween'), ('ING-T122-BAG', 'T122 bagged');
SELECT public.mp_setting_grant_admin('t122@example.test', 'test', 'synthetic');

CREATE FUNCTION pg_temp.expect(label text, got anyelement, want anyelement) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  IF got IS DISTINCT FROM want THEN RAISE EXCEPTION '%: expected %, got %', label, want, got; END IF;
END $$;
CREATE FUNCTION pg_temp.refuses(label text, statement text, pattern text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  BEGIN
    EXECUTE statement;
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM !~ pattern THEN RAISE EXCEPTION '%: unexpected refusal: %', label, SQLERRM; END IF;
    RETURN;
  END;
  RAISE EXCEPTION '%: was not refused', label;
END $$;
CREATE FUNCTION pg_temp.ing(code text) RETURNS bigint LANGUAGE sql AS $$
  SELECT nocopk FROM public.ingredients WHERE ingredient_id = 'ING-T122-' || code $$;
CREATE FUNCTION pg_temp.link(code text, item text, uom text, act text DEFAULT 'link') RETURNS jsonb LANGUAGE sql AS $$
  SELECT public.mp_ingredient_link_item(jsonb_build_object('action', act, 'ingredient_id', pg_temp.ing(code), 'erp_item_code', item,
    'canonical_uom', uom, 'operator', 't122@example.test', 'reason', 'test')) $$;
CREATE FUNCTION pg_temp.start(key text, company text DEFAULT 'Synthetic Farm') RETURNS jsonb LANGUAGE sql AS $$
  SELECT public.mp_ingredient_receipt_run_begin(jsonb_build_object('request_key', key, 'erp_company', company,
    'posted_from', '2026-11-01', 'posted_to', '2026-11-20', 'operator', 't122@example.test')) $$;
-- One refresh: the shared example, changed by the test, as the answer to this run.
CREATE FUNCTION pg_temp.refresh(key text, seen text, lines jsonb) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE b jsonb := pg_temp.start(key);
BEGIN
  RETURN public.mp_ingredient_receipts_project((b->>'run_id')::uuid, (b->>'attempt')::integer,
    (SELECT body FROM fx) || jsonb_build_object('observed_at', seen, 'lines', lines, 'query', b->'request'));
END $$;
CREATE FUNCTION pg_temp.lines() RETURNS jsonb LANGUAGE sql AS $$ SELECT body->'lines' FROM fx $$;
CREATE FUNCTION pg_temp.hold(row_name text) RETURNS text LANGUAGE sql AS $$
  SELECT COALESCE(hold_code, state) FROM public.mp_ingredient_receipts WHERE erp_receipt_row = row_name $$;
CREATE FUNCTION pg_temp.stock() RETURNS text LANGUAGE sql AS $$
  SELECT string_agg(concat_ws(' ', erp_receipt_row, container_no, quantity, canonical_uom, erp_batch_no, available), E'\n' ORDER BY erp_receipt_row, container_no)
  FROM public.v_mp_ingredient_inventory WHERE erp_company = 'Synthetic Farm' $$;

-- Links: optional, one to one, repeatable, authorized.
SELECT pg_temp.refuses('no links', $$SELECT pg_temp.start('t122-none')$$, 'No Ingredient is linked');
SELECT pg_temp.expect('link', pg_temp.link('SOY', 'SYN-SOY', 'g')->>'changed', 'true');
SELECT pg_temp.expect('link again', pg_temp.link('SOY', 'SYN-SOY', 'g')->>'changed', 'false');
SELECT pg_temp.refuses('second item', $$SELECT pg_temp.link('SOY', 'SYN-OTHER', 'g')$$, 'unlink it first');
SELECT pg_temp.refuses('second ingredient', $$SELECT pg_temp.link('MALT', 'SYN-SOY', 'g')$$, 'another Ingredient');
SELECT pg_temp.refuses('unit', $$SELECT pg_temp.link('MALT', 'SYN-MALT', 'lb')$$, 'g, mL or each');
SELECT pg_temp.refuses('operator', $$SELECT public.mp_ingredient_link_item('{"action":"link","operator":"stranger@example.test"}')$$, 'not permitted');
SELECT pg_temp.refuses('no operator', $$SELECT public.mp_ingredient_receipt_run_begin('{}')$$, 'not permitted');
SELECT pg_temp.link('MALT', 'SYN-MALT', 'g'), pg_temp.link('TWEEN', 'SYN-TWEEN', 'mL'), pg_temp.link('BAG', 'SYN-BAGGED', 'g');

-- First refresh, from the shared example exactly as RootedOps produces it.
DO $$
DECLARE b jsonb := pg_temp.start('t122-first'); res jsonb; run uuid := (b->>'run_id')::uuid;
BEGIN
  PERFORM pg_temp.expect('request equals the example', b->'request', (SELECT body->'query' FROM fx));
  res := public.mp_ingredient_receipts_project(run, 1, (SELECT body FROM fx));
  PERFORM pg_temp.expect('status', res->>'status', 'attention');
  PERFORM pg_temp.expect('new', (res->>'new')::int, 4);
  PERFORM pg_temp.expect('one hold', jsonb_array_length(res->'held'), 1);
  PERFORM pg_temp.expect('late duplicate', public.mp_ingredient_receipts_project(run, 1, (SELECT body FROM fx)), res || '{"replayed": true}');
  PERFORM pg_temp.expect('same key', pg_temp.start('t122-first')->'result', res);
END $$;
-- 2 Bag x 50 Pound x 453.59237 g; one container for each batch; 1 US gallon; a Bag has no fixed weight.
SELECT pg_temp.expect('inventory', pg_temp.stock(),
  E'synrow0001 1 45359.237 g t\nsynrow0002 1 6000.000 g SYN-BATCH-A t\nsynrow0002 2 4000.000 g SYN-BATCH-B t\nsynrow0003 1 3785.412 mL SYN-BATCH-T t');
SELECT pg_temp.expect('missing conversion', pg_temp.hold('synrow0004'), 'uom_conversion_missing');
SELECT pg_temp.expect('provenance', (SELECT concat_ws('|', source_key, erp_supplier, received_quantity, received_uom, erp_conversion_factor,
    stock_quantity, stock_uom, canonical_factor, erp_time_zone, received_at AT TIME ZONE 'UTC', posting_date)
  FROM public.mp_ingredient_receipts WHERE erp_receipt_row = 'synrow0001'),
  'erpnext:Synthetic Farm:Purchase Receipt:SYN-PRE-0001:synrow0001|SYN-SUP-1|2|Bag|50|100|Pound|453.59237|America/Denver|2026-11-02 16:30:00|2026-11-02');

-- Repeating a refresh creates nothing. Adding the conversion releases only the held line.
SELECT pg_temp.expect('repeat', (pg_temp.refresh('t122-repeat', '2026-11-20T18:05:00Z', pg_temp.lines())->>'new')::int, 0);
SELECT pg_temp.refuses('exact units', $$SELECT public.mp_ingredient_set_conversion(jsonb_build_object('ingredient_id', pg_temp.ing('BAG'),
  'source_uom', 'Pound', 'factor', '500', 'basis', 'x', 'operator', 't122@example.test'))$$, 'exact definition');
SELECT public.mp_ingredient_set_conversion(jsonb_build_object('ingredient_id', pg_temp.ing('BAG'), 'source_uom', 'Bag', 'factor', '1000.0005',
  'basis', 'label', 'operator', 't122@example.test'));
SELECT pg_temp.expect('released', pg_temp.refresh('t122-conversion', '2026-11-20T18:10:00Z', pg_temp.lines())->>'status', 'succeeded');
SELECT pg_temp.expect('rounded once', (SELECT quantity FROM public.v_mp_ingredient_inventory WHERE erp_receipt_row = 'synrow0004'), 4000.002);
-- A later conversion does not change received stock.
SELECT public.mp_ingredient_set_conversion(jsonb_build_object('ingredient_id', pg_temp.ing('BAG'), 'source_uom', 'Bag', 'factor', '900',
  'basis', 'label 2', 'operator', 't122@example.test'));
SELECT pg_temp.refresh('t122-later-factor', '2026-11-20T18:11:00Z', pg_temp.lines());
SELECT pg_temp.expect('factor kept', (SELECT quantity FROM public.v_mp_ingredient_inventory WHERE erp_receipt_row = 'synrow0004'), 4000.002);
SELECT pg_temp.expect('containers', (SELECT count(*)::int FROM public.mp_ingredient_inventory), 5);

-- Status and names may change. Return, cancellation, deletion and changed facts hold the line; each clears when ERPNext is right again.
SELECT pg_temp.expect('status only', pg_temp.refresh('t122-status', '2026-11-20T18:12:00Z',
  jsonb_set(jsonb_set(pg_temp.lines(), '{0,erp_status}', '"Completed"'), '{0,supplier_name}', '"Renamed"'))->>'status', 'succeeded');
SELECT pg_temp.refresh('t122-bad', '2026-11-20T18:20:00Z', jsonb_set(jsonb_set(jsonb_set(pg_temp.lines() - 3,
  '{0,returned_qty}', '"1"'), '{1,docstatus}', '2'), '{2,qty}', '"3"'));
SELECT pg_temp.expect('return', pg_temp.hold('synrow0001'), 'erp_return');
SELECT pg_temp.expect('cancelled', pg_temp.hold('synrow0002'), 'erp_cancelled');
SELECT pg_temp.expect('changed', pg_temp.hold('synrow0003'), 'source_changed');
SELECT pg_temp.expect('missing', pg_temp.hold('synrow0004'), 'erp_missing');
SELECT pg_temp.expect('nothing available', (SELECT count(*)::int FROM public.v_mp_ingredient_inventory WHERE available), 0);
SELECT pg_temp.expect('quantities kept', (SELECT received_quantity FROM public.mp_ingredient_receipts WHERE erp_receipt_row = 'synrow0003'), 1::numeric);
SELECT pg_temp.refuses('quantity change', $$SELECT public.mp_ingredient_receipt_accept_source(
  '{"source_key":"erpnext:Synthetic Farm:Purchase Receipt:SYN-PRE-0002:synrow0003","operator":"t122@example.test","reason":"x"}')$$, 'cancel and amend');
-- An older answer that arrives late must not release them.
SELECT pg_temp.expect('stale', (pg_temp.refresh('t122-stale', '2026-11-20T18:15:00Z', pg_temp.lines())->>'stale')::int, 3);
SELECT pg_temp.expect('still cancelled', pg_temp.hold('synrow0002'), 'erp_cancelled');
SELECT pg_temp.expect('recovered', pg_temp.refresh('t122-good', '2026-11-20T18:30:00Z', pg_temp.lines())->>'status', 'succeeded');
SELECT pg_temp.expect('no duplicates', (SELECT count(*)::int FROM public.mp_ingredient_inventory), 5);

-- A rename is accepted deliberately.
SELECT pg_temp.refresh('t122-rename', '2026-11-20T18:40:00Z', jsonb_set(pg_temp.lines(), '{0,supplier}', '"SYN-SUP-1B"'));
SELECT pg_temp.expect('rename held', pg_temp.hold('synrow0001'), 'source_changed');
SELECT public.mp_ingredient_receipt_accept_source('{"source_key":"erpnext:Synthetic Farm:Purchase Receipt:SYN-PRE-0001:synrow0001","operator":"t122@example.test","reason":"renamed"}');
SELECT pg_temp.refresh('t122-renamed', '2026-11-20T18:41:00Z', jsonb_set(pg_temp.lines(), '{0,supplier}', '"SYN-SUP-1B"'));
SELECT pg_temp.expect('rename released', pg_temp.hold('synrow0001'), 'ready');

-- Containers split deliberately, exactly and once.
CREATE FUNCTION pg_temp.split(parts text) RETURNS jsonb LANGUAGE sql AS $$
  SELECT public.mp_ingredient_receipt_split(jsonb_build_object('operator', 't122@example.test', 'parts', parts::jsonb, 'inventory_id',
    (SELECT inventory_id FROM public.mp_ingredient_inventory c JOIN public.mp_ingredient_receipts USING (receipt_id)
     WHERE erp_receipt_row = 'synrow0001' AND container_no = 1))) $$;
SELECT pg_temp.refuses('inexact split', $$SELECT pg_temp.split('[{"quantity":22679.618},{"quantity":22679.618}]')$$, 'exactly 45359.237');
SELECT pg_temp.refuses('too fine', $$SELECT pg_temp.split('[{"quantity":22679.6185},{"quantity":22679.6185}]')$$, '3 decimals');
SELECT pg_temp.expect('split', pg_temp.split('[{"quantity":22679.619,"vendor_lot_no":"LOT-A"},{"quantity":22679.618,"vendor_lot_no":"LOT-B"}]')->>'replayed', 'false');
SELECT pg_temp.expect('split retry', pg_temp.split('[{"quantity":22679.619,"vendor_lot_no":"LOT-A"},{"quantity":22679.618,"vendor_lot_no":"LOT-B"}]')->>'replayed', 'true');
SELECT pg_temp.refuses('other split', $$SELECT pg_temp.split('[{"quantity":45359.237}]')$$, 'split differently');
SELECT pg_temp.expect('split total', (SELECT sum(quantity) FROM public.v_mp_ingredient_inventory WHERE erp_receipt_row = 'synrow0001'), 45359.237);

-- ERP quantities that contradict each other, and lines with nothing received.
SELECT pg_temp.refresh('t122-odd', '2026-11-20T18:50:00Z', (SELECT jsonb_agg(l) FROM (
  SELECT jsonb_array_elements(pg_temp.lines()) UNION ALL
  SELECT pg_temp.lines()->0 || jsonb_build_object('row', r, 'source_key', 'erpnext:Synthetic Farm:Purchase Receipt:SYN-PRE-0001:' || r) || c::jsonb
  FROM (VALUES ('odd1', '{"stock_qty":"99"}'), ('odd2', '{"batches":[{"batch_no":"B","stock_qty":"99"}]}'),
    ('odd3', '{"qty":"0.000000001","stock_qty":"0.000000001","conversion_factor":"1"}'),
    ('odd4', '{"docstatus":2}'), ('odd5', '{"qty":"0","stock_qty":"0"}')) v(r, c)) AS t(l)));
SELECT pg_temp.expect('contradictions', (SELECT string_agg(erp_receipt_row || ' ' || hold_code, ', ' ORDER BY erp_receipt_row)
  FROM public.mp_ingredient_receipts WHERE erp_receipt_row LIKE 'odd%'), 'odd1 erp_quantity_mismatch, odd2 batch_quantity_mismatch, odd3 quantity_too_small');

-- Unlinking keeps the received stock, and a cancellation is still seen.
SELECT pg_temp.link('MALT', NULL, NULL, 'unlink');
SELECT pg_temp.expect('unlinked item still read', pg_temp.start('t122-unlinked')->'request'->'item_codes' ? 'SYN-MALT', true);
SELECT pg_temp.refuses('unit change', $$SELECT pg_temp.link('MALT', 'SYN-MALT-2', 'each')$$, 'already uses another unit');

-- Failures are recorded, a retry uses the same run, and a late answer of the lost attempt is refused.
DO $$
DECLARE b jsonb := pg_temp.start('t122-fail'); run uuid := (b->>'run_id')::uuid; good jsonb; c text;
BEGIN
  PERFORM pg_temp.expect('failure', public.mp_ingredient_receipt_run_fail(run, 1, 'ERPNext answered 502')->>'status', 'failed');
  PERFORM pg_temp.expect('recorded', (SELECT last_error FROM public.mp_ingredient_receipt_runs WHERE run_id = run), 'ERPNext answered 502');
  b := pg_temp.start('t122-fail');
  PERFORM pg_temp.expect('same run', b->>'run_id', run::text);
  PERFORM pg_temp.expect('attempt', (b->>'attempt')::int, 2);
  good := (SELECT body FROM fx) || jsonb_build_object('query', b->'request', 'observed_at', '2026-11-20T19:00:00Z');
  PERFORM pg_temp.refuses('late answer', format('SELECT public.mp_ingredient_receipts_project(%L, 1, %L)', run, good), 'replaced');
  PERFORM pg_temp.expect('late failure', public.mp_ingredient_receipt_run_fail(run, 1, 'late')->>'status', 'ignored');
  FOREACH c IN ARRAY ARRAY['{"version":2}', '{"complete":false}', '{"contract":"other"}', '{"lines":{}}', '{"observed_at":"2026-11-20T19:00:00"}',
      '{"observed_at":"2099-01-01T00:00:00Z"}', '{"query":{"company":"Other"}}', '{"source":{"system":"erpnext"}}'] LOOP
    PERFORM pg_temp.refuses(c, format('SELECT public.mp_ingredient_receipts_project(%L, 2, %L)', run, good || c::jsonb), 'snapshot|request');
  END LOOP;
  FOREACH c IN ARRAY ARRAY['{"qty":2}', '{"qty":"-1"}', '{"qty":"NaN"}', '{"uom":""}', '{"docstatus":0}', '{"item_code":"OTHER"}', '{"row":"x"}',
      '{"posting_date":"2026-12-01"}', '{"received_at":"2026-11-02T09:30:00"}', '{"batches":[{"batch_no":"","stock_qty":"1"}]}'] LOOP
    PERFORM pg_temp.refuses(c, format('SELECT public.mp_ingredient_receipts_project(%L, 2, %L)', run,
      jsonb_set(good, '{lines,0}', good->'lines'->0 || c::jsonb)), 'Invalid receipt line');
  END LOOP;
  PERFORM pg_temp.refuses('sent twice', format('SELECT public.mp_ingredient_receipts_project(%L, 2, %L)', run,
    jsonb_set(good, '{lines,1}', good->'lines'->0)), 'sent twice');
  PERFORM pg_temp.refuses('key reuse', $q$SELECT pg_temp.start('t122-fail', 'Other Farm')$q$, 'another company');
END $$;

-- Another company with the same receipt name and row is another source.
DO $$
DECLARE b jsonb := pg_temp.start('t122-company', 'Other Farm'); res jsonb;
BEGIN
  res := public.mp_ingredient_receipts_project((b->>'run_id')::uuid, 1, (SELECT body FROM fx) || jsonb_build_object('query', b->'request',
    'lines', replace((pg_temp.lines() - 3 - 2 - 1)::text, 'Synthetic Farm', 'Other Farm')::jsonb));
  PERFORM pg_temp.expect('other company', (res->>'new')::int, 1);
  PERFORM pg_temp.expect('two sources', (SELECT count(*)::int FROM public.mp_ingredient_receipts WHERE erp_receipt_row = 'synrow0001'), 2);
END $$;
SELECT pg_temp.refuses('history', 'UPDATE public.mp_ingredient_receipt_events SET actor = actor', 'append-only');
SELECT pg_temp.expect('no public access', (SELECT count(*)::int FROM pg_proc p, LATERAL aclexplode(COALESCE(p.proacl, acldefault('f', p.proowner))) a
  WHERE p.pronamespace = 'public'::regnamespace AND p.proname LIKE 'mp\_ingredient\_%' AND p.proname <> 'mp_ingredient_admin_save' AND a.grantee = 0), 0);
SELECT pg_temp.expect('no money columns', (SELECT count(*)::int FROM information_schema.columns WHERE table_schema = 'public'
  AND table_name LIKE 'mp\_ingredient\_%' AND column_name ~ 'price|cost|amount|rate$|invoice|payable'), 0);
ROLLBACK;
