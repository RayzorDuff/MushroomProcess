-- #198: stabilize product-family publication and simplify Inventory & Commerce Mapping.
--
-- Additive and forward-only. No mapping, identity or synchronization state is rewritten here.
--  * One hash per WooCommerce editorial field is recorded from the readback that verified a publication or
--    content check, and the stock publication compares it. A difference is reported by field name and clears
--    itself when WooCommerce matches again. For a family variation this covers its parent's texts and its own
--    description. A product verified before this file records them on its first stock readback instead.
--  * A stopped verification says what did not hold instead of assuming the storefront was edited.
--  * Stock that WooCommerce confirmed as zero is "out of stock", not "never verified".
--  * Publish & Activate can add the new product to an approved family in the same transaction.
--  * The channels shown by default come from an application setting.
--  * Activating a product hands it the inventory pool when the pool's owner sells through an inactive channel,
--    using the existing reversible handoff. Installing this file moves no ownership by itself.
BEGIN;
SET LOCAL lock_timeout = '10s';
SELECT pg_advisory_xact_lock(520052);

DO $$
BEGIN
  IF to_regclass('public.mp_product_families') IS NULL OR to_regprocedure('public.mp_stock_publisher(jsonb)') IS NULL
     OR to_regprocedure('public.mp_setting_get_json(text,jsonb)') IS NULL
     OR to_regprocedure('public.mp_commerce_select_woo_inventory_owner(bigint,bigint)') IS NULL THEN
    RAISE EXCEPTION '117 requires migrations 104, 108 and 115';
  END IF;
  IF to_regprocedure('public.mp_catalog_operator_106(jsonb)') IS NOT NULL THEN
    RAISE EXCEPTION '117 mapping stabilization is already installed';
  END IF;
END;
$$;

ALTER TABLE public.mp_catalog_mappings ADD COLUMN editorial_verified_fields jsonb;
COMMENT ON COLUMN public.mp_catalog_mappings.editorial_verified_fields IS
  'Hashes of the WooCommerce editorial fields last verified against ERPNext.';

-- Compare what WooCommerce shows now with what was verified. Hashes only; no content is stored.
CREATE FUNCTION public.mp_catalog_editorial_fields(p_ec bigint, p_fields jsonb) RETURNS void
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
DECLARE
  prefix constant text := 'WooCommerce changed since it was last verified';
  m public.mp_catalog_mappings%ROWTYPE;
  seen jsonb;
  changed text;
BEGIN
  SELECT jsonb_object_agg(x.key, x.value) INTO seen FROM jsonb_each_text(p_fields) x
  WHERE x.key IN ('title', 'short_description', 'full_description', 'seo_title', 'seo_description',
                  'variation_description') AND x.value ~ '^[0-9a-f]{64}$';
  SELECT * INTO m FROM public.mp_catalog_mappings WHERE ecommerce_id = p_ec FOR UPDATE;
  IF seen IS NULL OR m.ecommerce_id IS NULL OR m.lifecycle_state <> 'active' THEN RETURN; END IF;
  IF m.editorial_verified_fields IS NULL THEN
    IF m.editorial_drift_status = 'in_sync' THEN
      UPDATE public.mp_catalog_mappings SET editorial_verified_fields = seen WHERE ecommerce_id = p_ec;
    END IF;
    RETURN;
  END IF;
  SELECT string_agg(CASE
           WHEN k.key = 'variation_description' THEN 'variation description'
           ELSE CASE WHEN seen ? 'variation_description' THEN 'parent ' ELSE '' END || replace(k.key, '_', ' ')
         END, ', ' ORDER BY k.key) INTO changed
  FROM jsonb_each_text(seen) k
  WHERE m.editorial_verified_fields ? k.key AND m.editorial_verified_fields->>k.key IS DISTINCT FROM k.value;
  IF changed IS NOT NULL THEN
    UPDATE public.mp_catalog_mappings
    SET editorial_drift_status = 'drift_detected', editorial_drift_detail = prefix || ': ' || changed
    WHERE ecommerce_id = p_ec;
  ELSE
    -- A sibling's publication records only the parent texts; this variation's own are added here.
    UPDATE public.mp_catalog_mappings
    SET editorial_verified_fields = seen || editorial_verified_fields,
        editorial_drift_status = CASE WHEN editorial_drift_detail LIKE prefix || '%' THEN 'in_sync'
                                      ELSE editorial_drift_status END,
        editorial_drift_detail = CASE WHEN editorial_drift_detail LIKE prefix || '%' THEN NULL
                                      ELSE editorial_drift_detail END
    WHERE ecommerce_id = p_ec;
  END IF;
