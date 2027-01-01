-- 122_ingredient_receipts.sql
-- Issue #84, RootedOps #1: link Ingredients to ERPNext Items and project received
-- Purchase Receipt lines into traceable ingredient inventory.
--
--   * ERPNext owns purchasing, suppliers, cost and valuation. No price, invoice,
--     payable or second supplier list is stored here.
--   * n8n carries the versioned RootedOps contract rootedops.purchase_receipt_lines;
--     this migration owns the durable state, the attempts and the errors.
--   * One ERP receipt line is one row here, however often it is read. Several
--     containers of one line exist only through a deliberate, exact split.
--   * Quantities are never guessed. A missing link or conversion, a changed source,
--     a return or a cancellation holds the line with a named reason.
--   * Recipe consumption is not part of this migration.

BEGIN;
SET LOCAL lock_timeout = '10s';
SELECT pg_advisory_xact_lock(520122);

DO $prerequisites$
BEGIN
  IF to_regclass('public.ingredients') IS NULL
     OR to_regprocedure('public.mp_setting_has_permission(text,text)') IS NULL
     OR to_regprocedure('public.mp_normalize_operator_identity(text)') IS NULL THEN
    RAISE EXCEPTION '122 needs the Ingredient model (033) and application settings (108)';
  END IF;
  IF to_regclass('public.mp_ingredient_receipts') IS NOT NULL THEN
    RAISE EXCEPTION '122 is already installed';
  END IF;
END;
$prerequisites$;

-- ---------------------------------------------------------------------------
-- 1. Ingredient to ERP Item, and units
-- ---------------------------------------------------------------------------
CREATE TABLE public.mp_ingredient_erp_items (
  link_id bigserial PRIMARY KEY,
  ingredient_id bigint NOT NULL REFERENCES public.ingredients(nocopk) ON DELETE RESTRICT,
  erp_item_code text NOT NULL CHECK (erp_item_code = btrim(erp_item_code) AND erp_item_code <> ''),
  canonical_uom text NOT NULL CHECK (canonical_uom IN ('g', 'mL', 'each')),
  linked_at timestamptz NOT NULL DEFAULT now(),
  linked_by text NOT NULL,
  reason text NOT NULL CHECK (btrim(reason) <> ''),
  unlinked_at timestamptz,
  unlinked_by text,
  unlink_reason text,
  CHECK ((unlinked_at IS NULL) = (unlinked_by IS NULL))
);
CREATE UNIQUE INDEX uq_mp_ingredient_erp_items_ingredient
  ON public.mp_ingredient_erp_items (ingredient_id) WHERE unlinked_at IS NULL;
CREATE UNIQUE INDEX uq_mp_ingredient_erp_items_item
  ON public.mp_ingredient_erp_items (erp_item_code) WHERE unlinked_at IS NULL;
COMMENT ON TABLE public.mp_ingredient_erp_items IS
  'Optional link of an Ingredient to one ERPNext Item code, with the unit recipes use. Ended links stay as history (#84).';

CREATE TABLE public.mp_ingredient_uom_conversions (
  conversion_id bigserial PRIMARY KEY,
  ingredient_id bigint REFERENCES public.ingredients(nocopk) ON DELETE RESTRICT,
  source_uom text NOT NULL CHECK (source_uom = btrim(source_uom) AND source_uom <> ''),
  canonical_uom text NOT NULL CHECK (canonical_uom IN ('g', 'mL', 'each')),
  factor numeric NOT NULL CHECK (factor > 0 AND factor < 1e12),
  basis text NOT NULL CHECK (btrim(basis) <> ''),
  created_at timestamptz NOT NULL DEFAULT now(),
  created_by text NOT NULL,
  ended_at timestamptz,
  ended_by text
);
CREATE UNIQUE INDEX uq_mp_ingredient_uom_conversions
  ON public.mp_ingredient_uom_conversions (COALESCE(ingredient_id, 0), source_uom, canonical_uom) WHERE ended_at IS NULL;
COMMENT ON TABLE public.mp_ingredient_uom_conversions IS
  'canonical quantity = ERP stock quantity x factor. Rows without an ingredient are exact definitions; a container unit such as Bag needs a row for its own ingredient (#84).';

-- Exact definitions, under the unit names that ERPNext installs.
INSERT INTO public.mp_ingredient_uom_conversions (source_uom, canonical_uom, factor, basis, created_by) VALUES
  ('Gram', 'g', 1, 'identity', 'migration 122'),
  ('Milligram', 'g', 0.001, 'SI', 'migration 122'),
  ('Kg', 'g', 1000, 'SI', 'migration 122'),
  ('Tonne', 'g', 1000000, 'SI', 'migration 122'),
  ('Pound', 'g', 453.59237, 'International avoirdupois pound', 'migration 122'),
  ('Ounce', 'g', 28.349523125, 'International avoirdupois ounce', 'migration 122'),
  ('Millilitre', 'mL', 1, 'identity', 'migration 122'),
  ('Litre', 'mL', 1000, 'SI', 'migration 122'),
  ('Gallon Liquid (US)', 'mL', 3785.411784, 'US liquid gallon, 231 cubic inches', 'migration 122'),
  ('Quart Liquid (US)', 'mL', 946.352946, 'US liquid quart', 'migration 122'),
  ('Pint, Liquid (US)', 'mL', 473.176473, 'US liquid pint', 'migration 122'),
  ('Fluid Ounce (US)', 'mL', 29.5735295625, 'US fluid ounce', 'migration 122'),
  ('Nos', 'each', 1, 'identity', 'migration 122'),
  ('Unit', 'each', 1, 'identity', 'migration 122');

