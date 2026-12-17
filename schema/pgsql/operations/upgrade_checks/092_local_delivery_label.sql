-- Verify the exact installed bodies without assuming that a manually applied 092 has a ledger.
-- Reverse the reviewed 092 substitutions, check the original hashes, then replay
-- the substitutions in memory to reject partial or unexpected edits. No DDL.
WITH current_bodies AS (
 SELECT (SELECT prosrc FROM pg_proc WHERE oid=to_regprocedure('public.mp_shipping_action(jsonb)')) AS action,
        (SELECT prosrc FROM pg_proc WHERE oid=to_regprocedure('public.mp_shipping_internal_pdf(public.mp_shipping_boxes,text)')) AS pdf
), originals AS (
 SELECT *, replace(replace(replace(action, $guard$IF act='change_method' THEN
  IF b.method IS DISTINCT FROM p->>'expected_method'
     OR b.external_order_id IS DISTINCT FROM p->>'external_order_id'
     OR b.provider IS DISTINCT FROM p->>'provider' THEN
   RAISE EXCEPTION 'Shipment changed. Reload and confirm the method again.';
  END IF;
  p:=p || jsonb_build_object('previous_method', b.method);$guard$, $anchor$IF act='change_method' THEN$anchor$), 'WHERE u.box_id=b.id AND (assigned.provider,assigned.site_key,assigned.reference)', 'WHERE u.box_id=b.id AND (a.provider,a.site_key,a.reference)'), E'UPDATE public.mp_commerce_inventory_assignments AS assigned\n   SET delivery_method=next_method', E'UPDATE public.mp_commerce_inventory_assignments a\n   SET delivery_method=next_method') AS old_action,
           replace(replace(replace(replace(replace(replace(replace(pdf, '/BaseFont /''||CASE WHEN kind=''local_delivery'' THEN ''Courier-Bold'' ELSE ''Helvetica'' END||'' ', '/BaseFont /Helvetica '), 'y:=y-font_size-3;', 'y:=y-14;'), 'BT /F1 ''||font_size||E'' Tf', 'BT /F1 11 Tf'), 'least(pos+columns_per_line-1,length(line))', 'least(pos+38,length(line))'), 'BY columns_per_line LOOP', 'BY 39 LOOP'), 'DECLARE line_no integer:=0; font_size integer:=11; columns_per_line integer:=39;', 'DECLARE'), $layout$
 IF kind='local_delivery' THEN
  -- Keep routing information above the barcode. Put box identifiers below it.
  lines:=ARRAY['LOCAL DELIVERY - NOT VALID FOR POSTAGE',lines[4],lines[6],lines[7],
               lines[8],lines[9],lines[10],lines[5],lines[11]];
 END IF;
 FOREACH line IN ARRAY lines LOOP
  line_no:=line_no+1;
  IF kind='local_delivery' THEN
   IF line_no=8 THEN y:=72; END IF;
   font_size:=CASE WHEN line_no=2 THEN 18 WHEN line_no BETWEEN 3 AND 7 THEN
      CASE WHEN coalesce(length(lines[3]),0)+coalesce(length(lines[4]),0)+coalesce(length(lines[5]),0)+coalesce(length(lines[6]),0) > 130 THEN 11 ELSE 14 END ELSE 10 END;
   columns_per_line:=floor(252/(font_size*0.6));
  END IF;$layout$, 'FOREACH line IN ARRAY lines LOOP') AS old_pdf
 FROM current_bodies
)
SELECT CASE
 WHEN encode(sha256(convert_to(action,'UTF8')),'hex') = 'e0ff974f29c974faeb8c7accd2c2c59fd1dbaa1c3242f7c4e38abf320838d5e0'
  AND encode(sha256(convert_to(pdf,'UTF8')),'hex') = '01155900ff4776469cf007116801f9f8edbed3364731e643d63fd5ba61c5a322' THEN 'pending'
 WHEN encode(sha256(convert_to(old_action,'UTF8')),'hex') = 'e0ff974f29c974faeb8c7accd2c2c59fd1dbaa1c3242f7c4e38abf320838d5e0'
  AND encode(sha256(convert_to(old_pdf,'UTF8')),'hex') = '01155900ff4776469cf007116801f9f8edbed3364731e643d63fd5ba61c5a322'
  AND action = replace(replace(replace(old_action, E'UPDATE public.mp_commerce_inventory_assignments a\n   SET delivery_method=next_method', E'UPDATE public.mp_commerce_inventory_assignments AS assigned\n   SET delivery_method=next_method'), 'WHERE u.box_id=b.id AND (a.provider,a.site_key,a.reference)', 'WHERE u.box_id=b.id AND (assigned.provider,assigned.site_key,assigned.reference)'), $anchor$IF act='change_method' THEN$anchor$, $guard$IF act='change_method' THEN
  IF b.method IS DISTINCT FROM p->>'expected_method'
     OR b.external_order_id IS DISTINCT FROM p->>'external_order_id'
     OR b.provider IS DISTINCT FROM p->>'provider' THEN
   RAISE EXCEPTION 'Shipment changed. Reload and confirm the method again.';
  END IF;
  p:=p || jsonb_build_object('previous_method', b.method);$guard$)
  AND pdf = replace(replace(replace(replace(replace(replace(replace(old_pdf, 'FOREACH line IN ARRAY lines LOOP', $layout$
 IF kind='local_delivery' THEN
  -- Keep routing information above the barcode. Put box identifiers below it.
  lines:=ARRAY['LOCAL DELIVERY - NOT VALID FOR POSTAGE',lines[4],lines[6],lines[7],
               lines[8],lines[9],lines[10],lines[5],lines[11]];
 END IF;
 FOREACH line IN ARRAY lines LOOP
  line_no:=line_no+1;
  IF kind='local_delivery' THEN
   IF line_no=8 THEN y:=72; END IF;
   font_size:=CASE WHEN line_no=2 THEN 18 WHEN line_no BETWEEN 3 AND 7 THEN
      CASE WHEN coalesce(length(lines[3]),0)+coalesce(length(lines[4]),0)+coalesce(length(lines[5]),0)+coalesce(length(lines[6]),0) > 130 THEN 11 ELSE 14 END ELSE 10 END;
   columns_per_line:=floor(252/(font_size*0.6));
  END IF;$layout$), 'DECLARE', 'DECLARE line_no integer:=0; font_size integer:=11; columns_per_line integer:=39;'), 'BY 39 LOOP', 'BY columns_per_line LOOP'), 'least(pos+38,length(line))', 'least(pos+columns_per_line-1,length(line))'), 'BT /F1 11 Tf', 'BT /F1 ''||font_size||E'' Tf'), 'y:=y-14;', 'y:=y-font_size-3;'), '/BaseFont /Helvetica ', '/BaseFont /''||CASE WHEN kind=''local_delivery'' THEN ''Courier-Bold'' ELSE ''Helvetica'' END||'' ')
 THEN 'applied'
 ELSE 'unknown' END
FROM originals;
