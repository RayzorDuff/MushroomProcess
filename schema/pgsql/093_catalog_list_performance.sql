-- Catalog performance repair.
-- Preserve historical inventory accounting while avoiding
-- repeated physical inventory calculations inside order loops.
BEGIN;

CREATE OR REPLACE FUNCTION public.mp_inventory_ecwid_order_units()
RETURNS TABLE(order_id text,site_key text,pool_key text,ordered bigint,dispatched bigint,open_order boolean)
LANGUAGE plpgsql STABLE AS $$
DECLARE o record;line jsonb;body jsonb;qty bigint;key text;keys text[];ids bigint[]; shipped_count bigint;
    cached_specs jsonb;
    cached_dispatches jsonb;
BEGIN
    -- Evaluate inventory specifications once per invocation.
    SELECT coalesce(jsonb_agg(to_jsonb(s)), '[]'::jsonb)
      INTO cached_specs
      FROM public.mp_inventory_specs() s;

    -- Evaluate dispatched physical units once per invocation.
    SELECT coalesce(jsonb_agg(to_jsonb(d)), '[]'::jsonb)
      INTO cached_dispatches
      FROM (
        SELECT m.ecommerce_orders_id AS order_pk,
               u.pool_key,
               count(DISTINCT u.unit_id) AS shipped_count
        FROM public._m2m_products_ecommerce_orders_ecommerce_orders m
        JOIN public.mp_inventory_units() u
          ON u.kind='product'
         AND u.unit_id=m.products_id
        WHERE u.shipped
        GROUP BY m.ecommerce_orders_id, u.pool_key
      ) d;

    FOR o IN SELECT * FROM public.ecommerce_orders
 WHERE lower(coalesce(nullif(trim(provider),''),'ecwid'))='ecwid'
 AND coalesce(nullif(ecwid_order_id,''),nullif(external_order_id,'')) IS NOT NULL
 AND upper(coalesce(payment_status,'')) NOT IN ('CANCELLED','CANCELED','REFUNDED','INCOMPLETE','FAILED') LOOP
  IF nullif(trim(o.items_json),'') IS NULL THEN
   IF upper(coalesce(o.status,'')) NOT IN ('SHIPPED','DELIVERED','WILL_NOT_DELIVER','RETURNED') THEN
    RAISE EXCEPTION 'Open Ecwid order without items: inventory review required';
   END IF;
   CONTINUE;
  END IF;
  BEGIN body:=o.items_json::jsonb;
  EXCEPTION WHEN others THEN RAISE EXCEPTION 'Invalid Ecwid order items: inventory review required'; END;
  IF jsonb_typeof(body)<>'array' THEN RAISE EXCEPTION 'Ecwid item array required'; END IF;
  keys:=ARRAY[]::text[];
  -- Match every line once, even when historical/overlapping listings share it.
  DECLARE totals jsonb := '{}'::jsonb; matched text[]; item_key text;
  BEGIN
   FOR line IN SELECT value FROM jsonb_array_elements(body) LOOP
    SELECT array_agg(DISTINCT s.pool_key) INTO matched
    FROM public.ecommerce e JOIN jsonb_to_recordset(cached_specs)
      AS s(ecommerce_id bigint, pool_key text)
      ON s.ecommerce_id=e.nocopk
    WHERE coalesce(nullif(line->>'sku',''),'#')=coalesce(nullif(e.external_sku,''),nullif(e.ecwid_sku,''))
    AND lower(coalesce(nullif(e.provider,''),'ecwid'))='ecwid'
    AND coalesce(nullif(e.site_key,''),'dank_mushrooms')=coalesce(nullif(o.site_key,''),'dank_mushrooms');
    IF matched IS NULL THEN CONTINUE; END IF;
    IF cardinality(matched)<>1 OR coalesce(line->>'quantity','') !~ '^[0-9]+$' THEN
     RAISE EXCEPTION 'Ambiguous Ecwid line or quantity requires inventory review'; END IF;
    key:=matched[1];
    totals:=totals||jsonb_build_object(key,coalesce((totals->>key)::bigint,0)+(line->>'quantity')::bigint);
   END LOOP;
   FOR key,item_key IN SELECT * FROM jsonb_each_text(totals) LOOP
    qty:=item_key::bigint;
   SELECT coalesce(max(d.shipped_count), 0)
      INTO shipped_count
      FROM jsonb_to_recordset(cached_dispatches)
        AS d(order_pk bigint, pool_key text, shipped_count bigint)
      WHERE d.order_pk=o.nocopk
        AND d.pool_key=key;
   order_id:=coalesce(nullif(o.external_order_id,''),o.ecwid_order_id,o.nocopk::text);
   site_key:=coalesce(nullif(o.site_key,''),'dank_mushrooms');pool_key:=key;ordered:=qty;
   dispatched:=least(qty,shipped_count);
   open_order:=upper(coalesce(o.status,'')) NOT IN ('SHIPPED','DELIVERED','WILL_NOT_DELIVER','RETURNED');
   RETURN NEXT;
   END LOOP;
  END;
 END LOOP;
END $$;

ALTER FUNCTION public.mp_inventory_ecwid_order_units()
    SET jit = off;

ALTER FUNCTION public.mp_catalog_operator(jsonb)
    SET jit = off;

COMMIT;
