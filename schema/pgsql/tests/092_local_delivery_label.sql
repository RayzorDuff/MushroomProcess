BEGIN;
DO $test$
DECLARE
 b public.mp_shipping_boxes;
 pdf text;
BEGIN
 b.id:='00000000-0000-4000-8000-000000000001';
 b.external_order_id:='98765';
 b.reference:='Synthetic';
 b.details:='{"to_address":{"streetAddress":"100 Sample Street","city":"Test","state":"CO","ZIPCode":"01234-5678"}}';
 pdf:=convert_from(public.mp_shipping_internal_pdf(b,'local_delivery'),'UTF8');
 IF pdf NOT LIKE '%/Courier-Bold %' OR pdf NOT LIKE '%18 Tf 18 % (Order 98765)%'
   OR pdf NOT LIKE '%14 Tf 18 % (100 Sample Street)%' OR pdf NOT LIKE '%(CO 01234-5678)%'
   OR pdf NOT LIKE '%NOT VALID FOR POSTAGE%' OR pdf NOT LIKE '% 92 % 60 re f%'
   OR pdf NOT LIKE '%(Box Synthetic)%' THEN RAISE EXCEPTION 'Internal delivery label layout failed'; END IF;
 b.details:=jsonb_build_object('to_address',jsonb_build_object(
    'firstName',repeat('W',38),'lastName',repeat('X',38),'streetAddress',repeat('A',78),
    'secondaryAddress',repeat('B',39),'city',repeat('C',39),'state','CO','ZIPCode','01234-5678'));
 pdf:=convert_from(public.mp_shipping_internal_pdf(b,'local_delivery'),'UTF8');
 IF pdf NOT LIKE '%(CO 01234-5678)%' OR pdf NOT LIKE '%(BBBBB%'
    OR (SELECT count(*) FROM regexp_matches(pdf,' 92 [0-9.]+ 60 re f','g')) <> 170
 THEN RAISE EXCEPTION 'Long label lost routing or barcode'; END IF;
 IF convert_from(public.mp_shipping_internal_pdf(b,'test'),'UTF8') NOT LIKE '%TEST LABEL - DO NOT MAIL%'
 THEN RAISE EXCEPTION 'Test label changed'; END IF;
END
$test$;
ROLLBACK;
