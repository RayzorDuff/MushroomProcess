SELECT coalesce(jsonb_agg(to_jsonb(listed) ORDER BY listed.order_id::bigint DESC),'[]'::jsonb) AS orders
FROM (
 SELECT o.external_order_id AS order_id,o.site_key,o.status,
 o.snapshot->>'currency' AS currency,o.snapshot->>'total' AS total,
 o.snapshot->>'payment_processor' AS payment_processor,o.reservation_confirmed AS confirmed,o.fulfilled,
 coalesce((SELECT jsonb_agg(line||jsonb_build_object('woo_product_id',e.external_product_id,'woo_variation_id',e.external_variation_id,'woo_sku',e.external_sku))
 FROM jsonb_array_elements(o.snapshot->'lines') line LEFT JOIN public.ecommerce e ON e.nocopk=(line->>'ecommerce_id')::bigint),'[]'::jsonb) AS lines,
 coalesce((SELECT jsonb_agg(jsonb_build_object('line_id',u.line_id,'code',
 CASE WHEN u.kind='product' THEN product.product_id ELSE lot.lot_id END,
 'strain',st.species_strain,
 'size',coalesce(
   nullif(btrim(product.package_size),''),
   CASE WHEN product.net_weight_oz IS NOT NULL AND product.net_weight_oz > 0
        THEN trim(trailing '.' FROM trim(trailing '0' FROM round(product.net_weight_oz::numeric, 2)::text)) || ' oz'
        WHEN product.net_weight_g IS NOT NULL AND product.net_weight_g BETWEEN 27.85 AND 30.35
        THEN '1 oz'
        WHEN product.net_weight_g IS NOT NULL AND product.net_weight_g > 0
        THEN trim(trailing '.' FROM trim(trailing '0' FROM round(product.net_weight_g::numeric, 2)::text)) || ' g'
   END,
   CASE WHEN lot.unit_size IS NOT NULL
        THEN trim(trailing '.' FROM trim(trailing '0' FROM lot.unit_size::numeric::text)) || ' lb'
   END
 ),
 'assigned_at',s.created_at,'delivery_state',CASE WHEN a.reference IS NOT NULL AND a.handoff_at IS NULL THEN 'Pending handoff' ELSE 'Previously dispatched' END))
 FROM public.mp_commerce_shipped_units u
 JOIN public.mp_commerce_shipments s USING(provider,site_key,external_order_id,movement_reference)
 LEFT JOIN public.products product ON u.kind='product' AND product.nocopk=u.unit_id
 LEFT JOIN public.lots lot ON u.kind='lot' AND lot.nocopk=u.unit_id
 LEFT JOIN public.strains st ON st.nocopk=coalesce(product.strain_id,lot.strain_id)
 LEFT JOIN public.mp_commerce_inventory_assignments a ON (a.provider,a.site_key,a.reference)=(u.provider,u.site_key,u.movement_reference)
 WHERE (u.provider,u.site_key,u.external_order_id)=(o.provider,o.site_key,o.external_order_id)),'[]'::jsonb) AS assigned_units,
 coalesce((SELECT jsonb_agg(jsonb_build_object('reference',k.reference,'state',k.state,'method',k.method,'tracking',k.tracking))
 FROM public.mp_commerce_packages k WHERE (k.provider,k.site_key,k.external_order_id)=(o.provider,o.site_key,o.external_order_id)),'[]'::jsonb) AS packages
 FROM public.mp_commerce_orders o WHERE o.provider='woocommerce' AND o.site_key='danks.store'
 AND o.status IN ('processing','completed','pending','on-hold')
 ORDER BY o.external_order_id::bigint DESC LIMIT 100
) listed;