-- ---------------------------------------------------------------------------
-- 2. Runs, receipt lines, containers and history
-- ---------------------------------------------------------------------------
CREATE TABLE public.mp_ingredient_receipt_runs (
  run_id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  request_key text NOT NULL UNIQUE CHECK (btrim(request_key) <> '' AND length(request_key) <= 200),
  erp_company text NOT NULL CHECK (btrim(erp_company) <> ''),
  posted_from date NOT NULL,
  posted_to date NOT NULL,
  item_codes text[] NOT NULL CHECK (cardinality(item_codes) > 0),
  status text NOT NULL DEFAULT 'running' CHECK (status IN ('running', 'succeeded', 'attention', 'failed')),
  attempts integer NOT NULL DEFAULT 1 CHECK (attempts > 0),
  requested_by text NOT NULL,
  started_at timestamptz NOT NULL DEFAULT now(),
  finished_at timestamptz,
  last_error text,
  result jsonb,
  CHECK (posted_to >= posted_from AND posted_to - posted_from < 92)
);
COMMENT ON TABLE public.mp_ingredient_receipt_runs IS
  'One requested refresh of ERPNext receipt lines. run_id is the correlation ID in n8n and ERPNext. A retry keeps the row and counts the attempt (#84).';

CREATE TABLE public.mp_ingredient_receipts (
  receipt_id bigserial PRIMARY KEY,
  erp_company text NOT NULL,
  erp_receipt text NOT NULL,
  erp_receipt_row text NOT NULL,
  source_key text NOT NULL UNIQUE,
  ingredient_id bigint REFERENCES public.ingredients(nocopk) ON DELETE RESTRICT,
  -- The purchase as first received. Changes only through mp_ingredient_receipt_accept_source.
  facts jsonb NOT NULL,
  erp_item_code text NOT NULL,
  erp_supplier text NOT NULL,
  erp_warehouse text NOT NULL,
  received_quantity numeric NOT NULL CHECK (received_quantity > 0),
  received_uom text NOT NULL,
  erp_conversion_factor numeric NOT NULL CHECK (erp_conversion_factor > 0),
  stock_quantity numeric NOT NULL CHECK (stock_quantity > 0),
  stock_uom text NOT NULL,
  posting_date date NOT NULL,
  received_at timestamptz NOT NULL,
  -- What ERPNext says now.
  observed_facts jsonb NOT NULL,
  observed_at timestamptz NOT NULL,
  erp_item_name text,
  erp_description text,
  erp_supplier_name text,
  erp_docstatus smallint NOT NULL,
  erp_status text,
  erp_rejected_quantity numeric NOT NULL DEFAULT 0,
  erp_returned_quantity numeric NOT NULL DEFAULT 0,
  erp_modified_at timestamptz NOT NULL,
  erp_time_zone text NOT NULL,
  -- The conversion that was used, fixed when the containers are created.
  canonical_uom text,
  canonical_factor numeric,
  canonical_quantity numeric(18,3),
  state text NOT NULL CHECK (state IN ('ready', 'held')),
  hold_code text,
  hold_detail text,
  first_run_id uuid NOT NULL REFERENCES public.mp_ingredient_receipt_runs(run_id),
  last_run_id uuid NOT NULL REFERENCES public.mp_ingredient_receipt_runs(run_id),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (erp_company, erp_receipt, erp_receipt_row),
  CHECK (source_key = 'erpnext:' || erp_company || ':Purchase Receipt:' || erp_receipt || ':' || erp_receipt_row),
  CHECK ((state = 'held') = (hold_code IS NOT NULL)),
  CHECK (state = 'held' OR (canonical_quantity > 0 AND canonical_uom IS NOT NULL AND ingredient_id IS NOT NULL))
);
CREATE INDEX ix_mp_ingredient_receipts_window ON public.mp_ingredient_receipts (erp_company, posting_date);
CREATE INDEX ix_mp_ingredient_receipts_ingredient ON public.mp_ingredient_receipts (ingredient_id);
COMMENT ON TABLE public.mp_ingredient_receipts IS
  'One ERPNext Purchase Receipt line for a linked Ingredient. ERPNext remains the commercial record (#84).';

CREATE TABLE public.mp_ingredient_inventory (
  inventory_id bigserial PRIMARY KEY,
  receipt_id bigint NOT NULL REFERENCES public.mp_ingredient_receipts(receipt_id) ON DELETE RESTRICT,
  container_no integer NOT NULL CHECK (container_no > 0),
  split_from bigint REFERENCES public.mp_ingredient_inventory(inventory_id) ON DELETE RESTRICT,
  erp_batch_no text,
  vendor_lot_no text,
  quantity numeric(18,3) NOT NULL CHECK (quantity > 0),
  split_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now(),
  created_by text NOT NULL,
  UNIQUE (receipt_id, container_no)
);
CREATE INDEX ix_mp_ingredient_inventory_split_from ON public.mp_ingredient_inventory (split_from);
COMMENT ON TABLE public.mp_ingredient_inventory IS
  'Received containers in the canonical unit of their receipt line. A split container is replaced by its parts and stays as history. Consumption will reference inventory_id (#84).';

CREATE TABLE public.mp_ingredient_receipt_events (
  event_id bigserial PRIMARY KEY,
  recorded_at timestamptz NOT NULL DEFAULT now(),
  event text NOT NULL,
  actor text NOT NULL,
  run_id uuid REFERENCES public.mp_ingredient_receipt_runs(run_id),
  receipt_id bigint REFERENCES public.mp_ingredient_receipts(receipt_id),
  ingredient_id bigint REFERENCES public.ingredients(nocopk),
  detail jsonb NOT NULL DEFAULT '{}'::jsonb
);
CREATE INDEX ix_mp_ingredient_receipt_events_receipt ON public.mp_ingredient_receipt_events (receipt_id, event_id);

CREATE FUNCTION public.mp_ingredient_receipt_events_append_only() RETURNS trigger
LANGUAGE plpgsql SET search_path = pg_catalog, public, pg_temp AS $$
BEGIN
  RAISE EXCEPTION '% is append-only audit history', TG_TABLE_NAME;
END;
$$;
CREATE TRIGGER trg_mp_ingredient_receipt_events_append_only
BEFORE UPDATE OR DELETE ON public.mp_ingredient_receipt_events
FOR EACH ROW EXECUTE FUNCTION public.mp_ingredient_receipt_events_append_only();

