-- Physical inventory assignment is independent of carrier handoff and financial posting.
BEGIN;
SET LOCAL lock_timeout='10s';
SELECT pg_advisory_xact_lock(520052);
CREATE TABLE public.mp_commerce_inventory_assignments (
 provider text NOT NULL,site_key text NOT NULL,external_order_id text NOT NULL,line_id text NOT NULL,
 reference text NOT NULL,kind text NOT NULL CHECK(kind IN ('product','lot')),unit_id bigint NOT NULL,
 product_code text NOT NULL,operator text NOT NULL,assigned_at timestamptz NOT NULL DEFAULT now(),
 delivery_method text NOT NULL CHECK(delivery_method IN ('shipping','pickup','local_delivery')),
 handoff_at timestamptz,carrier text,tracking_number text,label_reference text,
 PRIMARY KEY(provider,site_key,reference),UNIQUE(kind,unit_id),
 FOREIGN KEY(provider,site_key,reference) REFERENCES public.mp_commerce_shipments(provider,site_key,movement_reference)
);
COMMENT ON TABLE public.mp_commerce_inventory_assignments IS
 'MP inventory has left available stock; handoff_at remains NULL until a separate delivery action. No automatic Woo completion or ERP shipment receipt.';
-- Reuse the installed, shared-pool-aware atomic movement contracts in private
-- copies. Existing dispatch routes retain their tracking and delivery gates.
DO $$
DECLARE original text;changed text;signature text;new_name text;
BEGIN
 FOREACH signature IN ARRAY ARRAY['public.mp_commerce_dispatch_products(text,text,text)', 'public.mp_commerce_dispatch(text,text,text)'] LOOP
  original:=pg_get_functiondef(signature::regprocedure);
  new_name:=CASE WHEN signature LIKE '%dispatch_products(%' THEN 'mp_commerce_assign_products_internal' ELSE 'mp_commerce_assign_package_internal' END;
  changed:=replace(original,'FUNCTION '||split_part(signature,'(',1)||'(', 'FUNCTION public.'||new_name||'(');
  IF changed=original OR position('IF k.method=''shipping'' AND' IN changed)=0
     OR position('INSERT INTO public.mp_commerce_shipment_delivery' IN changed)=0 THEN
   RAISE EXCEPTION 'Unknown installed dispatch definition; review assignment migration'; END IF;
  changed:=replace(changed,'IF k.method=''shipping'' AND','IF false AND');
  changed:=regexp_replace(changed,'INSERT INTO public[.]mp_commerce_shipment_delivery[^;]+;', '', 'g');
  changed:=replace(changed,'public.mp_commerce_dispatch_products(', 'public.mp_commerce_assign_products_internal(');
  EXECUTE changed;
 END LOOP;
END $$;
CREATE FUNCTION public.mp_commerce_assign_inventory(p jsonb) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE saved public.mp_commerce_inventory_assignments%ROWTYPE;
 packet jsonb;ref text;unit bigint;unit_kind text;result text;
BEGIN
 PERFORM pg_advisory_xact_lock(520052);
 IF p->>'provider' IS DISTINCT FROM 'woocommerce' OR coalesce(p->>'external_order_id','') !~ '^[1-9][0-9]*$'
 OR coalesce(p->>'line_id','') !~ '^[1-9][0-9]*$' OR coalesce(btrim(p->>'operator'),'')=''
 OR coalesce(p->>'method','') NOT IN ('shipping','pickup','local_delivery')
 OR coalesce(p->>'allow_unlike','false')<>'false' THEN
  RAISE EXCEPTION 'Reviewed Woo order, line, operator and delivery method required; substitutions need separate review'; END IF;
 unit_kind:=CASE WHEN p->>'product_code' LIKE 'LOT-%' THEN 'lot' WHEN p->>'product_code' LIKE 'PROD-%' THEN 'product' END;
 IF unit_kind IS NULL THEN RAISE EXCEPTION 'Scan a Product or sellable whole Lot'; END IF;
 IF unit_kind='product' THEN SELECT nocopk INTO STRICT unit FROM public.products WHERE product_id=p->>'product_code';
 ELSE SELECT nocopk INTO STRICT unit FROM public.lots WHERE lot_id=p->>'product_code'; END IF;
 SELECT * INTO saved FROM public.mp_commerce_inventory_assignments WHERE kind=unit_kind AND unit_id=unit;
 IF FOUND THEN
  IF (saved.provider,saved.site_key,saved.external_order_id,saved.line_id,saved.delivery_method)
   IS DISTINCT FROM (p->>'provider',p->>'site_key',p->>'external_order_id',p->>'line_id',p->>'method') THEN
   RAISE EXCEPTION 'Unit already assigned to a different order, line or delivery method'; END IF;
  RETURN jsonb_build_object('ok',true,'status','duplicate','reference',saved.reference,'product_code',saved.product_code);
 END IF;
 ref:='mp-assign-'||md5(jsonb_build_array(p->>'provider',p->>'site_key',p->>'external_order_id',p->>'line_id',unit_kind,unit)::text);
 packet:=p||jsonb_build_object('reference',ref);
 IF unit_kind='product' THEN PERFORM public.mp_commerce_pick(packet);
 ELSE PERFORM public.mp_commerce_pick_lot(packet); END IF;
 result:=public.mp_commerce_assign_package_internal(p->>'provider',p->>'site_key',ref);
 INSERT INTO public.mp_commerce_inventory_assignments(provider,site_key,external_order_id,line_id,reference,kind,unit_id,product_code,operator,delivery_method)
 VALUES(p->>'provider',p->>'site_key',p->>'external_order_id',p->>'line_id',ref,unit_kind,unit,p->>'product_code',p->>'operator',p->>'method');
 RETURN jsonb_build_object('ok',true,'status','assigned','progress',result,'reference',ref,'product_code',p->>'product_code');
