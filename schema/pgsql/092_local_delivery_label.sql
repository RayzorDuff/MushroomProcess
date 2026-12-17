-- Bind method changes under lock and update future labels. Preserve existing PDF receipts.
BEGIN;
SET LOCAL lock_timeout='10s';
SELECT pg_advisory_xact_lock(520052);
DO $migration$
DECLARE
 original text := pg_get_functiondef('public.mp_shipping_internal_pdf(public.mp_shipping_boxes,text)'::regprocedure);
 updated text;
 action_sql text := pg_get_functiondef('public.mp_shipping_action(jsonb)'::regprocedure);
BEGIN
 -- Exact function bodies from clean 068 through 091, independent of pg_get_functiondef formatting.
 IF (SELECT encode(sha256(convert_to(prosrc,'UTF8')),'hex') FROM pg_proc
     WHERE oid='public.mp_shipping_internal_pdf(public.mp_shipping_boxes,text)'::regprocedure)
     IS DISTINCT FROM '01155900ff4776469cf007116801f9f8edbed3364731e643d63fd5ba61c5a322'
 OR (SELECT encode(sha256(convert_to(prosrc,'UTF8')),'hex') FROM pg_proc
     WHERE oid='public.mp_shipping_action(jsonb)'::regprocedure)
     IS DISTINCT FROM 'e0ff974f29c974faeb8c7accd2c2c59fd1dbaa1c3242f7c4e38abf320838d5e0'
 THEN RAISE EXCEPTION 'Unexpected renderer or shipping RPC. Verify migrations through 091.'; END IF;

 -- Avoid the 091 PL/pgSQL row variable named a in the assignment update.
 action_sql:=replace(action_sql,E'UPDATE public.mp_commerce_inventory_assignments a\n   SET delivery_method=next_method',
                     E'UPDATE public.mp_commerce_inventory_assignments AS assigned\n   SET delivery_method=next_method');
 action_sql:=replace(action_sql,'WHERE u.box_id=b.id AND (a.provider,a.site_key,a.reference)',
                     'WHERE u.box_id=b.id AND (assigned.provider,assigned.site_key,assigned.reference)');
 -- Check the confirmed selection under the existing row lock.
 EXECUTE replace(action_sql, $anchor$IF act='change_method' THEN$anchor$, $guard$IF act='change_method' THEN
  IF b.method IS DISTINCT FROM p->>'expected_method'
     OR b.external_order_id IS DISTINCT FROM p->>'external_order_id'
     OR b.provider IS DISTINCT FROM p->>'provider' THEN
   RAISE EXCEPTION 'Shipment changed. Reload and confirm the method again.';
  END IF;
  p:=p || jsonb_build_object('previous_method', b.method);$guard$);
 updated:=replace(original,'FOREACH line IN ARRAY lines LOOP',$layout$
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
  END IF;$layout$);
 updated:=replace(updated,'DECLARE', 'DECLARE line_no integer:=0; font_size integer:=11; columns_per_line integer:=39;');
 updated:=replace(updated,'BY 39 LOOP','BY columns_per_line LOOP');
 updated:=replace(updated,'least(pos+38,length(line))','least(pos+columns_per_line-1,length(line))');
 updated:=replace(updated,'BT /F1 11 Tf','BT /F1 ''||font_size||E'' Tf');
 updated:=replace(updated,'y:=y-14;','y:=y-font_size-3;');
 updated:=replace(updated,'/BaseFont /Helvetica ', '/BaseFont /''||CASE WHEN kind=''local_delivery'' THEN ''Courier-Bold'' ELSE ''Helvetica'' END||'' ');
 EXECUTE updated;
END
$migration$;
COMMIT;