CREATE VIEW public.v_mp_ingredient_inventory AS
SELECT c.inventory_id, r.receipt_id, r.ingredient_id, i.ingredient_id AS ingredient_code, i.name AS ingredient_name,
       c.container_no, c.quantity, r.canonical_uom, r.state = 'ready' AS available, r.hold_code, r.hold_detail,
       c.erp_batch_no, c.vendor_lot_no, r.source_key, r.erp_company, r.erp_receipt, r.erp_receipt_row, r.erp_item_code,
       r.erp_supplier, r.erp_supplier_name, r.erp_warehouse, r.received_quantity, r.received_uom, r.stock_quantity,
       r.stock_uom, r.canonical_factor, r.received_at, r.erp_status, r.observed_at
FROM public.mp_ingredient_inventory c
JOIN public.mp_ingredient_receipts r ON r.receipt_id = c.receipt_id
LEFT JOIN public.ingredients i ON i.nocopk = r.ingredient_id
WHERE c.split_at IS NULL;
COMMENT ON VIEW public.v_mp_ingredient_inventory IS
  'Current containers with their complete ERP source. Only rows with available = true may be used (#84).';

-- ---------------------------------------------------------------------------
-- 3. Operator actions
-- ---------------------------------------------------------------------------
-- The one place that decides who may link, refresh and split. Returns the normalized operator.
CREATE FUNCTION public.mp_ingredient_purchasing_operator(p_operator text) RETURNS text
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog, public, pg_temp AS $$
BEGIN
  IF NOT public.mp_setting_has_permission(p_operator, 'settings.write') THEN
    RAISE EXCEPTION 'Operator is not permitted to manage ingredient purchasing' USING ERRCODE = '42501';
  END IF;
  RETURN lower(public.mp_normalize_operator_identity(p_operator));
END;
$$;