END;
$$;
REVOKE ALL ON FUNCTION public.mp_catalog_editorial_fields(bigint, jsonb) FROM PUBLIC;

-- Unchanged from 104 except that a confirmed readback also compares the editorial fields.
CREATE OR REPLACE FUNCTION public.mp_stock_publisher(p jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
 act text := p->>'action';
 site text := p->>'site_key';
 scope jsonb;
 ids bigint[];
 rev bigint;
 rows jsonb;
 res jsonb;
 item jsonb;
BEGIN
 IF p->>'provider' IS DISTINCT FROM 'woocommerce' OR coalesce(site, '') !~ '^[a-z0-9.-]{3,80}$' THEN
  RAISE EXCEPTION 'WooCommerce site required';
 END IF;
 scope := jsonb_build_object('provider', 'woocommerce', 'site_key', site, 'actor', 'stock-publisher');

 IF act = 'active_cohort' THEN
  RETURN public.mp_catalog_worker(scope || '{"action":"active_cohort"}');

 ELSIF act = 'inventory' THEN
  IF jsonb_typeof(p->'ecommerce_ids') IS DISTINCT FROM 'array' OR jsonb_array_length(p->'ecommerce_ids') > 2000 THEN
   RAISE EXCEPTION 'Mapped products required';
  END IF;
  SELECT coalesce(array_agg(value::bigint), '{}') INTO ids FROM jsonb_array_elements_text(p->'ecommerce_ids');
  -- The same lock as order admission: free stock and the holds it already represents are read together.
  PERFORM pg_advisory_xact_lock(520052);
  rev := nextval('public.mp_commerce_inventory_revision');
  SELECT coalesce(jsonb_agg(jsonb_build_object('ecommerce_id', c.ecommerce_id, 'available', i.available_quantity,
    'provider', c.provider, 'site_key', c.site_key, 'external_product_id', c.external_product_id,
    'external_variation_id', c.external_variation_id, 'external_sku', c.external_sku,
    'pool_key', s.pool_key, 'is_owner', s.is_owner, 'represented', coalesce(held.lines, '[]'::jsonb))), '[]'::jsonb)
  INTO rows
  FROM public.mp_ecommerce_catalog_inventory() c
  JOIN public.mp_commerce_inventory() i USING (ecommerce_id)
  JOIN public.mp_inventory_specs() s USING (ecommerce_id)
  LEFT JOIN LATERAL (
   SELECT jsonb_agg(jsonb_build_array(x.external_order_id, x.line_id, x.quantity)) AS lines FROM (
    SELECT u.external_order_id, u.line_id, sum(u.quantity)::bigint AS quantity FROM (
     SELECT r.external_order_id, r.line_id, r.quantity FROM public.mp_commerce_reservations r
      WHERE r.provider = 'woocommerce' AND r.site_key = site AND r.ecommerce_id = c.ecommerce_id
     UNION ALL
     SELECT h.external_order_id, h.line_id, count(*) FROM public.mp_commerce_shipped_units h
      JOIN public.mp_commerce_orders o USING (provider, site_key, external_order_id)
      CROSS JOIN LATERAL jsonb_array_elements(o.snapshot->'lines') line
      WHERE h.provider = 'woocommerce' AND h.site_key = site AND line->>'line_id' = h.line_id
        AND (line->>'ecommerce_id')::bigint = c.ecommerce_id
      GROUP BY h.external_order_id, h.line_id) u
    GROUP BY u.external_order_id, u.line_id) x
  ) held ON true
  WHERE c.ecommerce_id = ANY (ids) AND lower(c.provider) = 'woocommerce' AND c.site_key = site;
  RETURN jsonb_build_object('revision', rev, 'products', rows);

 ELSIF act = 'confirm_stock' THEN
  rev := (p->>'revision')::bigint;
  IF rev IS NULL OR rev < 1 OR rev > (SELECT last_value FROM public.mp_commerce_inventory_revision) THEN
   RAISE EXCEPTION 'Unknown publication revision';
  END IF;
  IF jsonb_typeof(p->'results') IS DISTINCT FROM 'array' THEN RAISE EXCEPTION 'results array required'; END IF;
  -- Only what a stock readback can know. ERPNext identities, titles and hashes are not the publisher's to set.
  SELECT jsonb_agg(jsonb_build_object('ecommerce_id', r->'ecommerce_id', 'mapping_revision', r->'mapping_revision',
    'woo_stock', r->'woo_stock', 'woo_status', r->'woo_status', 'woo_title', r->'woo_title',
    'woo_editorial_hash', r->'woo_editorial_hash')) INTO rows FROM jsonb_array_elements(p->'results') r;
  res := public.mp_catalog_worker(scope || jsonb_build_object('action', 'record_sync_readback',
    'revision', rev::text, 'results', coalesce(rows, '[]'::jsonb)));
  -- The worker has accepted every row for this site and mapping revision.
  FOR item IN SELECT value FROM jsonb_array_elements(p->'results') LOOP
   IF jsonb_typeof(item->'woo_fields') = 'object' THEN
    PERFORM public.mp_catalog_editorial_fields((item->>'ecommerce_id')::bigint, item->'woo_fields');
   END IF;
  END LOOP;
  RETURN res;

 ELSIF act = 'record_visibility' THEN
  IF jsonb_typeof(p->'results') IS DISTINCT FROM 'array' THEN RAISE EXCEPTION 'results array required'; END IF;
  RETURN public.mp_catalog_visibility_worker(scope || jsonb_build_object('action', 'record_readback',
    'source', 'stock_publication', 'results', p->'results'));
 END IF;
 RAISE EXCEPTION 'Unsupported stock publisher action';
END $$;

-- A verified publication or content check replaces what later readbacks are compared with, using what it read
-- itself: an edit made before the next stock run is still found. Publishing one variation also writes and
-- verifies the parent texts its siblings share; their own descriptions are kept. A completion without field
-- hashes (an older RootedOps worker) replaces nothing, so a change is reported rather than accepted.
CREATE FUNCTION public.mp_catalog_editorial_rebaseline() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE seen jsonb;
BEGIN
  IF jsonb_typeof(NEW.result->'woo_fields') IS DISTINCT FROM 'object' THEN RETURN NEW; END IF;
  SELECT jsonb_object_agg(x.key, x.value) INTO seen FROM jsonb_each_text(NEW.result->'woo_fields') x
  WHERE x.key IN ('title', 'short_description', 'full_description', 'seo_title', 'seo_description',
                  'variation_description') AND x.value ~ '^[0-9a-f]{64}$';
  IF seen IS NULL THEN RETURN NEW; END IF;
  UPDATE public.mp_catalog_mappings SET editorial_verified_fields = seen WHERE ecommerce_id = NEW.ecommerce_id;
  IF seen ? 'variation_description' THEN
    UPDATE public.mp_catalog_mappings m
    SET editorial_verified_fields = coalesce(m.editorial_verified_fields, '{}'::jsonb) || (seen - 'variation_description')
    WHERE m.ecommerce_id <> NEW.ecommerce_id AND m.ecommerce_id IN (
      SELECT other.nocopk FROM public.ecommerce one
      JOIN public.ecommerce other ON other.external_product_id = one.external_product_id
        AND lower(other.provider) = lower(one.provider) AND other.site_key IS NOT DISTINCT FROM one.site_key
      WHERE one.nocopk = NEW.ecommerce_id AND coalesce(one.external_product_id, '') <> '');
  END IF;
  RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION public.mp_catalog_editorial_rebaseline() FROM PUBLIC;
CREATE TRIGGER mp_catalog_editorial_rebaseline
  AFTER UPDATE OF status ON public.mp_catalog_publication_requests
  FOR EACH ROW WHEN (NEW.status = 'completed' AND OLD.status IS DISTINCT FROM 'completed'
                     AND NEW.result->>'editorial_drift_status' = 'in_sync')
  EXECUTE FUNCTION public.mp_catalog_editorial_rebaseline();

-- ---------------------------------------------------------------------------
-- A stopped verification names what did not hold.
ALTER FUNCTION public.mp_catalog_publish_plan(bigint, uuid, jsonb) RENAME TO mp_catalog_publish_plan_105;
REVOKE ALL ON FUNCTION public.mp_catalog_publish_plan_105(bigint, uuid, jsonb) FROM PUBLIC;
CREATE FUNCTION public.mp_catalog_publish_plan(p_ec bigint, p_auth uuid, p_ready jsonb DEFAULT NULL) RETURNS jsonb
LANGUAGE plpgsql STABLE SET search_path = pg_catalog, pg_temp SET jit = off AS $$
DECLARE
  res jsonb := public.mp_catalog_publish_plan_105(p_ec, p_auth, p_ready);
  r jsonb;
  m public.mp_catalog_mappings%ROWTYPE;
  obs jsonb;
  why text[] := '{}';
BEGIN
  IF coalesce(res->>'message', '') NOT LIKE 'The storefront changed after it was published.%' THEN RETURN res; END IF;
  r := coalesce(p_ready, public.mp_catalog_readiness_099(p_ec));
  SELECT * INTO m FROM public.mp_catalog_mappings WHERE ecommerce_id = p_ec;
  SELECT x.result INTO obs FROM public.mp_catalog_publication_requests x
  WHERE x.authorization_id = p_auth AND x.status = 'completed' ORDER BY x.completed_at DESC LIMIT 1;
  IF NOT coalesce((r->'storefront'->>'published')::boolean, false) THEN
    why := why || ('WooCommerce does not currently report the product as published (status '
                   || coalesce(nullif(m.woo_status, ''), 'unknown') || ')')::text;
  END IF;
  IF coalesce(obs->>'erp_publication_status', m.erp_publication_status, '') <> 'Published' THEN
    why := why || ('ERPNext content is ' || coalesce(obs->>'erp_publication_status', m.erp_publication_status, 'unknown'))::text;
  END IF;
  IF m.editorial_drift_status IS DISTINCT FROM 'in_sync' THEN
    why := why || ('content check: ' || coalesce(nullif(m.editorial_drift_detail, ''),
      'a stock readback saw different content without naming the field; use Check Editorial Content'))::text;
  END IF;
  IF r->'visibility'->>'visibility_status' IS DISTINCT FROM 'in_sync' THEN
    why := why || ('storefront visibility: intended ' || coalesce(r->'visibility'->>'intended_visibility', 'none')
                   || ', WooCommerce shows ' || coalesce(r->'visibility'->>'remote_visibility', 'not read back'))::text;
  END IF;
  RETURN res || jsonb_build_object('message',
    'The product was published, but the check afterwards did not hold: ' || array_to_string(why, '; ')
    || '. Nothing was overwritten.');
END;
$$;
REVOKE ALL ON FUNCTION public.mp_catalog_publish_plan(bigint, uuid, jsonb) FROM PUBLIC;

-- ---------------------------------------------------------------------------
-- The channels the page shows by default. A future channel is added here, not in the page.
SELECT public.mp_setting_register(
  'commerce.active_channels', 'Sales Channels', 'Active sales channels',
  'Channels shown by default in Inventory & Commerce Mapping. History of other channels stays available under All channels.',
  'json', '{"channels": [{"provider": "woocommerce", "site_key": "danks.store", "label": "WooCommerce"}]}'::jsonb,
  NULL, NULL, NULL, NULL, true, false, 100, 'implemented', 'migration 117');

ALTER FUNCTION public.mp_catalog_operator(jsonb) RENAME TO mp_catalog_operator_106;
REVOKE ALL ON FUNCTION public.mp_catalog_operator_106(jsonb) FROM PUBLIC;

-- Publish & Activate of a family variation: the draft, its membership and the authorization are one
-- transaction, so a refusal leaves nothing behind. Membership keeps its own permission check.
CREATE FUNCTION public.mp_catalog_publish_family(p jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp SET jit = off AS $$
DECLARE
  fam jsonb := p->'family';
  spec jsonb := p->'specification';
  who text := btrim(coalesce(p->>'operator', ''));
  ec_id bigint := CASE WHEN coalesce(p->>'ecommerce_id', '') ~ '^[1-9][0-9]*$' THEN (p->>'ecommerce_id')::bigint END;
  drafts bigint[];
  current_family text;
BEGIN
  -- A repeated submission is answered from the first one; it changes no membership.
  IF EXISTS (SELECT 1 FROM public.mp_catalog_publish_authorizations a
             WHERE a.request_key = nullif(btrim(coalesce(p->>'request_key', '')), '')) THEN
    RETURN public.mp_catalog_operator_106(p - 'family');
  END IF;
  IF who = '' THEN RAISE EXCEPTION 'An identified operator is required'; END IF;
  PERFORM pg_advisory_xact_lock(520052);
  IF ec_id IS NULL THEN
    IF jsonb_typeof(spec) IS DISTINCT FROM 'object' OR coalesce(spec->>'item_id', '') !~ '^[1-9][0-9]*$' THEN
      RAISE EXCEPTION 'Choose the inventory to sell';
    END IF;
    SELECT array_agg(x.nocopk ORDER BY x.nocopk) INTO drafts
    FROM public.ecommerce x JOIN public.mp_catalog_mappings mm ON mm.ecommerce_id = x.nocopk
    WHERE x.item_id = (spec->>'item_id')::bigint
      AND x.strain_id IS NOT DISTINCT FROM nullif(btrim(coalesce(spec->>'strain_id', '')), '')::bigint
      AND mm.recipe_id IS NOT DISTINCT FROM nullif(btrim(coalesce(spec->>'recipe_id', '')), '')::bigint
      AND regexp_replace(lower(coalesce(x.status, '')), '[^a-z0-9]', '', 'g')
        = regexp_replace(lower(coalesce(spec->>'status', '')), '[^a-z0-9]', '', 'g')
      AND lower(coalesce(x.provider, '')) = 'woocommerce'
      AND coalesce(x.site_key, '') = coalesce(nullif(btrim(spec->>'site_key'), ''), 'danks.store')
      AND mm.abandoned_at IS NULL AND mm.lifecycle_state IN ('draft', 'review_required');
    IF cardinality(drafts) > 1 THEN
      RAISE EXCEPTION 'Drafts % already exist for this inventory. Select the one to publish.', array_to_string(drafts, ', ');
    ELSIF cardinality(drafts) = 1 THEN
      ec_id := drafts[1];
    ELSE
      ec_id := (public.mp_catalog_operator_106(jsonb_build_object('action', 'create_draft', 'operator', who,
        'reason', 'Publish & Activate a product variation', 'name', p->'product'->>'public_title')
        || jsonb_strip_nulls(jsonb_build_object('item_id', spec->'item_id', 'strain_id', spec->'strain_id',
             'recipe_id', spec->'recipe_id', 'status', spec->'status', 'provider', 'woocommerce',
             'site_key', spec->'site_key')))->>'ecommerce_id')::bigint;
    END IF;
  END IF;
  SELECT v.family_key INTO current_family FROM public.mp_product_family_variations v
  WHERE v.ecommerce_id = ec_id AND v.retired_at IS NULL;
  IF current_family IS NULL THEN
    PERFORM public.mp_product_family(jsonb_build_object('action', 'add_variation', 'operator', who,
      'family_key', fam->>'family_key', 'ecommerce_id', ec_id, 'values', coalesce(fam->'values', '{}'::jsonb)));
  ELSIF current_family <> coalesce(fam->>'family_key', '') THEN
    RAISE EXCEPTION 'This product already belongs to the family %', current_family;
  END IF;
  -- The submission keeps the inputs as sent; 105 finds the draft that now exists.
  RETURN public.mp_catalog_operator_106(p - 'family') || jsonb_build_object('ecommerce_id', ec_id);
END;
$$;
REVOKE ALL ON FUNCTION public.mp_catalog_publish_family(jsonb) FROM PUBLIC;

CREATE FUNCTION public.mp_catalog_operator(p jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp SET jit = off AS $$
DECLARE
  act text := coalesce(nullif(btrim(p->>'action'), ''), 'list');
  res jsonb;
  ec_id bigint;
  zero text;
  path text[];
BEGIN
  IF act = 'publish_and_activate' AND jsonb_typeof(p->'family') = 'object' THEN
    RETURN public.mp_catalog_publish_family(p);
  END IF;
  res := public.mp_catalog_operator_106(p - 'family');

  IF act = 'list' THEN
    res := res || jsonb_build_object(
      'active_channels', coalesce(public.mp_setting_get_json('commerce.active_channels')->'channels', '[]'::jsonb),
      'publication_requests', coalesce((SELECT jsonb_agg(to_jsonb(q) ORDER BY q.created_at DESC) FROM (
          SELECT r.request_id, r.ecommerce_id, r.request_kind, r.provider, r.site_key, r.status, r.requested_by,
                 r.reason, r.error, r.created_at, r.completed_at
          FROM public.mp_catalog_publication_requests r ORDER BY r.created_at DESC LIMIT 100) q), '[]'::jsonb));
  ELSIF act = 'readiness' THEN
    ec_id := CASE WHEN coalesce(p->>'ecommerce_id', '') ~ '^[1-9][0-9]*$' THEN (p->>'ecommerce_id')::bigint END;
    SELECT 'Out of stock: WooCommerce confirmed zero stock on ' || to_char(m.last_synced_at AT TIME ZONE 'UTC',
             'YYYY-MM-DD HH24:MI') || ' UTC. It becomes available when stock is added.' INTO zero
    FROM public.mp_catalog_mappings m
    WHERE m.ecommerce_id = ec_id AND m.lifecycle_state = 'active' AND m.last_synced_at IS NOT NULL
      AND m.last_verified_stock = 0 AND m.last_sync_error IS NULL;
    FOREACH path SLICE 1 IN ARRAY ARRAY[['storefront', 'detail', ''], ['publish', 'availability', 'detail']] LOOP
      path := array_remove(path, '');
      IF zero IS NOT NULL AND res #>> path = 'Not purchasable: no stock has been verified on WooCommerce yet.' THEN
        res := jsonb_set(res, path, to_jsonb(zero));
      END IF;
    END LOOP;
    -- An attempt that stopped and was verified afterwards is history, not a current problem.
    IF res->'publish'->'authorization'->>'state' = 'failed'
       AND EXISTS (SELECT 1 FROM jsonb_array_elements(res->'publish'->'steps') s
                   WHERE s->>'key' = 'publication' AND s->>'state' = 'done')
       AND EXISTS (SELECT 1 FROM public.mp_catalog_publish_authorizations a
                   WHERE a.authorization_id = (res->'publish'->'authorization'->>'authorization_id')::uuid
                     AND a.message LIKE ANY (ARRAY['The storefront changed after it was published.%',
                                                   'The product was published, but the check afterwards did not hold:%']))
       AND EXISTS (SELECT 1 FROM public.mp_catalog_mappings m WHERE m.ecommerce_id = ec_id
                   AND m.lifecycle_state = 'active' AND m.editorial_drift_status = 'in_sync' AND m.woo_status = 'publish') THEN
      res := jsonb_set(res, '{publish,authorization}', res->'publish'->'authorization' || jsonb_build_object(
        'state', 'superseded',
        'message', 'An earlier attempt stopped. The product has since been read back as published with matching content.'));
    END IF;
  END IF;
  RETURN res;
END;
$$;
REVOKE ALL ON FUNCTION public.mp_catalog_operator(jsonb) FROM PUBLIC;
DO $$
BEGIN
  IF EXISTS (SELECT FROM pg_roles WHERE rolname = 'mp_catalog_operator') THEN
    REVOKE ALL ON FUNCTION public.mp_catalog_operator_106(jsonb) FROM mp_catalog_operator;
    GRANT EXECUTE ON FUNCTION public.mp_catalog_operator(jsonb) TO mp_catalog_operator;
  END IF;
END $$;

-- ---------------------------------------------------------------------------
-- A listing of an inactive channel (retired Ecwid) must not keep the pool of a product being activated: the new
-- product would stay an alias with no stock. Reservations and legacy holds are counted per pool, so they follow.
CREATE FUNCTION public.mp_catalog_pool_handoff() RETURNS trigger
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
DECLARE previous bigint;
BEGIN
  SELECT o.ecommerce_id INTO previous
  FROM public.mp_inventory_specs() mine
  JOIN public.mp_inventory_specs() o ON o.pool_key = mine.pool_key AND o.is_owner AND o.ecommerce_id <> mine.ecommerce_id
  JOIN public.ecommerce target ON target.nocopk = mine.ecommerce_id
  JOIN public.ecommerce owner ON owner.nocopk = o.ecommerce_id
  WHERE mine.ecommerce_id = NEW.ecommerce_id AND mine.size_kind IS DISTINCT FROM 'review'
    AND target.provider = 'woocommerce' AND target.site_key = 'danks.store' AND target.sync_enabled
    AND coalesce(target.external_product_id, '') ~ '^[1-9][0-9]*$' AND coalesce(target.erp_item_code, '') <> ''
    AND NOT EXISTS (
      SELECT 1 FROM jsonb_array_elements(public.mp_setting_get_json('commerce.active_channels',
             '{"channels":[{"provider":"woocommerce","site_key":"danks.store"}]}'::jsonb)->'channels') c
      WHERE lower(c->>'provider') = lower(coalesce(nullif(btrim(owner.provider), ''), 'ecwid'))
        AND c->>'site_key' = coalesce(nullif(btrim(owner.site_key), ''), 'dank_mushrooms'));
  IF previous IS NOT NULL THEN
    -- Writes a receipt that mp_commerce_restore_inventory_owner reverses.
    PERFORM public.mp_commerce_select_woo_inventory_owner(NEW.ecommerce_id, previous);
  END IF;
  RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION public.mp_catalog_pool_handoff() FROM PUBLIC;
CREATE TRIGGER mp_catalog_pool_handoff_insert AFTER INSERT ON public.mp_catalog_mappings
  FOR EACH ROW WHEN (NEW.lifecycle_state = 'active') EXECUTE FUNCTION public.mp_catalog_pool_handoff();
CREATE TRIGGER mp_catalog_pool_handoff_update AFTER UPDATE OF lifecycle_state ON public.mp_catalog_mappings
  FOR EACH ROW WHEN (NEW.lifecycle_state = 'active' AND OLD.lifecycle_state IS DISTINCT FROM 'active')
  EXECUTE FUNCTION public.mp_catalog_pool_handoff();

COMMIT;
