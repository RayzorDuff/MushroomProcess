-- Lawful liquid culture package-to-order availability, reservation allocation and packaging (#151, #152, #153).
-- A mapping uses this strategy only through a reviewed mp_lc_specs row. No row is created here, no value has a
-- default, and no Product, lot, quantity or volume is changed by installing it.
BEGIN;
SET LOCAL lock_timeout = '10s';
DO $$ BEGIN
 IF to_regclass('public.mp_product_families') IS NULL
    OR to_regprocedure('public.mp_products_draw_syringes(bigint,bigint,integer,numeric,bigint,text,text,timestamp without time zone,text)') IS NULL THEN
  RAISE EXCEPTION 'Install migrations through 115 before 116';
 END IF;
END $$;
SELECT pg_advisory_xact_lock(520052);

CREATE TABLE public.mp_lc_specs (
 ecommerce_id bigint PRIMARY KEY REFERENCES public.ecommerce(nocopk),
 strain_id bigint NOT NULL,
 syringe_ml numeric NOT NULL CHECK (syringe_ml > 0),
 loss_ml numeric NOT NULL CHECK (loss_ml >= 0),
 residual_ml numeric NOT NULL CHECK (residual_ml >= 0),
 reserve_ml numeric NOT NULL CHECK (reserve_ml >= 0),
 shelf_life_days integer NOT NULL CHECK (shelf_life_days BETWEEN 1 AND 730),
 flask_stages text[] NOT NULL CHECK (cardinality(flask_stages) > 0
  AND flask_stages <@ ARRAY['fullycolonized', 'fridge', 'coldshock']),
 eligibility_category text NOT NULL CHECK (eligibility_category IN ('gourmet', 'functional')),
 eligibility_note text NOT NULL CHECK (btrim(eligibility_note) <> ''),
 reviewed_by text NOT NULL,
 reviewed_at timestamptz NOT NULL DEFAULT now(),
 enabled boolean NOT NULL DEFAULT true,
 revision bigint NOT NULL DEFAULT 1,
 updated_by text NOT NULL,
 updated_at timestamptz NOT NULL DEFAULT now()
);
-- One canonical selling identity per strain, so two listings never promise the same flasks.
CREATE UNIQUE INDEX uq_mp_lc_specs_strain ON public.mp_lc_specs (strain_id) WHERE enabled;

CREATE TABLE public.mp_lc_spec_history (
 id bigserial PRIMARY KEY, ecommerce_id bigint NOT NULL, spec jsonb NOT NULL,
 actor text NOT NULL, created_at timestamptz NOT NULL DEFAULT now()
);

-- Flask volume held for one order line. ml_each is the draw plus loss at allocation time.
CREATE TABLE public.mp_lc_allocations (
 provider text NOT NULL, site_key text NOT NULL, external_order_id text NOT NULL, line_id text NOT NULL,
 lot_id bigint NOT NULL REFERENCES public.lots(nocopk),
 ecommerce_id bigint NOT NULL REFERENCES public.mp_lc_specs(ecommerce_id),
 syringes integer NOT NULL CHECK (syringes > 0),
 ml_each numeric NOT NULL CHECK (ml_each > 0),
 allocated_at timestamptz NOT NULL DEFAULT now(),
 PRIMARY KEY (provider, site_key, external_order_id, line_id, lot_id)
);
CREATE INDEX ix_mp_lc_allocations_lot ON public.mp_lc_allocations (lot_id);

CREATE TABLE public.mp_lc_preparations (
 product_id bigint PRIMARY KEY REFERENCES public.products(nocopk),
 request_id uuid NOT NULL,
 provider text NOT NULL, site_key text NOT NULL, external_order_id text NOT NULL, line_id text NOT NULL,
 ecommerce_id bigint NOT NULL,
 lot_id bigint NOT NULL REFERENCES public.lots(nocopk),
 drawn_ml numeric NOT NULL, loss_ml numeric NOT NULL,
 prepared_by text NOT NULL,
 prepared_at timestamptz NOT NULL DEFAULT now(),
 released_at timestamptz
);
CREATE INDEX ix_mp_lc_preparations_request ON public.mp_lc_preparations (request_id);
CREATE INDEX ix_mp_lc_preparations_line
 ON public.mp_lc_preparations (provider, site_key, external_order_id, line_id);

-- Caller rights: these run inside the existing invoker availability functions.
-- Per-flask view of one specification. supportable = whole syringes this flask backs after its dead volume,
-- the protected reserve and volume held by other specifications. Flasks are never pooled.
CREATE FUNCTION public.mp_lc_flasks(p_ec bigint)
RETURNS TABLE(lot_id bigint, lot_code text, remaining_ml numeric, use_by timestamp, created_at timestamp,
              reason text, supportable integer, held integer)
LANGUAGE sql STABLE SET search_path = pg_catalog, public AS $$
 SELECT l.nocopk, l.lot_id, l.remaining_volume_ml, l.use_by::timestamp, l.created_at::timestamp,
  r.reason,
  CASE WHEN r.reason IS NULL THEN greatest(0, floor((l.remaining_volume_ml - s.residual_ml - s.reserve_ml
     - coalesce((SELECT sum(a.syringes * a.ml_each) FROM public.mp_lc_allocations a
                 WHERE a.lot_id = l.nocopk AND a.ecommerce_id <> s.ecommerce_id), 0))
     / (s.syringe_ml + s.loss_ml)))::integer ELSE 0 END,
  coalesce((SELECT sum(a.syringes) FROM public.mp_lc_allocations a
            WHERE a.lot_id = l.nocopk AND a.ecommerce_id = s.ecommerce_id), 0)::integer
 FROM public.mp_lc_specs s
 JOIN public.lots l ON l.strain_id = s.strain_id AND l.item_category_mat = 'lc_flask'
 CROSS JOIN LATERAL (SELECT CASE
   WHEN l.retired_at IS NOT NULL THEN 'retired'
   WHEN l.remaining_volume_ml IS NULL THEN 'unknown_volume'
   WHEN NOT regexp_replace(lower(coalesce(l.status, '')), '[^a-z0-9]', '', 'g') = ANY(s.flask_stages) THEN 'stage'
   WHEN l.use_by IS NOT NULL AND l.use_by < CURRENT_DATE THEN 'expired'
   WHEN NOT public.mp_inventory_location_eligible(l.location_id) THEN 'location' END AS reason) r
 WHERE s.ecommerce_id = p_ec
$$;

CREATE FUNCTION public.mp_lc_capacity(p_ec bigint) RETURNS bigint
LANGUAGE sql STABLE SET search_path = pg_catalog, public AS $$
 SELECT coalesce((SELECT sum(f.supportable) FROM public.mp_lc_specs s
   CROSS JOIN LATERAL public.mp_lc_flasks(s.ecommerce_id) f WHERE s.ecommerce_id = p_ec AND s.enabled), 0)::bigint
$$;

-- Capacity joins the one availability calculation used by intake, publication and the operator pages.
DO $$
DECLARE definition text; updated text;
BEGIN
 SELECT pg_get_functiondef('public.mp_ecommerce_catalog_inventory()'::regprocedure) INTO definition;
 updated := regexp_replace(definition, 'count\(u\.unit_id\)(\s+FROM public\.mp_inventory_specs\(\))',
                           'count(u.unit_id) + public.mp_lc_capacity(e.nocopk)\1');
 IF updated = definition THEN
  RAISE EXCEPTION 'Unrecognized installed catalog inventory definition; review migration 116';
 END IF;
 EXECUTE updated;
END $$;

-- Bring one order line's flask allocations up to date with its reservation. Finished units are used first;
-- the rest is held on specific flasks, earliest use-by first. A shortfall is left visible, never substituted.
CREATE FUNCTION public.mp_lc_reconcile_line(p_provider text, p_site text, p_order text, p_line text)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, public AS $$
DECLARE
 r record; s public.mp_lc_specs%ROWTYPE; pool text; finished bigint; others bigint; need bigint; have bigint;
 take integer; f record; a record;
BEGIN
 PERFORM pg_advisory_xact_lock(520052);
 SELECT ecommerce_id, sum(quantity)::bigint AS quantity INTO r FROM public.mp_commerce_reservations
  WHERE (provider, site_key, external_order_id, line_id) = (p_provider, p_site, p_order, p_line)
  GROUP BY ecommerce_id;
 IF NOT FOUND THEN
  -- Cancelled, failed or completed: held volume returns; packaged units stay as ordinary finished stock.
  DELETE FROM public.mp_lc_allocations
   WHERE (provider, site_key, external_order_id, line_id) = (p_provider, p_site, p_order, p_line);
  UPDATE public.mp_lc_preparations SET released_at = now()
   WHERE (provider, site_key, external_order_id, line_id) = (p_provider, p_site, p_order, p_line)
     AND released_at IS NULL;
  RETURN;
 END IF;
 SELECT * INTO s FROM public.mp_lc_specs WHERE ecommerce_id = r.ecommerce_id;
 IF NOT FOUND THEN RETURN; END IF;

 -- Release holds on flasks that can no longer back them.
 FOR a IN SELECT x.lot_id, x.syringes, fl.reason, fl.supportable, fl.held
   FROM public.mp_lc_allocations x
   LEFT JOIN public.mp_lc_flasks(s.ecommerce_id) fl ON fl.lot_id = x.lot_id
   WHERE (x.provider, x.site_key, x.external_order_id, x.line_id) = (p_provider, p_site, p_order, p_line) LOOP
  take := CASE WHEN a.reason IS NOT NULL OR a.supportable IS NULL THEN a.syringes
               ELSE least(a.syringes, greatest(0, a.held - a.supportable)) END;
  IF take >= a.syringes THEN
   DELETE FROM public.mp_lc_allocations WHERE (provider, site_key, external_order_id, line_id, lot_id)
     = (p_provider, p_site, p_order, p_line, a.lot_id);
  ELSIF take > 0 THEN
   UPDATE public.mp_lc_allocations SET syringes = syringes - take
    WHERE (provider, site_key, external_order_id, line_id, lot_id) = (p_provider, p_site, p_order, p_line, a.lot_id);
  END IF;
 END LOOP;

 SELECT pool_key INTO pool FROM public.mp_inventory_specs() WHERE ecommerce_id = s.ecommerce_id;
 SELECT count(*) INTO finished FROM public.mp_inventory_units() u
  WHERE u.pool_key = pool AND u.kind = 'product' AND u.eligible;
 SELECT coalesce(sum(greatest(0, o.quantity - coalesce((SELECT sum(x.syringes) FROM public.mp_lc_allocations x
      WHERE (x.provider, x.site_key, x.external_order_id, x.line_id)
          = (o.provider, o.site_key, o.external_order_id, o.line_id)), 0))), 0) INTO others
  FROM public.mp_commerce_reservations o JOIN public.mp_inventory_specs() os ON os.ecommerce_id = o.ecommerce_id
  WHERE os.pool_key = pool
    AND (o.provider, o.site_key, o.external_order_id, o.line_id) <> (p_provider, p_site, p_order, p_line);
 need := greatest(0, r.quantity - greatest(0, finished - others));
 SELECT coalesce(sum(syringes), 0) INTO have FROM public.mp_lc_allocations
  WHERE (provider, site_key, external_order_id, line_id) = (p_provider, p_site, p_order, p_line);

 FOR a IN SELECT x.lot_id, x.syringes FROM public.mp_lc_allocations x
   WHERE (x.provider, x.site_key, x.external_order_id, x.line_id) = (p_provider, p_site, p_order, p_line)
   ORDER BY x.allocated_at DESC, x.lot_id DESC LOOP
  EXIT WHEN have <= need;
  take := least(a.syringes, have - need);
  IF take = a.syringes THEN
   DELETE FROM public.mp_lc_allocations WHERE (provider, site_key, external_order_id, line_id, lot_id)
     = (p_provider, p_site, p_order, p_line, a.lot_id);
  ELSE
   UPDATE public.mp_lc_allocations SET syringes = syringes - take
    WHERE (provider, site_key, external_order_id, line_id, lot_id) = (p_provider, p_site, p_order, p_line, a.lot_id);
  END IF;
  have := have - take;
 END LOOP;

 FOR f IN SELECT * FROM public.mp_lc_flasks(s.ecommerce_id) fl WHERE fl.supportable > fl.held
   ORDER BY fl.use_by NULLS LAST, fl.created_at, fl.lot_id LOOP
  EXIT WHEN have >= need;
  take := least(need - have, f.supportable - f.held);
  INSERT INTO public.mp_lc_allocations AS x (provider, site_key, external_order_id, line_id, lot_id,
    ecommerce_id, syringes, ml_each)
  VALUES (p_provider, p_site, p_order, p_line, f.lot_id, s.ecommerce_id, take, s.syringe_ml + s.loss_ml)
  ON CONFLICT (provider, site_key, external_order_id, line_id, lot_id)
   DO UPDATE SET syringes = x.syringes + excluded.syringes;
  have := have + take;
 END LOOP;
END $$;

CREATE FUNCTION public.mp_lc_reservation_changed() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, public AS $$
DECLARE r public.mp_commerce_reservations%ROWTYPE;
BEGIN
 IF TG_OP = 'DELETE' THEN r := OLD; ELSE r := NEW; END IF;
 IF EXISTS (SELECT 1 FROM public.mp_lc_specs WHERE ecommerce_id = r.ecommerce_id) THEN
  PERFORM public.mp_lc_reconcile_line(r.provider, r.site_key, r.external_order_id, r.line_id);
 END IF;
 RETURN NULL;
END $$;
-- Deferred: intake replaces reservation rows within one transaction; only the final state matters.
CREATE CONSTRAINT TRIGGER mp_lc_reservation_changed
 AFTER INSERT OR UPDATE OR DELETE ON public.mp_commerce_reservations
 DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION public.mp_lc_reservation_changed();

-- Every draw path updates the flask's remaining volume, so held volume is protected here once.
CREATE FUNCTION public.mp_lc_guard_flask() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, public AS $$
DECLARE needed numeric;
BEGIN
 SELECT sum(a.syringes * a.ml_each) + max(s.residual_ml) INTO needed
  FROM public.mp_lc_allocations a JOIN public.mp_lc_specs s USING (ecommerce_id) WHERE a.lot_id = NEW.nocopk;
 IF needed IS NOT NULL AND coalesce(NEW.remaining_volume_ml, 0) < needed
    AND coalesce(current_setting('rootedops.lc_loss', true), '') <> 'on' THEN
  RAISE EXCEPTION 'This flask holds % ml for paid or pending orders; that draw would leave less. Use another flask, or record the loss from Liquid culture preparation', needed;
 END IF;
 RETURN NEW;
END $$;
CREATE TRIGGER mp_lc_guard_flask BEFORE UPDATE OF remaining_volume_ml ON public.lots
 FOR EACH ROW WHEN (NEW.remaining_volume_ml IS DISTINCT FROM OLD.remaining_volume_ml
   AND coalesce(NEW.remaining_volume_ml, 0) < coalesce(OLD.remaining_volume_ml, 0))
 EXECUTE FUNCTION public.mp_lc_guard_flask();

-- A unit packaged for one open order line cannot be picked for another.
CREATE FUNCTION public.mp_lc_guard_pick() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, public AS $$
DECLARE e public.mp_lc_preparations%ROWTYPE; target text;
BEGIN
 SELECT * INTO e FROM public.mp_lc_preparations WHERE product_id = NEW.product_id AND released_at IS NULL;
 IF NOT FOUND THEN RETURN NEW; END IF;
 SELECT external_order_id INTO target FROM public.mp_commerce_packages
  WHERE provider = NEW.provider AND site_key = NEW.site_key AND reference = NEW.reference;
 IF (e.provider, e.site_key, e.external_order_id, e.line_id) IS DISTINCT FROM
    (NEW.provider, NEW.site_key, target, NEW.line_id) THEN
  RAISE EXCEPTION 'This syringe was packaged for order % line %', e.external_order_id, e.line_id;
 END IF;
 RETURN NEW;
END $$;
CREATE TRIGGER mp_lc_guard_pick BEFORE INSERT ON public.mp_commerce_picks
 FOR EACH ROW EXECUTE FUNCTION public.mp_lc_guard_pick();

CREATE FUNCTION public.mp_lc_admin(p jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, public AS $$
DECLARE
 act text := coalesce(p->>'action', 'list'); who text := btrim(coalesce(p->>'operator', ''));
 ec bigint := CASE WHEN coalesce(p->>'ecommerce_id', '') ~ '^[0-9]+$' THEN (p->>'ecommerce_id')::bigint END;
 e public.ecommerce%ROWTYPE; s public.mp_lc_specs%ROWTYPE; item public.items%ROWTYPE; stages text[];
 n numeric[]; field text; value text;
BEGIN
 IF act = 'list' THEN
  RETURN jsonb_build_object('ok', true, 'specs', coalesce((SELECT jsonb_agg(to_jsonb(x) ORDER BY x.name) FROM (
    SELECT sp.*, ec_.name, ec_.external_sku, st.species_strain,
     public.mp_lc_capacity(sp.ecommerce_id) AS capacity,
     (SELECT i.available_quantity FROM public.mp_commerce_inventory() i WHERE i.ecommerce_id = sp.ecommerce_id) AS available,
     coalesce((SELECT jsonb_agg(to_jsonb(f) ORDER BY f.lot_code) FROM public.mp_lc_flasks(sp.ecommerce_id) f), '[]') AS flasks
    FROM public.mp_lc_specs sp JOIN public.ecommerce ec_ ON ec_.nocopk = sp.ecommerce_id
    LEFT JOIN public.strains st ON st.nocopk = sp.strain_id) x), '[]'::jsonb));
 END IF;
 IF who = '' THEN RAISE EXCEPTION 'An identified operator is required'; END IF;
 IF NOT public.mp_setting_has_permission(who, 'settings.write') THEN
  RAISE EXCEPTION 'Only an administrator can change culture specifications. Ask an administrator for the settings.write permission.';
 END IF;
 PERFORM pg_advisory_xact_lock(520052);
 SELECT * INTO s FROM public.mp_lc_specs WHERE ecommerce_id = ec FOR UPDATE;
 IF act IN ('save', 'disable') AND s.ecommerce_id IS NOT NULL
    AND coalesce(p->>'expected_revision', '') <> s.revision::text THEN
  RAISE EXCEPTION 'The specification changed since it was loaded; refresh and try again';
 END IF;
 IF act = 'disable' THEN
  IF s.ecommerce_id IS NULL THEN RAISE EXCEPTION 'No specification to disable'; END IF;
  UPDATE public.mp_lc_specs SET enabled = false, revision = revision + 1, updated_by = who, updated_at = now()
   WHERE ecommerce_id = ec RETURNING * INTO s;
 ELSIF act = 'save' THEN
  SELECT * INTO e FROM public.ecommerce WHERE nocopk = ec;
  IF e.nocopk IS NULL OR lower(coalesce(e.provider, '')) <> 'woocommerce' THEN
   RAISE EXCEPTION 'Select a saved WooCommerce inventory mapping';
  END IF;
  IF btrim(coalesce(e.status, '')) <> '' THEN
   RAISE EXCEPTION 'A package-to-order listing counts packaged Products only; leave its lot lifecycle status blank';
  END IF;
  SELECT * INTO item FROM public.items WHERE nocopk = e.item_id;
  IF lower(coalesce(item.category, '')) NOT LIKE '%syringe%' THEN
   RAISE EXCEPTION 'Package-to-order applies to syringe items only; a flask is never a shippable product';
  END IF;
  IF e.strain_id IS NULL THEN RAISE EXCEPTION 'The mapping needs a strain'; END IF;
  FOREACH field IN ARRAY ARRAY['syringe_ml', 'loss_ml', 'residual_ml', 'reserve_ml', 'shelf_life_days'] LOOP
   value := btrim(coalesce(p->>field, ''));
   IF value !~ '^[0-9]{1,6}(\.[0-9]{1,3})?$' THEN
    RAISE EXCEPTION 'Enter the reviewed value for %', replace(field, '_', ' ');
   END IF;
  END LOOP;
  SELECT coalesce(array_agg(DISTINCT regexp_replace(lower(x), '[^a-z0-9]', '', 'g')), '{}') INTO stages
   FROM jsonb_array_elements_text(coalesce(p->'flask_stages', '[]')) x;
  IF coalesce(p->>'eligibility_category', '') NOT IN ('gourmet', 'functional')
     OR btrim(coalesce(p->>'eligibility_note', '')) = '' OR p->>'eligibility_confirmed' IS DISTINCT FROM 'true' THEN
   RAISE EXCEPTION 'Confirm that this is a lawful gourmet or functional culture and record the review note';
  END IF;
  IF s.ecommerce_id IS NOT NULL AND (s.syringe_ml <> (p->>'syringe_ml')::numeric OR s.strain_id <> e.strain_id)
     AND EXISTS (SELECT 1 FROM public.mp_commerce_reservations WHERE ecommerce_id = ec) THEN
   RAISE EXCEPTION 'Open orders use this specification; its fill volume and strain cannot change now';
  END IF;
  IF EXISTS (SELECT 1 FROM public.mp_lc_specs o WHERE o.enabled AND o.strain_id = e.strain_id AND o.ecommerce_id <> ec) THEN
   RAISE EXCEPTION 'Another listing already sells this strain''s flasks';
  END IF;
  INSERT INTO public.mp_lc_specs AS t (ecommerce_id, strain_id, syringe_ml, loss_ml, residual_ml, reserve_ml,
    shelf_life_days, flask_stages, eligibility_category, eligibility_note, reviewed_by, updated_by)
  VALUES (ec, e.strain_id, (p->>'syringe_ml')::numeric, (p->>'loss_ml')::numeric, (p->>'residual_ml')::numeric,
    (p->>'reserve_ml')::numeric, (p->>'shelf_life_days')::integer, stages, p->>'eligibility_category',
    btrim(p->>'eligibility_note'), who, who)
  ON CONFLICT (ecommerce_id) DO UPDATE SET strain_id = excluded.strain_id, syringe_ml = excluded.syringe_ml,
    loss_ml = excluded.loss_ml, residual_ml = excluded.residual_ml, reserve_ml = excluded.reserve_ml,
    shelf_life_days = excluded.shelf_life_days, flask_stages = excluded.flask_stages,
    eligibility_category = excluded.eligibility_category, eligibility_note = excluded.eligibility_note,
    reviewed_by = who, reviewed_at = now(), enabled = true, revision = t.revision + 1,
    updated_by = who, updated_at = now()
  RETURNING * INTO s;
 ELSE
  RAISE EXCEPTION 'Unsupported liquid culture specification action';
 END IF;
 INSERT INTO public.mp_lc_spec_history (ecommerce_id, spec, actor) VALUES (ec, to_jsonb(s), who);
 RETURN jsonb_build_object('ok', true, 'ecommerce_id', ec, 'revision', s.revision, 'enabled', s.enabled,
                           'capacity', public.mp_lc_capacity(ec));
END $$;

CREATE FUNCTION public.mp_lc_queue(p jsonb) RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog, public SET jit = off AS $$
 WITH lines AS (
  SELECT r.provider, r.site_key, r.external_order_id, r.line_id, r.ecommerce_id, sum(r.quantity)::bigint AS quantity
  FROM public.mp_commerce_reservations r JOIN public.mp_lc_specs s USING (ecommerce_id)
  WHERE r.site_key = coalesce(nullif(p->>'site_key', ''), 'danks.store')
  GROUP BY 1, 2, 3, 4, 5
 ), detail AS (
  SELECT l.external_order_id, l.line_id, l.ecommerce_id, l.quantity AS ordered, e.name, st.species_strain,
   o.status, o.reservation_confirmed AS confirmed,
   coalesce((SELECT sum(a.syringes) FROM public.mp_lc_allocations a
     WHERE (a.provider, a.site_key, a.external_order_id, a.line_id)
         = (l.provider, l.site_key, l.external_order_id, l.line_id)), 0) AS to_prepare,
   coalesce((SELECT jsonb_agg(jsonb_build_object('product_code', pr.product_id, 'use_by', pr.use_by) ORDER BY pr.product_id)
     FROM public.mp_lc_preparations x JOIN public.products pr ON pr.nocopk = x.product_id
     WHERE (x.provider, x.site_key, x.external_order_id, x.line_id)
         = (l.provider, l.site_key, l.external_order_id, l.line_id) AND x.released_at IS NULL
       AND NOT EXISTS (SELECT 1 FROM public.mp_commerce_shipped_products sp WHERE sp.product_id = x.product_id)),
     '[]') AS prepared_units,
   coalesce((SELECT jsonb_agg(jsonb_build_object('lot_code', f.lot_code, 'held_for_line', a.syringes,
       'free', greatest(0, f.supportable - f.held), 'remaining_ml', f.remaining_ml, 'use_by', f.use_by,
       'problem', f.reason) ORDER BY a.syringes DESC NULLS LAST, f.use_by NULLS LAST, f.lot_code)
     FROM public.mp_lc_flasks(l.ecommerce_id) f
     LEFT JOIN public.mp_lc_allocations a ON a.lot_id = f.lot_id
       AND (a.provider, a.site_key, a.external_order_id, a.line_id)
         = (l.provider, l.site_key, l.external_order_id, l.line_id)
     WHERE a.syringes IS NOT NULL OR (f.reason IS NULL AND f.supportable > f.held)), '[]') AS flasks,
   (SELECT count(*) FROM public.mp_inventory_units() u
     WHERE u.pool_key = (SELECT pool_key FROM public.mp_inventory_specs() WHERE ecommerce_id = l.ecommerce_id)
       AND u.kind = 'product' AND u.eligible) AS finished_in_stock,
   coalesce((SELECT sum(x.quantity) FROM lines x WHERE x.ecommerce_id = l.ecommerce_id), 0)
     - coalesce((SELECT sum(a.syringes) FROM public.mp_lc_allocations a WHERE a.ecommerce_id = l.ecommerce_id), 0)
     AS finished_claimed
  FROM lines l JOIN public.ecommerce e ON e.nocopk = l.ecommerce_id
  LEFT JOIN public.strains st ON st.nocopk = e.strain_id
  JOIN public.mp_commerce_orders o ON (o.provider, o.site_key, o.external_order_id)
                                    = (l.provider, l.site_key, l.external_order_id)
 )
 SELECT jsonb_build_object('ok', true, 'lines', coalesce((SELECT jsonb_agg(
   (to_jsonb(d) - 'finished_claimed') || jsonb_build_object(
     'shortage', greatest(0, least(d.ordered - d.to_prepare, d.finished_claimed - d.finished_in_stock)))
   ORDER BY d.external_order_id, d.line_id) FROM detail d), '[]'))
$$;

CREATE FUNCTION public.mp_lc_fulfillment(p jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, public SET jit = off AS $$
DECLARE
 act text := coalesce(p->>'action', 'queue'); who text := btrim(coalesce(p->>'operator', ''));
 site text := coalesce(nullif(p->>'site_key', ''), 'danks.store');
 request uuid; o public.mp_commerce_orders%ROWTYPE; s public.mp_lc_specs%ROWTYPE; l public.lots%ROWTYPE;
 e public.ecommerce%ROWTYPE; ec bigint; qty bigint; n integer; own integer; held bigint; move integer;
 a record; f record; before_id bigint; made bigint[]; loc bigint; new_ml numeric; line record;
BEGIN
 IF act = 'queue' THEN RETURN public.mp_lc_queue(p); END IF;
 IF who = '' THEN RAISE EXCEPTION 'An identified operator is required'; END IF;
 PERFORM pg_advisory_xact_lock(520052);

 IF act IN ('record_loss', 'reconcile') THEN
  IF act = 'record_loss' THEN
   SELECT * INTO l FROM public.lots WHERE lot_id = p->>'lot_code' AND item_category_mat = 'lc_flask' FOR UPDATE;
   IF NOT FOUND THEN RAISE EXCEPTION 'Scan the liquid culture flask'; END IF;
   IF coalesce(p->>'remaining_ml', '') !~ '^[0-9]{1,6}(\.[0-9]{1,3})?$' OR btrim(coalesce(p->>'note', '')) = '' THEN
    RAISE EXCEPTION 'Enter the measured remaining volume and what happened';
   END IF;
   new_ml := (p->>'remaining_ml')::numeric;
   IF new_ml > coalesce(l.remaining_volume_ml, 0) THEN
    RAISE EXCEPTION 'A loss cannot increase the recorded volume';
   END IF;
   PERFORM set_config('rootedops.lc_loss', 'on', true);
   UPDATE public.lots SET remaining_volume_ml = new_ml, nc_updated_at = now() WHERE nocopk = l.nocopk;
   PERFORM set_config('rootedops.lc_loss', '', true);
   PERFORM public.mp_events_link_lot(public.mp_events_insert(
     p_lot_id => l.nocopk, p_product_id => NULL::bigint, p_type => 'LcVolumeLoss'::text,
     p_timestamp => now()::timestamp, p_operator => who, p_station => 'Liquid culture preparation'::text,
     p_fields_json => jsonb_build_object('before_ml', l.remaining_volume_ml, 'after_ml', new_ml,
                                         'note', btrim(p->>'note'))), l.nocopk);
   -- Holds on this flask are placed again from what it can still back.
   FOR line IN DELETE FROM public.mp_lc_allocations WHERE lot_id = l.nocopk
       RETURNING provider, site_key, external_order_id, line_id LOOP
    PERFORM public.mp_lc_reconcile_line(line.provider, line.site_key, line.external_order_id, line.line_id);
   END LOOP;
  END IF;
  FOR line IN SELECT DISTINCT r.provider, r.site_key, r.external_order_id, r.line_id
      FROM public.mp_commerce_reservations r JOIN public.mp_lc_specs sp USING (ecommerce_id)
      WHERE r.site_key = site ORDER BY 3, 4 LOOP
   PERFORM public.mp_lc_reconcile_line(line.provider, line.site_key, line.external_order_id, line.line_id);
  END LOOP;
  RETURN public.mp_lc_queue(p);
 END IF;

 IF act <> 'prepare' THEN RAISE EXCEPTION 'Unsupported liquid culture fulfillment action'; END IF;
 IF coalesce(p->>'request_id', '') !~ '^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$' THEN
  RAISE EXCEPTION 'A request identity is required';
 END IF;
 request := (p->>'request_id')::uuid;
 IF EXISTS (SELECT 1 FROM public.mp_lc_preparations WHERE request_id = request) THEN
  IF EXISTS (SELECT 1 FROM public.mp_lc_preparations WHERE request_id = request
             AND (external_order_id, line_id) IS DISTINCT FROM (p->>'external_order_id', p->>'line_id')) THEN
   RAISE EXCEPTION 'Request identity reused for another order line';
  END IF;
  RETURN jsonb_build_object('ok', true, 'status', 'duplicate', 'products',
    (SELECT jsonb_agg(pr.product_id ORDER BY pr.nocopk) FROM public.mp_lc_preparations x
     JOIN public.products pr ON pr.nocopk = x.product_id WHERE x.request_id = request));
 END IF;
 SELECT * INTO o FROM public.mp_commerce_orders WHERE provider = 'woocommerce' AND site_key = site
   AND external_order_id = p->>'external_order_id' FOR UPDATE;
 IF NOT FOUND OR NOT o.reservation_confirmed OR o.status NOT IN ('processing', 'completed')
    OR jsonb_array_length(o.snapshot->'refunds') <> 0 THEN
  RAISE EXCEPTION 'Only a confirmed, unrefunded active order can be prepared';
 END IF;
 SELECT ecommerce_id, sum(quantity)::bigint INTO ec, qty FROM public.mp_commerce_reservations
  WHERE (provider, site_key, external_order_id, line_id) = (o.provider, o.site_key, o.external_order_id, p->>'line_id')
  GROUP BY ecommerce_id;
 SELECT * INTO s FROM public.mp_lc_specs WHERE ecommerce_id = ec;
 IF s.ecommerce_id IS NULL THEN RAISE EXCEPTION 'This order line is not prepared to order'; END IF;
 SELECT * INTO e FROM public.ecommerce WHERE nocopk = ec;
 PERFORM public.mp_lc_reconcile_line(o.provider, o.site_key, o.external_order_id, p->>'line_id');
 SELECT coalesce(sum(syringes), 0) INTO held FROM public.mp_lc_allocations
  WHERE (provider, site_key, external_order_id, line_id) = (o.provider, o.site_key, o.external_order_id, p->>'line_id');
 n := CASE WHEN coalesce(p->>'count', '') ~ '^[1-9][0-9]{0,3}$' THEN (p->>'count')::integer END;
 IF n IS NULL OR n > held THEN
  RAISE EXCEPTION 'Enter a count from 1 to % (the syringes still to prepare for this line)', held;
 END IF;
 SELECT * INTO l FROM public.lots WHERE lot_id = p->>'lot_code' FOR UPDATE;
 SELECT * INTO f FROM public.mp_lc_flasks(ec) x WHERE x.lot_id = l.nocopk;
 IF f.lot_id IS NULL OR f.reason IS NOT NULL THEN
  RAISE EXCEPTION 'That flask cannot be used (%)', coalesce(f.reason, 'wrong strain or not a flask');
 END IF;
 SELECT coalesce(sum(syringes), 0) INTO own FROM public.mp_lc_allocations
  WHERE (provider, site_key, external_order_id, line_id, lot_id)
      = (o.provider, o.site_key, o.external_order_id, p->>'line_id', l.nocopk);
 -- The operator may draw from another eligible flask: move this line's hold there in the same transaction.
 move := greatest(0, n - own);
 IF move > greatest(0, f.supportable - f.held) THEN
  RAISE EXCEPTION 'Flask % can supply only % more syringes after other holds and the protected reserve',
   l.lot_id, own + greatest(0, f.supportable - f.held);
 END IF;
 FOR a IN SELECT lot_id, syringes FROM public.mp_lc_allocations
   WHERE (provider, site_key, external_order_id, line_id) = (o.provider, o.site_key, o.external_order_id, p->>'line_id')
     AND lot_id <> l.nocopk ORDER BY allocated_at DESC, lot_id DESC LOOP
  EXIT WHEN move = 0;
  IF a.syringes <= move THEN
   DELETE FROM public.mp_lc_allocations WHERE (provider, site_key, external_order_id, line_id, lot_id)
     = (o.provider, o.site_key, o.external_order_id, p->>'line_id', a.lot_id);
  ELSE
   UPDATE public.mp_lc_allocations SET syringes = syringes - move
    WHERE (provider, site_key, external_order_id, line_id, lot_id)
      = (o.provider, o.site_key, o.external_order_id, p->>'line_id', a.lot_id);
  END IF;
  move := move - least(move, a.syringes);
 END LOOP;
 DELETE FROM public.mp_lc_allocations WHERE (provider, site_key, external_order_id, line_id, lot_id)
   = (o.provider, o.site_key, o.external_order_id, p->>'line_id', l.nocopk) AND syringes <= n;
 UPDATE public.mp_lc_allocations SET syringes = syringes - n
  WHERE (provider, site_key, external_order_id, line_id, lot_id)
    = (o.provider, o.site_key, o.external_order_id, p->>'line_id', l.nocopk);

 loc := CASE WHEN coalesce(p->>'location_id', '') ~ '^[0-9]+$' THEN (p->>'location_id')::bigint END;
 IF loc IS NOT NULL AND NOT public.mp_inventory_location_eligible(loc) THEN
  RAISE EXCEPTION 'Choose a sellable refrigerated location';
 END IF;
 SELECT coalesce(max(nocopk), 0) INTO before_id FROM public.products;
 PERFORM public.mp_products_draw_syringes(l.nocopk, e.item_id, n, s.syringe_ml, loc, who,
   'Liquid culture preparation', NULL, 'Order ' || o.external_order_id || ' line ' || (p->>'line_id'));
 SELECT array_agg(m.products_id ORDER BY m.products_id) INTO made
  FROM public._m2m_products_lots_origin_lots m WHERE m.lots_id = l.nocopk AND m.products_id > before_id;
 IF coalesce(cardinality(made), 0) <> n THEN RAISE EXCEPTION 'Packaged units could not be identified; nothing was changed'; END IF;
 UPDATE public.products SET use_by = CURRENT_DATE + s.shelf_life_days WHERE nocopk = ANY(made);
 IF s.loss_ml > 0 THEN
  PERFORM set_config('rootedops.lc_loss', 'on', true);  -- measured packaging loss of this draw
  UPDATE public.lots SET remaining_volume_ml = greatest(0, remaining_volume_ml - n * s.loss_ml), nc_updated_at = now()
   WHERE nocopk = l.nocopk;
  PERFORM set_config('rootedops.lc_loss', '', true);
 END IF;
 INSERT INTO public.mp_lc_preparations (product_id, request_id, provider, site_key, external_order_id, line_id,
   ecommerce_id, lot_id, drawn_ml, loss_ml, prepared_by)
 SELECT x, request, o.provider, o.site_key, o.external_order_id, p->>'line_id', ec, l.nocopk, s.syringe_ml,
        s.loss_ml, who FROM unnest(made) x;
 PERFORM public.mp_lc_reconcile_line(o.provider, o.site_key, o.external_order_id, p->>'line_id');
 RETURN jsonb_build_object('ok', true, 'status', 'prepared', 'products',
   (SELECT jsonb_agg(product_id ORDER BY nocopk) FROM public.products WHERE nocopk = ANY(made)));
END $$;

REVOKE ALL ON public.mp_lc_specs, public.mp_lc_spec_history, public.mp_lc_allocations, public.mp_lc_preparations
 FROM PUBLIC;
REVOKE ALL ON SEQUENCE public.mp_lc_spec_history_id_seq FROM PUBLIC;
REVOKE ALL ON FUNCTION public.mp_lc_reconcile_line(text, text, text, text),
 public.mp_lc_reservation_changed(), public.mp_lc_guard_flask(), public.mp_lc_guard_pick(), public.mp_lc_admin(jsonb),
 public.mp_lc_queue(jsonb), public.mp_lc_fulfillment(jsonb) FROM PUBLIC;
-- A role that already computes availability (order intake, a legacy publisher login) reads the two tables the
-- calculation now needs, so intake keeps working immediately after the upgrade.
DO $$
DECLARE r record;
BEGIN
 FOR r IN SELECT rolname FROM pg_roles WHERE NOT rolsuper AND rolname !~ '^pg_'
   AND has_any_column_privilege(rolname, 'public.ecommerce', 'SELECT') LOOP
  EXECUTE format('GRANT SELECT ON public.mp_lc_specs, public.mp_lc_allocations TO %I', r.rolname);
 END LOOP;
END $$;
DO $$ BEGIN
 IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'mp_catalog_operator') THEN
  GRANT EXECUTE ON FUNCTION public.mp_lc_admin(jsonb) TO mp_catalog_operator;
 END IF;
END $$;
COMMIT;