CREATE FUNCTION public.mp_ingredient_link_item(p jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, public, pg_temp AS $$
DECLARE
  v_op text := public.mp_ingredient_purchasing_operator(p->>'operator');
  v_ingredient bigint := (p->>'ingredient_id')::bigint;
  v_item text := btrim(COALESCE(p->>'erp_item_code', ''));
  v_uom text := p->>'canonical_uom';
  v_reason text := btrim(COALESCE(p->>'reason', ''));
  v_link public.mp_ingredient_erp_items%ROWTYPE;
  v_changed boolean := false;
BEGIN
  IF v_reason = '' THEN RAISE EXCEPTION 'A reason is required'; END IF;
  PERFORM 1 FROM public.ingredients WHERE nocopk = v_ingredient FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Ingredient does not exist'; END IF;
  SELECT * INTO v_link FROM public.mp_ingredient_erp_items WHERE ingredient_id = v_ingredient AND unlinked_at IS NULL;

  IF p->>'action' = 'unlink' THEN
    IF v_link.link_id IS NOT NULL THEN
      UPDATE public.mp_ingredient_erp_items SET unlinked_at = now(), unlinked_by = v_op, unlink_reason = v_reason
        WHERE link_id = v_link.link_id;
      INSERT INTO public.mp_ingredient_receipt_events (event, actor, ingredient_id, detail)
        VALUES ('item_unlinked', v_op, v_ingredient, jsonb_build_object('erp_item_code', v_link.erp_item_code, 'reason', v_reason));
      v_changed := true;
    END IF;
    RETURN jsonb_build_object('ok', true, 'changed', v_changed, 'linked', false);
  ELSIF p->>'action' IS DISTINCT FROM 'link' THEN
    RAISE EXCEPTION 'Action must be link or unlink';
  END IF;

  IF v_item = '' OR v_uom IS NULL OR v_uom NOT IN ('g', 'mL', 'each') THEN
    RAISE EXCEPTION 'An ERPNext Item code and the unit g, mL or each are required';
  END IF;
  IF v_link.link_id IS NULL OR v_link.erp_item_code <> v_item OR v_link.canonical_uom <> v_uom THEN
    IF v_link.link_id IS NOT NULL THEN
      RAISE EXCEPTION 'Ingredient is already linked to ERPNext Item % in %; unlink it first', v_link.erp_item_code, v_link.canonical_uom;
    END IF;
    IF EXISTS (SELECT 1 FROM public.mp_ingredient_erp_items WHERE erp_item_code = v_item AND unlinked_at IS NULL) THEN
      RAISE EXCEPTION 'ERPNext Item % is already linked to another Ingredient', v_item;
    END IF;
    IF EXISTS (SELECT 1 FROM public.mp_ingredient_receipts WHERE ingredient_id = v_ingredient AND canonical_uom <> v_uom) THEN
      RAISE EXCEPTION 'Received inventory of this Ingredient already uses another unit';
    END IF;
    INSERT INTO public.mp_ingredient_erp_items (ingredient_id, erp_item_code, canonical_uom, linked_by, reason)
      VALUES (v_ingredient, v_item, v_uom, v_op, v_reason);
    INSERT INTO public.mp_ingredient_receipt_events (event, actor, ingredient_id, detail)
      VALUES ('item_linked', v_op, v_ingredient, jsonb_build_object('erp_item_code', v_item, 'canonical_uom', v_uom, 'reason', v_reason));
    v_changed := true;
  END IF;
  RETURN jsonb_build_object('ok', true, 'changed', v_changed, 'linked', true, 'erp_item_code', v_item, 'canonical_uom', v_uom);
END;
$$;

-- What one container unit of a linked Ingredient holds, for example 1 Bag = 22679.6185 g.
CREATE FUNCTION public.mp_ingredient_set_conversion(p jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, public, pg_temp AS $$
DECLARE
  v_op text := public.mp_ingredient_purchasing_operator(p->>'operator');
  v_ingredient bigint := (p->>'ingredient_id')::bigint;
  v_source text := btrim(COALESCE(p->>'source_uom', ''));
  v_factor numeric := (p->>'factor')::numeric;
  v_uom text;
  v_old public.mp_ingredient_uom_conversions%ROWTYPE;
BEGIN
  PERFORM 1 FROM public.ingredients WHERE nocopk = v_ingredient FOR UPDATE;
  SELECT canonical_uom INTO v_uom FROM public.mp_ingredient_erp_items WHERE ingredient_id = v_ingredient AND unlinked_at IS NULL;
  IF v_uom IS NULL THEN RAISE EXCEPTION 'Link the Ingredient to an ERPNext Item first'; END IF;
  IF v_source = '' OR v_factor IS NULL OR NOT (v_factor > 0 AND v_factor < 1e12) OR btrim(COALESCE(p->>'basis', '')) = '' THEN
    RAISE EXCEPTION 'A unit, a positive factor and its basis are required';
  END IF;
  IF EXISTS (SELECT 1 FROM public.mp_ingredient_uom_conversions
             WHERE ingredient_id IS NULL AND source_uom = v_source AND ended_at IS NULL) THEN
    RAISE EXCEPTION 'Unit % has an exact definition and cannot be redefined', v_source;
  END IF;
  SELECT * INTO v_old FROM public.mp_ingredient_uom_conversions
    WHERE ingredient_id = v_ingredient AND source_uom = v_source AND canonical_uom = v_uom AND ended_at IS NULL;
  IF v_old.factor = v_factor THEN
    RETURN jsonb_build_object('ok', true, 'changed', false, 'canonical_uom', v_uom, 'factor', v_factor);
  END IF;
  UPDATE public.mp_ingredient_uom_conversions SET ended_at = now(), ended_by = v_op WHERE conversion_id = v_old.conversion_id;
  INSERT INTO public.mp_ingredient_uom_conversions (ingredient_id, source_uom, canonical_uom, factor, basis, created_by)
    VALUES (v_ingredient, v_source, v_uom, v_factor, btrim(p->>'basis'), v_op);
  INSERT INTO public.mp_ingredient_receipt_events (event, actor, ingredient_id, detail)
    VALUES ('conversion_set', v_op, v_ingredient, jsonb_build_object('source_uom', v_source, 'canonical_uom', v_uom,
      'factor', v_factor, 'previous_factor', v_old.factor, 'basis', btrim(p->>'basis')));
  RETURN jsonb_build_object('ok', true, 'changed', true, 'canonical_uom', v_uom, 'factor', v_factor);
END;
$$;

-- Replace one container by its real parts. The parts must add up exactly.
CREATE FUNCTION public.mp_ingredient_receipt_split(p jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, public, pg_temp AS $$
DECLARE
  v_op text := public.mp_ingredient_purchasing_operator(p->>'operator');
  v_receipt public.mp_ingredient_receipts%ROWTYPE;
  v_old public.mp_ingredient_inventory%ROWTYPE;
  v_parts jsonb;
  v_existing jsonb;
  v_next integer;
BEGIN
  SELECT r.* INTO v_receipt FROM public.mp_ingredient_receipts r
    JOIN public.mp_ingredient_inventory c ON c.receipt_id = r.receipt_id
    WHERE c.inventory_id = (p->>'inventory_id')::bigint FOR UPDATE OF r;
  IF NOT FOUND THEN RAISE EXCEPTION 'Container does not exist'; END IF;
  SELECT * INTO v_old FROM public.mp_ingredient_inventory WHERE inventory_id = (p->>'inventory_id')::bigint;
  IF jsonb_typeof(p->'parts') IS DISTINCT FROM 'array' OR jsonb_array_length(p->'parts') NOT BETWEEN 1 AND 200 THEN
    RAISE EXCEPTION 'A split needs 1 to 200 parts';
  END IF;
  IF EXISTS (SELECT 1 FROM jsonb_array_elements(p->'parts') x
             WHERE (x->>'quantity') IS NULL OR (x->>'quantity')::numeric <= 0
                OR (x->>'quantity')::numeric <> round((x->>'quantity')::numeric, 3)) THEN
    RAISE EXCEPTION 'Each part needs a positive quantity with at most 3 decimals';
  END IF;
  SELECT jsonb_agg(jsonb_build_array((x->>'quantity')::numeric(18,3), COALESCE(NULLIF(btrim(x->>'vendor_lot_no'), ''), v_old.vendor_lot_no)) ORDER BY n)
    INTO v_parts FROM jsonb_array_elements(p->'parts') WITH ORDINALITY AS t(x, n);

  IF v_old.split_at IS NOT NULL THEN
    SELECT jsonb_agg(jsonb_build_array(quantity, vendor_lot_no) ORDER BY container_no) INTO v_existing
      FROM public.mp_ingredient_inventory WHERE split_from = v_old.inventory_id;
    IF v_existing IS DISTINCT FROM v_parts THEN RAISE EXCEPTION 'Container was already split differently'; END IF;
  ELSE
    IF v_receipt.state <> 'ready' THEN RAISE EXCEPTION 'Receipt line is held: %', v_receipt.hold_code; END IF;
    IF (SELECT sum((x->>0)::numeric) FROM jsonb_array_elements(v_parts) x) <> v_old.quantity THEN
      RAISE EXCEPTION 'The parts must add up to exactly % %', v_old.quantity, v_receipt.canonical_uom;
    END IF;
    SELECT max(container_no) INTO v_next FROM public.mp_ingredient_inventory WHERE receipt_id = v_receipt.receipt_id;
    UPDATE public.mp_ingredient_inventory SET split_at = now() WHERE inventory_id = v_old.inventory_id;
    INSERT INTO public.mp_ingredient_inventory (receipt_id, container_no, split_from, erp_batch_no, vendor_lot_no, quantity, created_by)
      SELECT v_receipt.receipt_id, v_next + n, v_old.inventory_id, v_old.erp_batch_no, x->>1, (x->>0)::numeric, v_op
      FROM jsonb_array_elements(v_parts) WITH ORDINALITY AS t(x, n);
    INSERT INTO public.mp_ingredient_receipt_events (event, actor, receipt_id, ingredient_id, detail)
      VALUES ('container_split', v_op, v_receipt.receipt_id, v_receipt.ingredient_id,
              jsonb_build_object('inventory_id', v_old.inventory_id, 'parts', v_parts));
  END IF;
  RETURN jsonb_build_object('ok', true, 'replayed', v_old.split_at IS NOT NULL, 'containers',
    (SELECT jsonb_agg(jsonb_build_object('inventory_id', inventory_id, 'quantity', quantity, 'vendor_lot_no', vendor_lot_no) ORDER BY container_no)
     FROM public.mp_ingredient_inventory WHERE split_from = v_old.inventory_id));
END;
$$;

-- After a rename in ERPNext. A changed quantity or unit is refused: ERPNext corrects those with a new receipt.
CREATE FUNCTION public.mp_ingredient_receipt_accept_source(p jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, public, pg_temp AS $$
DECLARE
  v_op text := public.mp_ingredient_purchasing_operator(p->>'operator');
  v_reason text := btrim(COALESCE(p->>'reason', ''));
  v_names text[] := ARRAY['item_code', 'supplier', 'warehouse'];
  r public.mp_ingredient_receipts%ROWTYPE;
BEGIN
  IF v_reason = '' THEN RAISE EXCEPTION 'A reason is required'; END IF;
  SELECT * INTO r FROM public.mp_ingredient_receipts WHERE source_key = p->>'source_key' FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Receipt line does not exist'; END IF;
  IF r.observed_facts = r.facts THEN RETURN jsonb_build_object('ok', true, 'changed', false); END IF;
  IF r.observed_facts - v_names <> r.facts - v_names THEN
    RAISE EXCEPTION 'Quantity, unit, batch or time changed in ERPNext; cancel and amend the receipt there';
  END IF;
  UPDATE public.mp_ingredient_receipts SET facts = r.observed_facts, erp_item_code = r.observed_facts->>'item_code',
      erp_supplier = r.observed_facts->>'supplier', erp_warehouse = r.observed_facts->>'warehouse', updated_at = now()
    WHERE receipt_id = r.receipt_id;
  INSERT INTO public.mp_ingredient_receipt_events (event, actor, receipt_id, ingredient_id, detail)
    VALUES ('source_accepted', v_op, r.receipt_id, r.ingredient_id,
            jsonb_build_object('before', r.facts, 'after', r.observed_facts, 'reason', v_reason));
  -- The next refresh evaluates the line again and releases the hold.
  RETURN jsonb_build_object('ok', true, 'changed', true);
END;
$$;

-- ---------------------------------------------------------------------------
-- 4. Refresh: begin, project, fail
-- ---------------------------------------------------------------------------
CREATE FUNCTION public.mp_ingredient_receipt_run_begin(p jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, public, pg_temp AS $$
DECLARE
  v_op text := public.mp_ingredient_purchasing_operator(p->>'operator');
  v_company text := btrim(COALESCE(p->>'erp_company', ''));
  v_from date := (p->>'posted_from')::date;
  v_to date := (p->>'posted_to')::date;
  v_items text[];
  v_run public.mp_ingredient_receipt_runs%ROWTYPE;
BEGIN
  IF v_company = '' OR btrim(COALESCE(p->>'request_key', '')) = '' OR v_from IS NULL OR v_to IS NULL
     OR v_to < v_from OR v_to - v_from >= 92 THEN
    RAISE EXCEPTION 'A request key, one company and a posting window of 1 to 92 days are required';
  END IF;
  PERFORM pg_advisory_xact_lock(hashtextextended('mp_ingredient_receipts:' || v_company, 0));
  SELECT * INTO v_run FROM public.mp_ingredient_receipt_runs WHERE request_key = p->>'request_key' FOR UPDATE;
  IF v_run.run_id IS NOT NULL AND (v_run.erp_company, v_run.posted_from, v_run.posted_to) IS DISTINCT FROM (v_company, v_from, v_to) THEN
    RAISE EXCEPTION 'Request key was already used for another company or window';
  END IF;
  IF v_run.status IN ('succeeded', 'attention') THEN
    RETURN jsonb_build_object('replayed', true, 'run_id', v_run.run_id, 'result', v_run.result);
  END IF;
  -- Linked Items, and Items of lines already received in this window, so that a later unlink does not hide a cancellation.
  SELECT array_agg(code ORDER BY code) INTO v_items FROM (
    SELECT erp_item_code FROM public.mp_ingredient_erp_items WHERE unlinked_at IS NULL
    UNION SELECT erp_item_code FROM public.mp_ingredient_receipts
      WHERE erp_company = v_company AND posting_date BETWEEN v_from AND v_to) AS t(code);
  IF v_items IS NULL THEN RAISE EXCEPTION 'No Ingredient is linked to an ERPNext Item'; END IF;
  IF cardinality(v_items) > 200 THEN RAISE EXCEPTION 'More than 200 ERPNext Items; the read contract needs paging first'; END IF;
  IF v_run.run_id IS NULL THEN
    INSERT INTO public.mp_ingredient_receipt_runs (request_key, erp_company, posted_from, posted_to, item_codes, requested_by)
      VALUES (p->>'request_key', v_company, v_from, v_to, v_items, v_op) RETURNING * INTO v_run;
  ELSE
    -- A lost attempt is replaced; its late answer no longer matches the attempt number.
    UPDATE public.mp_ingredient_receipt_runs SET status = 'running', attempts = attempts + 1, item_codes = v_items,
        started_at = now(), finished_at = NULL, last_error = NULL, requested_by = v_op
      WHERE run_id = v_run.run_id RETURNING * INTO v_run;
  END IF;
  RETURN jsonb_build_object('replayed', false, 'run_id', v_run.run_id, 'attempt', v_run.attempts,
    'correlation_id', replace(v_run.run_id::text, '-', ''),
    'request', jsonb_build_object('company', v_run.erp_company, 'posted_from', v_run.posted_from, 'posted_to', v_run.posted_to,
                                  'item_codes', to_jsonb(v_run.item_codes)));
END;
$$;

CREATE FUNCTION public.mp_ingredient_receipt_run_fail(p_run uuid, p_attempt integer, p_error text) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, public, pg_temp AS $$
DECLARE
  v_run public.mp_ingredient_receipt_runs%ROWTYPE;
  v_error text := left(COALESCE(NULLIF(btrim(p_error), ''), 'Unknown error'), 500);
BEGIN
  UPDATE public.mp_ingredient_receipt_runs SET status = 'failed', last_error = v_error, finished_at = now()
    WHERE run_id = p_run AND attempts = p_attempt AND status = 'running' RETURNING * INTO v_run;
  IF v_run.run_id IS NULL THEN
    RETURN jsonb_build_object('ok', false, 'status', 'ignored', 'run_id', p_run,
      'error', 'This attempt was already finished or replaced');
  END IF;
  INSERT INTO public.mp_ingredient_receipt_events (event, actor, run_id, detail)
    VALUES ('run_failed', v_run.requested_by, p_run, jsonb_build_object('attempt', p_attempt, 'error', v_error));
  RETURN jsonb_build_object('ok', false, 'status', 'failed', 'run_id', p_run, 'attempt', p_attempt, 'error', v_error,
    'retry', 'Send the same request key again');
END;
$$;

-- Evaluates one receipt line against the current link and conversions. Containers are created once.
CREATE FUNCTION public.mp_ingredient_receipt_evaluate(p_receipt bigint, p_run uuid, p_actor text, p_missing boolean) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, public, pg_temp AS $$
DECLARE
  r public.mp_ingredient_receipts%ROWTYPE;
  v_link public.mp_ingredient_erp_items%ROWTYPE;
  v_factor numeric;
  v_quantity numeric;
  v_batches jsonb;
  v_code text;
  v_detail text;
BEGIN
  SELECT * INTO r FROM public.mp_ingredient_receipts WHERE receipt_id = p_receipt;
  v_batches := r.facts->'batches';
  IF r.canonical_quantity IS NULL THEN
    SELECT * INTO v_link FROM public.mp_ingredient_erp_items WHERE erp_item_code = r.erp_item_code AND unlinked_at IS NULL;
    SELECT factor INTO v_factor FROM public.mp_ingredient_uom_conversions
      WHERE source_uom = r.stock_uom AND canonical_uom = v_link.canonical_uom AND ended_at IS NULL
        AND (ingredient_id IS NULL OR ingredient_id = v_link.ingredient_id);
    v_quantity := round(r.stock_quantity * v_factor, 3);
  END IF;

  IF r.erp_docstatus = 2 THEN
    v_code := 'erp_cancelled'; v_detail := 'The Purchase Receipt was cancelled in ERPNext';
  ELSIF p_missing THEN
    v_code := 'erp_missing'; v_detail := 'ERPNext no longer returns this line; the receipt was deleted or the Item was renamed';
  ELSIF r.observed_facts <> r.facts THEN
    v_code := 'source_changed';
    SELECT 'Changed in ERPNext: ' || string_agg(key, ', ' ORDER BY key) INTO v_detail
      FROM jsonb_each(r.observed_facts) WHERE value IS DISTINCT FROM r.facts->key;
  ELSIF r.erp_returned_quantity > 0 THEN
    v_code := 'erp_return'; v_detail := format('%s %s were returned to the supplier', r.erp_returned_quantity, r.received_uom);
  ELSIF r.canonical_quantity IS NULL THEN
    -- ERPNext rounds to its own precision, at least 2 decimals.
    IF v_link.link_id IS NULL THEN
      v_code := 'item_not_linked'; v_detail := format('ERPNext Item %s is not linked to an Ingredient', r.erp_item_code);
    ELSIF abs(r.received_quantity * r.erp_conversion_factor - r.stock_quantity) > 0.005 THEN
      v_code := 'erp_quantity_mismatch'; v_detail := 'Quantity x conversion factor is not the ERPNext stock quantity';
    ELSIF jsonb_array_length(v_batches) > 0
          AND abs((SELECT sum((b->>'stock_qty')::numeric) FROM jsonb_array_elements(v_batches) b) - r.stock_quantity) > 0.005 THEN
      v_code := 'batch_quantity_mismatch'; v_detail := 'The batches do not add up to the ERPNext stock quantity';
    ELSIF v_factor IS NULL THEN
      v_code := 'uom_conversion_missing'; v_detail := format('No conversion from %s to %s', r.stock_uom, v_link.canonical_uom);
    ELSIF v_quantity <= 0 OR EXISTS (SELECT 1 FROM jsonb_array_elements(v_batches) b
                                     WHERE round((b->>'stock_qty')::numeric * v_factor, 3) <= 0) THEN
      v_code := 'quantity_too_small'; v_detail := 'A quantity is 0 after rounding to 3 decimals';
    ELSE
      UPDATE public.mp_ingredient_receipts SET ingredient_id = v_link.ingredient_id, canonical_uom = v_link.canonical_uom,
          canonical_factor = v_factor, canonical_quantity = v_quantity WHERE receipt_id = p_receipt;
      -- One container for each ERP batch. The last one carries the rounding difference, so the sum is exact.
      INSERT INTO public.mp_ingredient_inventory (receipt_id, container_no, erp_batch_no, vendor_lot_no, quantity, created_by)
      SELECT p_receipt, n, batch, r.facts->>'vendor_lot',
             CASE WHEN n = count(*) OVER () THEN v_quantity - (sum(part) OVER () - part) ELSE part END, p_actor
      FROM (SELECT b->>'batch_no' AS batch, n, round((b->>'stock_qty')::numeric * v_factor, 3) AS part
            FROM jsonb_array_elements(CASE WHEN jsonb_array_length(v_batches) > 0 THEN v_batches
              ELSE jsonb_build_array(jsonb_build_object('stock_qty', r.stock_quantity::text)) END) WITH ORDINALITY AS t(b, n)) parts;
      INSERT INTO public.mp_ingredient_receipt_events (event, actor, run_id, receipt_id, ingredient_id, detail)
        VALUES ('received', p_actor, p_run, p_receipt, v_link.ingredient_id,
                jsonb_build_object('stock_quantity', r.stock_quantity, 'stock_uom', r.stock_uom, 'factor', v_factor,
                                   'quantity', v_quantity, 'canonical_uom', v_link.canonical_uom));
    END IF;
  END IF;

  IF v_code IS DISTINCT FROM r.hold_code OR v_detail IS DISTINCT FROM r.hold_detail
     OR (v_code IS NULL) <> (r.state = 'ready') THEN
    UPDATE public.mp_ingredient_receipts SET state = CASE WHEN v_code IS NULL THEN 'ready' ELSE 'held' END,
        hold_code = v_code, hold_detail = v_detail, updated_at = now() WHERE receipt_id = p_receipt;
    IF v_code IS NOT NULL OR r.hold_code <> 'new' THEN
      INSERT INTO public.mp_ingredient_receipt_events (event, actor, run_id, receipt_id, ingredient_id, detail)
        VALUES (CASE WHEN v_code IS NULL THEN 'released' ELSE 'held' END, p_actor, p_run, p_receipt, r.ingredient_id,
                jsonb_build_object('code', v_code, 'detail', v_detail, 'previous', NULLIF(r.hold_code, 'new')));
    END IF;
  END IF;
END;
$$;

CREATE FUNCTION public.mp_ingredient_receipts_project(p_run uuid, p_attempt integer, p jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, public, pg_temp AS $$
DECLARE
  v_run public.mp_ingredient_receipt_runs%ROWTYPE;
  v_seen timestamptz;
  v_zone text := p->'source'->>'time_zone';
  x jsonb;
  f jsonb;
  r public.mp_ingredient_receipts%ROWTYPE;
  v_id bigint;
  v_ids bigint[] := '{}';
  v_keys text[] := '{}';
  v_new integer := 0;
  v_stale integer := 0;
  v_ignored integer := 0;
  v_holds jsonb;
  v_result jsonb;
BEGIN
  SELECT * INTO v_run FROM public.mp_ingredient_receipt_runs WHERE run_id = p_run;
  IF NOT FOUND THEN RAISE EXCEPTION 'Receipt run does not exist'; END IF;
  -- Same order as begin: company first, then the run.
  PERFORM pg_advisory_xact_lock(hashtextextended('mp_ingredient_receipts:' || v_run.erp_company, 0));
  SELECT * INTO v_run FROM public.mp_ingredient_receipt_runs WHERE run_id = p_run FOR UPDATE;
  IF v_run.attempts <> p_attempt THEN RAISE EXCEPTION 'This attempt was replaced by a newer one'; END IF;
  IF v_run.status IN ('succeeded', 'attention') THEN RETURN v_run.result || '{"replayed": true}'::jsonb; END IF;
  IF v_run.status <> 'running' THEN RAISE EXCEPTION 'This attempt already failed; start it again'; END IF;

  IF p->>'contract' IS DISTINCT FROM 'rootedops.purchase_receipt_lines' OR p->'version' IS DISTINCT FROM '1'::jsonb
     OR p->'source'->>'system' IS DISTINCT FROM 'erpnext' OR p->'complete' IS DISTINCT FROM 'true'::jsonb
     OR jsonb_typeof(p->'lines') IS DISTINCT FROM 'array' OR COALESCE(v_zone, '') = '' THEN
    RAISE EXCEPTION 'The answer is not a complete version 1 purchase receipt snapshot';
  END IF;
  IF p->'query'->>'company' IS DISTINCT FROM v_run.erp_company
     OR (p->'query'->>'posted_from')::date IS DISTINCT FROM v_run.posted_from
     OR (p->'query'->>'posted_to')::date IS DISTINCT FROM v_run.posted_to
     OR (SELECT array_agg(c ORDER BY c) FROM jsonb_array_elements_text(p->'query'->'item_codes') c)
        IS DISTINCT FROM (SELECT array_agg(c ORDER BY c) FROM unnest(v_run.item_codes) c) THEN
    RAISE EXCEPTION 'The answer belongs to another request';
  END IF;
  IF COALESCE(p->>'observed_at', '') !~ '^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d(\.\d+)?Z$' THEN
    RAISE EXCEPTION 'The snapshot time must be UTC';
  END IF;
  v_seen := (p->>'observed_at')::timestamptz;
  IF v_seen > clock_timestamp() + interval '5 minutes' THEN RAISE EXCEPTION 'The snapshot time is in the future'; END IF;

  FOR x IN SELECT value FROM jsonb_array_elements(p->'lines') ORDER BY value->>'source_key' LOOP
    IF EXISTS (SELECT 1 FROM unnest(ARRAY['receipt', 'row', 'item_code', 'supplier', 'uom', 'stock_uom', 'posting_date']) k
               WHERE btrim(COALESCE(x->>k, '')) = '')
       OR x->>'source_key' IS DISTINCT FROM 'erpnext:' || v_run.erp_company || ':Purchase Receipt:' || (x->>'receipt') || ':' || (x->>'row')
       OR COALESCE(x->>'docstatus', '') NOT IN ('1', '2') OR jsonb_typeof(x->'batches') IS DISTINCT FROM 'array'
       OR NOT (x->>'item_code') = ANY (v_run.item_codes)
       OR NOT (x->>'posting_date')::date BETWEEN v_run.posted_from AND v_run.posted_to
       OR COALESCE(x->>'received_at', '') !~ 'Z$' OR COALESCE(x->>'modified_at', '') !~ 'Z$'
       OR EXISTS (SELECT 1 FROM unnest(ARRAY['qty', 'rejected_qty', 'returned_qty', 'conversion_factor', 'stock_qty']) k
                  WHERE jsonb_typeof(x->k) IS DISTINCT FROM 'string' OR x->>k !~ '^\d+(\.\d+)?$')
       OR EXISTS (SELECT 1 FROM jsonb_array_elements(x->'batches') b
                  WHERE COALESCE(b->>'batch_no', '') = '' OR COALESCE(b->>'stock_qty', '') !~ '^\d+(\.\d+)?$') THEN
      RAISE EXCEPTION 'Invalid receipt line %', COALESCE(x->>'source_key', '(no source key)');
    END IF;
    IF x->>'source_key' = ANY (v_keys) THEN RAISE EXCEPTION 'Receipt line % was sent twice', x->>'source_key'; END IF;
    v_keys := v_keys || (x->>'source_key');

    -- Everything that decides identity, quantity or traceability. Display names and the ERP status may change.
    f := jsonb_build_object('item_code', x->'item_code', 'supplier', x->'supplier', 'warehouse', COALESCE(x->>'warehouse', ''),
      'qty', (x->>'qty')::numeric, 'uom', x->'uom', 'conversion_factor', (x->>'conversion_factor')::numeric,
      'stock_qty', (x->>'stock_qty')::numeric, 'stock_uom', x->'stock_uom', 'vendor_lot', NULLIF(x->>'vendor_lot', ''),
      'purchase_order', NULLIF(x->>'purchase_order', ''), 'received_at', x->'received_at', 'posting_date', x->'posting_date',
      'batches', (SELECT COALESCE(jsonb_agg(jsonb_build_object('batch_no', b->'batch_no', 'stock_qty', (b->>'stock_qty')::numeric)
                                            ORDER BY b->>'batch_no'), '[]'::jsonb) FROM jsonb_array_elements(x->'batches') b));
    SELECT * INTO r FROM public.mp_ingredient_receipts WHERE source_key = x->>'source_key' FOR UPDATE;
    IF NOT FOUND THEN
      -- Cancelled before we ever saw it, or a line with only rejected goods: nothing was received.
      IF x->>'docstatus' = '2' OR (x->>'qty')::numeric = 0 THEN v_ignored := v_ignored + 1; CONTINUE; END IF;
      INSERT INTO public.mp_ingredient_receipts (erp_company, erp_receipt, erp_receipt_row, source_key, facts, erp_item_code,
          erp_supplier, erp_warehouse, received_quantity, received_uom, erp_conversion_factor, stock_quantity, stock_uom,
          posting_date, received_at, observed_facts, observed_at, erp_docstatus, erp_modified_at, erp_time_zone,
          state, hold_code, first_run_id, last_run_id)
        VALUES (v_run.erp_company, x->>'receipt', x->>'row', x->>'source_key', f, x->>'item_code', x->>'supplier',
          COALESCE(x->>'warehouse', ''), (x->>'qty')::numeric, x->>'uom', (x->>'conversion_factor')::numeric,
          (x->>'stock_qty')::numeric, x->>'stock_uom', (x->>'posting_date')::date, (x->>'received_at')::timestamptz, f, v_seen,
          1, (x->>'modified_at')::timestamptz, v_zone, 'held', 'new', p_run, p_run)
        RETURNING receipt_id INTO v_id;
      v_new := v_new + 1;
    ELSIF v_seen < r.observed_at THEN
      v_stale := v_stale + 1;
      CONTINUE;
    ELSE
      v_id := r.receipt_id;
    END IF;
    UPDATE public.mp_ingredient_receipts SET observed_facts = f, observed_at = v_seen, erp_docstatus = (x->>'docstatus')::smallint,
        erp_status = x->>'erp_status', erp_item_name = x->>'item_name', erp_description = x->>'description',
        erp_supplier_name = x->>'supplier_name', erp_rejected_quantity = (x->>'rejected_qty')::numeric,
        erp_returned_quantity = (x->>'returned_qty')::numeric, erp_modified_at = (x->>'modified_at')::timestamptz,
        erp_time_zone = v_zone, last_run_id = p_run, updated_at = now()
      WHERE receipt_id = v_id;
    PERFORM public.mp_ingredient_receipt_evaluate(v_id, p_run, v_run.requested_by, false);
    v_ids := v_ids || v_id;
  END LOOP;

  -- Known lines of the same window that a newer complete snapshot no longer contains.
  FOR v_id IN SELECT receipt_id FROM public.mp_ingredient_receipts
      WHERE erp_company = v_run.erp_company AND posting_date BETWEEN v_run.posted_from AND v_run.posted_to
        AND erp_item_code = ANY (v_run.item_codes) AND observed_at <= v_seen AND NOT source_key = ANY (v_keys)
      ORDER BY receipt_id LOOP
    PERFORM public.mp_ingredient_receipt_evaluate(v_id, p_run, v_run.requested_by, true);
    v_ids := v_ids || v_id;
  END LOOP;

  SELECT COALESCE(jsonb_agg(jsonb_build_object('source_key', source_key, 'code', hold_code, 'detail', hold_detail) ORDER BY source_key), '[]'::jsonb)
    INTO v_holds FROM public.mp_ingredient_receipts WHERE receipt_id = ANY (v_ids) AND state = 'held';
  v_result := jsonb_build_object('ok', true, 'run_id', p_run, 'attempt', p_attempt,
    'status', CASE WHEN v_holds = '[]'::jsonb THEN 'succeeded' ELSE 'attention' END,
    'lines', cardinality(v_keys), 'new', v_new, 'stale', v_stale, 'ignored', v_ignored,
    'ready', cardinality(v_ids) - jsonb_array_length(v_holds), 'held', v_holds, 'observed_at', v_seen);
  UPDATE public.mp_ingredient_receipt_runs SET status = v_result->>'status', finished_at = now(), result = v_result WHERE run_id = p_run;
  RETURN v_result;
END;
$$;

-- ---------------------------------------------------------------------------
-- 5. Privileges: nothing for PUBLIC. Role grants need a separate approval.
-- ---------------------------------------------------------------------------
REVOKE ALL ON TABLE public.mp_ingredient_erp_items, public.mp_ingredient_uom_conversions, public.mp_ingredient_receipt_runs,
  public.mp_ingredient_receipts, public.mp_ingredient_inventory, public.mp_ingredient_receipt_events,
  public.v_mp_ingredient_inventory FROM PUBLIC;
REVOKE ALL ON FUNCTION public.mp_ingredient_purchasing_operator(text), public.mp_ingredient_link_item(jsonb),
  public.mp_ingredient_set_conversion(jsonb), public.mp_ingredient_receipt_split(jsonb),
  public.mp_ingredient_receipt_accept_source(jsonb), public.mp_ingredient_receipt_run_begin(jsonb),
  public.mp_ingredient_receipt_run_fail(uuid, integer, text),
  public.mp_ingredient_receipt_evaluate(bigint, uuid, text, boolean),
  public.mp_ingredient_receipts_project(uuid, integer, jsonb), public.mp_ingredient_receipt_events_append_only() FROM PUBLIC;

COMMIT;