END $$;
CREATE FUNCTION public.mp_commerce_assignment_search(p jsonb) RETURNS jsonb LANGUAGE sql STABLE SET jit=off AS $$
 WITH candidates AS MATERIALIZED (
 SELECT DISTINCT u.kind,u.unit_id,
 CASE WHEN u.kind='product' THEN product.product_id ELSE lot.lot_id END AS product_code,
 coalesce(nullif(item.name,''),product.name_mat,lot.item_name_mat) AS name,
 strain.species_strain,location.name AS storage_location,
 CASE WHEN u.kind='product' THEN product.package_size ELSE lot.unit_size::text END AS size
 FROM public.mp_commerce_orders o JOIN public.mp_commerce_reservations r USING(provider,site_key,external_order_id)
 JOIN public.mp_inventory_specs() s ON s.ecommerce_id=r.ecommerce_id
 JOIN public.mp_inventory_units() u ON u.pool_key=s.pool_key AND u.eligible
 LEFT JOIN public.products product ON u.kind='product' AND product.nocopk=u.unit_id
 LEFT JOIN public.lots lot ON u.kind='lot' AND lot.nocopk=u.unit_id
 LEFT JOIN public.items item ON item.nocopk=coalesce(product.item_id,lot.item_id)
 LEFT JOIN public.strains strain ON strain.nocopk=coalesce(product.strain_id,lot.strain_id)
 LEFT JOIN public.locations location ON location.nocopk=coalesce(product.storage_location_id,lot.location_id)
 WHERE o.provider='woocommerce' AND o.site_key=p->>'site_key' AND o.external_order_id=p->>'external_order_id'
 AND r.line_id=p->>'line_id' AND r.quantity>0 AND o.reservation_confirmed
 AND o.status IN ('processing','completed') AND jsonb_array_length(o.snapshot->'refunds')=0
 AND NOT EXISTS(SELECT 1 FROM public.mp_commerce_picks x WHERE u.kind='product' AND x.product_id=u.unit_id)
 AND NOT EXISTS(SELECT 1 FROM public.mp_commerce_lot_picks x WHERE u.kind='lot' AND x.lot_id=u.unit_id)
 AND NOT EXISTS(SELECT 1 FROM public.mp_commerce_shipped_units x WHERE x.kind=u.kind AND x.unit_id=u.unit_id)
 ), filtered AS (
 SELECT * FROM candidates WHERE position(lower(coalesce(p->>'query','')) IN lower(concat_ws(' ',product_code,name,species_strain,size,storage_location)))>0
 ), page AS (SELECT * FROM filtered ORDER BY product_code LIMIT 50)
 SELECT jsonb_build_object('ok',true,'products',coalesce((SELECT jsonb_agg(to_jsonb(page)) FROM page),'[]'::jsonb),
 'count',(SELECT count(*) FROM filtered),'has_more',(SELECT count(*) FROM filtered)>50);
$$;
ALTER FUNCTION public.mp_commerce_assign_inventory(jsonb) SET jit=off;
ALTER FUNCTION public.mp_commerce_assign_package_internal(text,text,text) SET jit=off;
ALTER FUNCTION public.mp_commerce_assign_products_internal(text,text,text) SET jit=off;
REVOKE ALL ON public.mp_commerce_inventory_assignments FROM PUBLIC;
REVOKE ALL ON FUNCTION public.mp_commerce_assign_inventory(jsonb),public.mp_commerce_assignment_search(jsonb),
 public.mp_commerce_assign_package_internal(text,text,text),public.mp_commerce_assign_products_internal(text,text,text) FROM PUBLIC;
COMMIT;
