-- #144: Derive persisted package size from package_size, net_weight_oz, net_weight_g, or lot unit_size
-- so assignment rows and box contents agree without inventing display values.
BEGIN;
SET LOCAL lock_timeout='10s';
SELECT pg_advisory_xact_lock(520052);

CREATE OR REPLACE FUNCTION public.mp_shipping_unit_display(a public.mp_commerce_inventory_assignments)
RETURNS jsonb LANGUAGE sql STABLE SET search_path=pg_catalog,pg_temp AS $$
 SELECT jsonb_build_object(
   'item_name', coalesce(nullif(line.value->>'name',''), i.name),
   'strain', s.species_strain,
   'size', coalesce(
     nullif(btrim(pr.package_size), ''),
     CASE
       WHEN pr.net_weight_oz IS NOT NULL AND pr.net_weight_oz > 0 THEN
         trim(trailing '.' FROM trim(trailing '0' FROM round(pr.net_weight_oz::numeric, 2)::text)) || ' oz'
       WHEN pr.net_weight_g IS NOT NULL AND pr.net_weight_g BETWEEN 27.85 AND 30.35 THEN
         '1 oz'
       WHEN pr.net_weight_g IS NOT NULL AND pr.net_weight_g > 0
            AND round(pr.net_weight_g / 28.349523125) >= 2
            AND abs(pr.net_weight_g - round(pr.net_weight_g / 28.349523125) * 28.349523125) <= 0.5 THEN
         round(pr.net_weight_g / 28.349523125)::integer::text || ' oz'
       WHEN pr.net_weight_g IS NOT NULL AND pr.net_weight_g > 0 THEN
         trim(trailing '.' FROM trim(trailing '0' FROM round(pr.net_weight_g::numeric, 2)::text)) || ' g'
     END,
     CASE
       WHEN lo.unit_size IS NOT NULL THEN
         trim(trailing '.' FROM trim(trailing '0' FROM lo.unit_size::numeric::text)) || ' lb'
     END
   )
 )
 FROM public.mp_commerce_orders o
 LEFT JOIN LATERAL (
   SELECT value FROM jsonb_array_elements(coalesce(o.snapshot->'lines','[]')) WHERE value->>'line_id'=a.line_id LIMIT 1
 ) line ON true
 LEFT JOIN public.products pr ON a.kind='product' AND pr.nocopk=a.unit_id
 LEFT JOIN public.lots lo ON a.kind='lot' AND lo.nocopk=a.unit_id
 LEFT JOIN public.items i ON i.nocopk=coalesce(pr.item_id,lo.item_id)
 LEFT JOIN public.strains s ON s.nocopk=coalesce(pr.strain_id,lo.strain_id)
 WHERE (o.provider,o.site_key,o.external_order_id)=(a.provider,a.site_key,a.external_order_id);
$$;

COMMIT;
