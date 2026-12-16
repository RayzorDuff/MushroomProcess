-- Change only newly generated internal delivery labels. Keep existing PDF receipts.
BEGIN;
SET LOCAL lock_timeout='10s';
SELECT pg_advisory_xact_lock(520052);
DO $migration$
DECLARE
 original text := pg_get_functiondef('public.mp_shipping_internal_pdf(public.mp_shipping_boxes,text)'::regprocedure);
 updated text;
BEGIN
 IF position('BY 39 LOOP' in original)=0 OR position('y:=y-14;' in original)=0
    OR position('left(address->>''city'',39)' in original)=0
    OR position('/BaseFont /Helvetica ' in original)=0
    OR position('BT /F1 11 Tf' in original)=0 OR position('least(pos+38,length(line))' in original)=0
 THEN RAISE EXCEPTION 'Unexpected internal label definition. Check migrations 068 and 069.'; END IF;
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
   font_size:=CASE WHEN line_no=2 THEN 18 WHEN line_no BETWEEN 3 AND 7 THEN 14 ELSE 10 END;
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
