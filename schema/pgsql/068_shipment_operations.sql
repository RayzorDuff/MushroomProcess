-- #127. Requires 066 and is independent of 067 (which owns the carrier worker).
BEGIN;
SET LOCAL lock_timeout='10s';
SELECT pg_advisory_xact_lock(520052);
CREATE TABLE public.mp_shipping_internal_labels (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
 box_id uuid NOT NULL REFERENCES public.mp_shipping_boxes,
 kind text NOT NULL CHECK (kind IN ('local_delivery','test')),
 box_version integer NOT NULL,
 label_pdf bytea NOT NULL,
 label_sha256 text NOT NULL CHECK (label_sha256=encode(sha256(label_pdf),'hex')),
 UNIQUE (box_id, kind, box_version),
 UNIQUE (id,box_id)
);
ALTER TABLE public.mp_shipping_print_jobs ADD COLUMN artifact_id uuid,
 ADD FOREIGN KEY (artifact_id,box_id) REFERENCES public.mp_shipping_internal_labels(id,box_id);

CREATE FUNCTION public.mp_shipping_unit_display(a public.mp_commerce_inventory_assignments)
RETURNS jsonb LANGUAGE sql STABLE SET search_path=pg_catalog,pg_temp AS $$
 SELECT jsonb_build_object('item_name',coalesce(nullif(line.value->>'name',''),i.name),
   'strain',s.species_strain,'size',coalesce(pr.package_size,lo.unit_size::text))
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

CREATE FUNCTION public.mp_shipping_validate_package(method text, detail jsonb)
RETURNS void LANGUAGE plpgsql SET search_path=pg_catalog,pg_temp AS $$
DECLARE field text; value text; destination jsonb:=detail->'to_address'; mailing text:=detail->>'mailing_date';
BEGIN
 IF method='pickup' THEN RETURN; END IF;
 FOREACH field IN ARRAY ARRAY['firstName','lastName','streetAddress','city','state','ZIPCode'] LOOP
  IF nullif(btrim(destination->>field),'') IS NULL THEN RAISE EXCEPTION 'Complete the recipient and delivery address'; END IF;
 END LOOP;
 IF destination->>'state' !~ '^[A-Z]{2}$' OR destination->>'ZIPCode' !~ '^[0-9]{5}$' THEN
  RAISE EXCEPTION 'Enter a two-letter state and five-digit ZIP code';
 END IF;
 IF method='local_delivery' THEN RETURN; END IF;
 FOREACH field IN ARRAY ARRAY['pounds','ounces','length','width','height'] LOOP
  value:=detail->>field;
  IF coalesce(value,'') !~ '^[0-9]{1,3}(\.[0-9]{1,2})?$' THEN
   RAISE EXCEPTION 'Enter % with up to two decimal places', field;
  END IF;
  IF field NOT IN ('pounds','ounces') AND value::numeric<=0 THEN
   RAISE EXCEPTION 'Package dimensions must be positive';
  END IF;
 END LOOP;
 IF (detail->>'pounds')::numeric<>trunc((detail->>'pounds')::numeric)
    OR (detail->>'ounces')::numeric>=16
    OR (detail->>'weight_oz')::numeric IS DISTINCT FROM
       (detail->>'pounds')::numeric*16+(detail->>'ounces')::numeric THEN
  RAISE EXCEPTION 'Enter whole pounds and fewer than 16 additional ounces';
 END IF;
 IF coalesce(mailing,'') !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$' THEN RAISE EXCEPTION 'Select a mailing date'; END IF;
 PERFORM mailing::date;
EXCEPTION WHEN datetime_field_overflow OR invalid_datetime_format THEN
 RAISE EXCEPTION 'Select a valid calendar date';
END $$;

-- Render a one-page ASCII PDF in the transaction that persists and queues it.
-- Code 39 encodes the hexadecimal box UUID with start/stop symbols.
CREATE FUNCTION public.mp_shipping_internal_pdf(b public.mp_shipping_boxes, kind text)
RETURNS bytea LANGUAGE plpgsql SET search_path=pg_catalog,pg_temp AS $$
DECLARE
 address jsonb:=b.details->'to_address';
 lines text[];
 line text;
 stream text:='';
 document text:=E'%PDF-1.4\n';
 objects text[];
 chunk text; octet integer; pos integer;
 offsets integer[]:='{}';
 y integer:=396;
 x numeric:=23;
 width numeric;
 pattern integer;
 bars integer[]:=ARRAY[52,289,97,352,49,304,112,37,292,100,265,73,328,25,280,88,148];
 alphabet text:='0123456789ABCDEF*';
 code text:='*'||upper(replace(b.id::text,'-',''))||'*';
 i integer; j integer; xref integer;
BEGIN
 lines:=ARRAY['MushroomProcess',
   CASE kind WHEN 'test' THEN 'TEST LABEL - DO NOT MAIL' ELSE 'LOCAL DELIVERY - PACKAGE LABEL' END,
   'NOT VALID FOR POSTAGE',
   'Order '||left(b.external_order_id,39),'Box '||left(b.reference,120),
   left(concat_ws(' ',address->>'firstName',address->>'lastName'),78),
   left(address->>'streetAddress',78),left(address->>'secondaryAddress',39),
   left(concat_ws(' ',address->>'city',address->>'state',address->>'ZIPCode'),78),
   b.id::text];
 FOREACH line IN ARRAY lines LOOP
  IF nullif(btrim(line),'') IS NULL THEN CONTINUE; END IF;
  FOR pos IN 1..length(line) BY 39 LOOP
   chunk:='';
   FOR j IN pos..least(pos+38,length(line)) LOOP
    octet:=ascii(substr(line,j,1));
    IF octet BETWEEN 32 AND 126 AND octet NOT IN (40,41,92) THEN
     chunk:=chunk||chr(octet);
    ELSIF octet BETWEEN 32 AND 255 THEN
     chunk:=chunk||chr(92)||(octet/64)::text||((octet/8)%8)::text||(octet%8)::text;
    ELSE
     chunk:=chunk||'?';
    END IF;
   END LOOP;
   stream:=stream||format(E'BT /F1 11 Tf 18 %s Td (%s) Tj ET\n',y,chunk);
   y:=y-14;
  END LOOP;
 END LOOP;
 FOR i IN 1..length(code) LOOP
  pattern:=bars[strpos(alphabet,substr(code,i,1))];
  FOR j IN 0..8 LOOP
   width:=CASE WHEN (pattern & (256 >> j))<>0 THEN 1.3 ELSE 0.5 END;
   IF j%2=0 THEN stream:=stream||format(E'%s 92 %s 60 re f\n',x,width); END IF;
   x:=x+width;
  END LOOP;
  x:=x+0.5;
 END LOOP;
 objects:=ARRAY[
  '<< /Type /Catalog /Pages 2 0 R >>',
  '<< /Type /Pages /Count 1 /Kids [3 0 R] >>',
  '<< /Type /Page /Parent 2 0 R /MediaBox [0 0 288 432] /Resources << /Font << /F1 4 0 R >> >> /Contents 5 0 R >>',
  '<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >>',
  format(E'<< /Length %s >>\nstream\n%sendstream',octet_length(stream),stream)
 ];
 FOR i IN 1..cardinality(objects) LOOP
  offsets:=array_append(offsets,octet_length(document));
  document:=document||format(E'%s 0 obj\n%s\nendobj\n',i,objects[i]);
 END LOOP;
 xref:=octet_length(document);
 document:=document||E'xref\n0 6\n0000000000 65535 f \n';
 FOREACH i IN ARRAY offsets LOOP
  document:=document||lpad(i::text,10,'0')||E' 00000 n \n';
 END LOOP;
 RETURN convert_to(document||format(E'trailer\n<< /Size 6 /Root 1 0 R >>\nstartxref\n%s\n%%%%EOF\n',xref),'UTF8');
END $$;

CREATE FUNCTION public.mp_shipping_internal_action(box uuid, p jsonb)
RETURNS jsonb LANGUAGE plpgsql SET search_path=pg_catalog,pg_temp AS $$
DECLARE
 b public.mp_shipping_boxes%ROWTYPE;
 f public.mp_shipping_internal_labels%ROWTYPE;
 attempt record;
 act text:=p->>'action';
 label_kind text:=p->>'kind';
 reason text:=nullif(btrim(p->>'reason'),'');
 pdf bytea;
 qid bigint;
BEGIN
 SELECT * INTO STRICT b FROM public.mp_shipping_boxes WHERE id=box FOR UPDATE;
 IF act='attempts' THEN
  RETURN jsonb_build_object('id',b.id,'site_key',b.site_key,'box',b.reference,'attempts',coalesce((
    SELECT jsonb_agg(jsonb_build_object('queue_id',j.queue_id,'box',b.reference,
      'label',coalesce(f0.kind,'carrier'),'status',q.print_status,'created_at',j.created_at,
      'claimed_by',j.claimed_by,'result',j.result,'error',q.error_msg,
      'current',CASE WHEN j.artifact_id IS NULL THEN j.queue_id=(
        SELECT max(j2.queue_id) FROM public.mp_shipping_print_jobs j2 WHERE j2.box_id=b.id AND j2.artifact_id IS NULL)
        ELSE f0.box_version=b.version AND j.queue_id=(
        SELECT max(j2.queue_id) FROM public.mp_shipping_print_jobs j2 WHERE j2.artifact_id=j.artifact_id) END,
      'confirmed',CASE WHEN j.artifact_id IS NULL THEN b.print_state='confirmed' ELSE EXISTS(SELECT FROM public.mp_shipping_audit au WHERE au.box_id=b.id
        AND au.action='confirm_internal' AND au.detail->>'queue_id'=j.queue_id::text) END)
      ORDER BY j.queue_id DESC)
    FROM public.mp_shipping_print_jobs j JOIN public.print_queue q ON q.nocopk=j.queue_id
    LEFT JOIN public.mp_shipping_internal_labels f0 ON f0.id=j.artifact_id WHERE j.box_id=b.id
  ),'[]'));
 END IF;
 IF act='internal_label' THEN
  IF b.handover_at IS NOT NULL OR b.preparation<>'ready' OR coalesce(label_kind,'') NOT IN ('local_delivery','test')
  THEN RAISE EXCEPTION 'Select a prepared box awaiting handover and an internal label type'; END IF;
  IF label_kind='local_delivery' THEN PERFORM public.mp_shipping_validate_package('local_delivery',b.details); END IF;
  SELECT * INTO f FROM public.mp_shipping_internal_labels
  WHERE box_id=b.id AND box_version=b.version AND mp_shipping_internal_labels.kind=p->>'kind';
  IF FOUND THEN RETURN jsonb_build_object('ok',true,'duplicate',true,'id',b.id); END IF;
  IF EXISTS (SELECT FROM public.mp_shipping_print_jobs j JOIN public.print_queue q ON q.nocopk=j.queue_id
    WHERE j.box_id=b.id AND q.print_status IN ('Queued','Printing')) THEN
   RAISE EXCEPTION 'Resolve the pending print before queueing a label';
  END IF;
  pdf:=public.mp_shipping_internal_pdf(b,label_kind);
  INSERT INTO public.mp_shipping_internal_labels(box_id,kind,box_version,label_pdf,label_sha256)
  VALUES(b.id,label_kind,b.version,pdf,encode(sha256(pdf),'hex')) RETURNING * INTO f;
 ELSE
  SELECT j.queue_id,j.artifact_id,q.print_status INTO STRICT attempt
  FROM public.mp_shipping_print_jobs j JOIN public.print_queue q ON q.nocopk=j.queue_id
  WHERE j.box_id=b.id AND j.queue_id=(p->>'queue_id')::bigint AND j.artifact_id IS NOT NULL;
  SELECT * INTO STRICT f FROM public.mp_shipping_internal_labels WHERE id=attempt.artifact_id;
  IF act='confirm_internal' THEN
   IF attempt.print_status<>'Printed' OR p->>'operator_confirmed_idle' IS DISTINCT FROM 'true' THEN RAISE EXCEPTION 'Wait for the printer submission before confirming output'; END IF;
   IF EXISTS (SELECT FROM public.mp_shipping_audit WHERE box_id=b.id AND action=act
     AND detail->>'queue_id'=attempt.queue_id::text) THEN RETURN jsonb_build_object('ok',true,'duplicate',true); END IF;
  ELSIF act='recover_internal' THEN
   IF attempt.print_status<>'Printing' OR reason IS NULL OR p->>'operator_confirmed_idle' IS DISTINCT FROM 'true'
   THEN RAISE EXCEPTION 'Select a Printing job, inspect the idle printer and enter a reason'; END IF;
   UPDATE public.print_queue SET print_status='Error',error_msg=reason WHERE nocopk=attempt.queue_id;
   UPDATE public.mp_shipping_print_jobs SET result='failed' WHERE queue_id=attempt.queue_id;
  ELSIF act='reprint_internal' THEN
   IF attempt.print_status NOT IN ('Printed','Error') OR reason IS NULL OR b.handover_at IS NOT NULL
      OR f.box_version<>b.version OR b.preparation<>'ready'
   THEN RAISE EXCEPTION 'Select the current failed or printed label on a prepared box and enter a reason'; END IF;
   IF EXISTS (SELECT FROM public.mp_shipping_print_jobs WHERE artifact_id=f.id AND queue_id>attempt.queue_id)
   THEN RAISE EXCEPTION 'A newer attempt exists for this artifact. Refresh the queue'; END IF;
  END IF;
 END IF;
 IF act IN ('internal_label','reprint_internal') THEN
  INSERT INTO public.print_queue(print_id,source_kind,label_type,print_status,created_at)
  VALUES('SHIP-'||gen_random_uuid()::text,'shipping','Shipping_4x6','Queued',now()) RETURNING nocopk INTO qid;
  INSERT INTO public.mp_shipping_print_jobs(queue_id,box_id,artifact_id) VALUES(qid,b.id,f.id);
 END IF;
 INSERT INTO public.mp_shipping_audit(box_id,action,operator,detail)
 VALUES(b.id,act,p->>'operator',jsonb_build_object('artifact_id',f.id,'kind',f.kind,
    'queue_id',coalesce(qid,(p->>'queue_id')::bigint),'reason',reason));
 RETURN jsonb_build_object('ok',true,'id',b.id,'queue_id',qid);
END $$;

REVOKE ALL ON TABLE public.mp_shipping_internal_labels FROM PUBLIC;
REVOKE ALL ON FUNCTION public.mp_shipping_unit_display(public.mp_commerce_inventory_assignments),
 public.mp_shipping_internal_pdf(public.mp_shipping_boxes,text),public.mp_shipping_validate_package(text,jsonb),
 public.mp_shipping_internal_action(uuid,jsonb) FROM PUBLIC;
CREATE TABLE public.mp_shipping_carrier_config (
 singleton boolean PRIMARY KEY DEFAULT true CHECK (singleton),
 enabled boolean NOT NULL DEFAULT false
);
REVOKE ALL ON TABLE public.mp_shipping_carrier_config FROM PUBLIC;

CREATE FUNCTION public.mp_shipping_carrier_enabled() RETURNS boolean
LANGUAGE sql STABLE SET search_path=pg_catalog,pg_temp AS $$
 SELECT EXISTS (SELECT FROM public.mp_shipping_carrier_config WHERE enabled)
 AND EXISTS (SELECT FROM pg_roles r WHERE r.rolname='mp_shipping_worker'
   AND (r.rolcanlogin OR EXISTS (SELECT FROM pg_auth_members WHERE roleid=r.oid)));
$$;
REVOKE ALL ON FUNCTION public.mp_shipping_carrier_enabled() FROM PUBLIC;

CREATE OR REPLACE FUNCTION public.mp_shipping_list(p jsonb) RETURNS jsonb LANGUAGE sql STABLE SECURITY DEFINER
SET search_path=pg_catalog,pg_temp AS $$
 SELECT jsonb_build_object('carrier_enabled',public.mp_shipping_carrier_enabled(),'assignments',(SELECT coalesce(jsonb_agg(to_jsonb(a)||public.mp_shipping_unit_display(a)||jsonb_build_object('box_id',u.box_id)),'[]')
  FROM public.mp_commerce_inventory_assignments a LEFT JOIN public.mp_shipping_box_units u
   ON (a.provider,a.site_key,a.reference)=(u.provider,u.site_key,u.assignment_reference)
  WHERE a.site_key=p->>'site_key' AND a.external_order_id=p->>'external_order_id' AND a.handoff_at IS NULL),
 'boxes',coalesce(jsonb_agg(to_jsonb(b)-'label_pdf'-'label_sha256' ||
  jsonb_build_object('units',(SELECT coalesce(jsonb_agg(public.mp_shipping_unit_display(a)||jsonb_build_object('product_code',a.product_code)),'[]') FROM public.mp_shipping_box_units u JOIN public.mp_commerce_inventory_assignments a ON (a.provider,a.site_key,a.reference)=(u.provider,u.site_key,u.assignment_reference) WHERE u.box_id=b.id),
  'internal_print', (SELECT jsonb_build_object('kind',f.kind,'status',q.print_status)
     FROM public.mp_shipping_internal_labels f JOIN public.mp_shipping_print_jobs j ON j.artifact_id=f.id
     JOIN public.print_queue q ON q.nocopk=j.queue_id WHERE f.box_id=b.id ORDER BY j.queue_id DESC LIMIT 1),
  'costs',(SELECT coalesce(jsonb_agg(to_jsonb(c)),'[]') FROM public.mp_shipping_cost_events c WHERE c.box_id=b.id),
  'audit',(SELECT coalesce(jsonb_agg(to_jsonb(a) ORDER BY a.id),'[]') FROM public.mp_shipping_audit a WHERE a.box_id=b.id),
  'sync',(SELECT coalesce(jsonb_agg(to_jsonb(d)),'[]') FROM public.mp_shipping_box_units u JOIN public.mp_commerce_shipment_delivery d
   ON (u.provider,u.site_key,u.assignment_reference)=(d.provider,d.site_key,d.movement_reference) WHERE u.box_id=b.id)) ORDER BY b.created_at DESC),'[]'))
 FROM public.mp_shipping_boxes b WHERE b.site_key=p->>'site_key'
 AND (coalesce(p->>'external_order_id','')='' OR b.external_order_id=p->>'external_order_id');
$$;

CREATE OR REPLACE FUNCTION public.mp_shipping_action(p jsonb) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER
SET search_path=pg_catalog,pg_temp AS $$
DECLARE b public.mp_shipping_boxes%ROWTYPE; a public.mp_commerce_inventory_assignments%ROWTYPE;
 o public.mp_commerce_orders%ROWTYPE; act text:=p->>'action'; who text:=btrim(p->>'operator');
 ref text; target_method text; artifact uuid; unit jsonb; qid bigint; detail jsonb:=p->'details';
BEGIN
 PERFORM pg_advisory_xact_lock(520052);
 IF coalesce(who,'')='' THEN RAISE EXCEPTION 'Authenticated operator required'; END IF;
 IF act IN ('quote','approve') AND NOT public.mp_shipping_carrier_enabled() AND NOT (SELECT rolsuper FROM pg_roles WHERE rolname=session_user) THEN
  RAISE EXCEPTION 'USPS carrier integration is disabled';
 END IF;
 IF act='create' THEN
  SELECT * INTO STRICT o FROM public.mp_commerce_orders WHERE provider=p->>'provider' AND site_key=p->>'site_key'
   AND external_order_id=p->>'external_order_id' FOR UPDATE;
  IF NOT o.reservation_confirmed OR o.status NOT IN ('processing','completed') OR jsonb_array_length(o.snapshot->'refunds')<>0 THEN
   RAISE EXCEPTION 'Confirmed active unrefunded order required'; END IF;
  IF coalesce(p->>'reference','') !~ '^[A-Za-z0-9_.:-]{1,120}$' OR coalesce(p->>'method','') NOT IN ('shipping','pickup','local_delivery') THEN
   RAISE EXCEPTION 'Stable box reference and method required'; END IF;
  SELECT * INTO b FROM public.mp_shipping_boxes WHERE provider=o.provider AND site_key=o.site_key AND reference=p->>'reference';
  IF FOUND THEN
   IF b.external_order_id<>o.external_order_id OR b.method<>p->>'method' THEN RAISE EXCEPTION 'Box identity conflict'; END IF;
   IF p ? 'references' AND EXISTS (
     SELECT FROM jsonb_array_elements_text(p->'references') AS requested(reference)
     WHERE NOT EXISTS (SELECT FROM public.mp_shipping_box_units u
       WHERE u.box_id=b.id AND u.assignment_reference=requested.reference)
   ) THEN RAISE EXCEPTION 'Box reference already exists with different units'; END IF;
   RETURN jsonb_build_object('ok',true,'id',b.id,'duplicate',true);
  END IF;
  INSERT INTO public.mp_shipping_boxes(provider,site_key,external_order_id,reference,method,created_by)
   VALUES(o.provider,o.site_key,o.external_order_id,p->>'reference',p->>'method',who) RETURNING * INTO b;
 ELSE
  IF act='attempts' AND p ? 'queue_id' THEN
   SELECT bx.* INTO STRICT b FROM public.mp_shipping_print_jobs j
   JOIN public.mp_shipping_boxes bx ON bx.id=j.box_id
   WHERE j.queue_id=(p->>'queue_id')::bigint FOR UPDATE OF bx;
  ELSE
   SELECT * INTO STRICT b FROM public.mp_shipping_boxes WHERE id=(p->>'id')::uuid AND site_key=p->>'site_key' FOR UPDATE;
  END IF;
  IF act NOT IN ('note','delivered','confirm_print','reprint','attempts','recover_internal','confirm_internal','reprint_internal') THEN
   SELECT * INTO STRICT o FROM public.mp_commerce_orders WHERE (provider,site_key,external_order_id)=(b.provider,b.site_key,b.external_order_id) FOR UPDATE;
   IF o.status NOT IN ('processing','completed') OR NOT o.reservation_confirmed OR jsonb_array_length(o.snapshot->'refunds')<>0 THEN
    RAISE EXCEPTION 'Order now needs review'; END IF;
  END IF;
 END IF;
 IF act IN ('reprint','recover_print','confirm_print') AND p ? 'queue_id'
 AND (p->>'queue_id')::bigint IS DISTINCT FROM (
   SELECT max(j.queue_id) FROM public.mp_shipping_print_jobs j WHERE j.box_id=b.id AND j.artifact_id IS NULL
 ) THEN RAISE EXCEPTION 'Select the latest carrier attempt'; END IF;
 IF act IN ('change_method','add_units','units','prepare','reopen','release_box','handover')
 AND EXISTS (SELECT FROM public.mp_shipping_print_jobs j JOIN public.print_queue q ON q.nocopk=j.queue_id
   WHERE j.box_id=b.id AND j.artifact_id IS NOT NULL AND q.print_status IN ('Queued','Printing')) THEN
  RAISE EXCEPTION 'Resolve the queued or in-progress internal print in Print Queue first';
 END IF;
 IF act IN ('create','add_units','change_method') AND (act<>'create' OR p ? 'references') THEN
  IF b.preparation<>'draft' OR b.postage<>'none' OR b.handover_at IS NOT NULL THEN
   RAISE EXCEPTION 'Open an unpurchased draft box before changing its contents or method';
  END IF;
  IF act='change_method' THEN
   target_method:=p->>'method';
   IF coalesce(target_method,'') NOT IN ('shipping','pickup','local_delivery')
     OR nullif(btrim(p->>'reason'),'') IS NULL THEN
    RAISE EXCEPTION 'Choose a fulfillment method and enter a reason';
   END IF;
   UPDATE public.mp_commerce_inventory_assignments a0 SET delivery_method=target_method
   FROM public.mp_shipping_box_units u WHERE u.box_id=b.id
     AND (a0.provider,a0.site_key,a0.reference)=(u.provider,u.site_key,u.assignment_reference);
   UPDATE public.mp_shipping_boxes SET method=target_method,version=version+1,
     quote=NULL,quote_requested=false WHERE id=b.id;
   p:=p||jsonb_build_object('previous_method',b.method);
  ELSE
   IF jsonb_typeof(p->'references') IS DISTINCT FROM 'array'
     OR jsonb_array_length(p->'references')=0 THEN RAISE EXCEPTION 'Select assigned units'; END IF;
   FOR ref IN SELECT DISTINCT jsonb_array_elements_text(p->'references') LOOP
    SELECT * INTO STRICT a FROM public.mp_commerce_inventory_assignments
    WHERE provider=b.provider AND site_key=b.site_key AND reference=ref FOR UPDATE;
    IF a.external_order_id<>b.external_order_id OR a.handoff_at IS NOT NULL THEN
     RAISE EXCEPTION 'Select pending units from this order';
    END IF;
    IF EXISTS (SELECT FROM public.mp_shipping_box_units WHERE provider=b.provider
       AND site_key=b.site_key AND assignment_reference=ref AND box_id<>b.id) THEN
     RAISE EXCEPTION 'A selected unit already belongs to another box';
    END IF;
    IF a.delivery_method<>b.method THEN
     INSERT INTO public.mp_shipping_audit(box_id,action,operator,detail)
     VALUES(b.id,'change_unit_method',who,jsonb_build_object('unit',a.product_code,
       'previous_method',a.delivery_method,'method',b.method));
     UPDATE public.mp_commerce_inventory_assignments SET delivery_method=b.method
     WHERE (provider,site_key,reference)=(a.provider,a.site_key,a.reference);
    END IF;
    INSERT INTO public.mp_shipping_box_units VALUES(b.id,b.provider,b.site_key,ref)
    ON CONFLICT DO NOTHING;
   END LOOP;
   UPDATE public.mp_shipping_boxes SET version=version+1 WHERE id=b.id;
  END IF;
 ELSIF act IN ('internal_label','reprint_internal','recover_internal','confirm_internal','attempts') THEN
  RETURN public.mp_shipping_internal_action(b.id,p);
 ELSIF act='release_box' THEN
  IF b.handover_at IS NOT NULL OR b.postage NOT IN ('none','cancelled','refunded') OR coalesce(btrim(p->>'reason'),'')='' THEN
   RAISE EXCEPTION 'Unused box, confirmed cancellation/refund and replacement/repack reason required'; END IF;
  DELETE FROM public.mp_shipping_box_units WHERE box_id=b.id;
  UPDATE public.mp_shipping_boxes SET preparation='draft',quote=NULL,quote_requested=false,version=version+1 WHERE id=b.id;
 ELSIF act='reopen' THEN
  IF b.postage<>'none' OR b.handover_at IS NOT NULL THEN RAISE EXCEPTION 'Only unpurchased boxes can reopen'; END IF;
  UPDATE public.mp_shipping_boxes SET preparation='draft',quote=NULL,version=version+1 WHERE id=b.id;
 ELSIF act='units' THEN
  IF b.preparation<>'draft' OR b.postage<>'none' THEN RAISE EXCEPTION 'Only draft boxes can change units'; END IF;
  IF jsonb_typeof(p->'references') IS DISTINCT FROM 'array' OR jsonb_array_length(p->'references')=0 THEN
   RAISE EXCEPTION 'Select assigned units'; END IF;
  DELETE FROM public.mp_shipping_box_units WHERE box_id=b.id;
  FOR ref IN SELECT jsonb_array_elements_text(p->'references') LOOP
   SELECT * INTO STRICT a FROM public.mp_commerce_inventory_assignments WHERE provider=b.provider AND site_key=b.site_key AND reference=ref FOR UPDATE;
   IF a.external_order_id<>b.external_order_id OR a.delivery_method<>b.method OR a.handoff_at IS NOT NULL THEN
    RAISE EXCEPTION 'Assignment does not belong to this order, method or pending handover'; END IF;
   INSERT INTO public.mp_shipping_box_units VALUES(b.id,b.provider,b.site_key,ref);
  END LOOP;
 ELSIF act='prepare' THEN
  IF b.postage<>'none' OR b.handover_at IS NOT NULL THEN RAISE EXCEPTION 'Postage already approved or purchased'; END IF;
  IF NOT EXISTS(SELECT 1 FROM public.mp_shipping_box_units WHERE box_id=b.id) THEN RAISE EXCEPTION 'Assign physical units to the box first'; END IF;
  IF b.method='shipping' AND NOT (detail ? 'pounds' OR detail ? 'ounces')
    AND coalesce(detail->>'weight_oz','') ~ '^[0-9]+(\.[0-9]+)?$' THEN
   detail:=detail||jsonb_build_object('pounds',trunc((detail->>'weight_oz')::numeric/16),
     'ounces',mod((detail->>'weight_oz')::numeric,16));
  END IF;
  PERFORM public.mp_shipping_validate_package(b.method, detail);
   -- Preserve checkout facts once recorded, including a zero charge.
   detail:=detail || jsonb_strip_nulls(jsonb_build_object(
     'checkout_service', b.details->'checkout_service', 'checkout_charge', b.details->'checkout_charge'));
  IF b.method='shipping' THEN
   IF coalesce(detail->>'weight_oz','') !~ '^[0-9]+(\.[0-9]+)?$' OR (detail->>'weight_oz')::numeric<=0
    OR (detail->>'weight_oz')::numeric>1120 OR coalesce(detail->>'length','') !~ '^[0-9]+(\.[0-9]+)?$'
    OR coalesce(detail->>'width','') !~ '^[0-9]+(\.[0-9]+)?$' OR coalesce(detail->>'height','') !~ '^[0-9]+(\.[0-9]+)?$'
    OR (detail->>'length')::numeric<=0 OR (detail->>'width')::numeric<=0 OR (detail->>'height')::numeric<=0
    OR coalesce(detail->>'service','') NOT IN ('USPS_GROUND_ADVANTAGE','PRIORITY_MAIL','PRIORITY_MAIL_EXPRESS','MANUAL')
    OR coalesce(detail->'to_address'->>'ZIPCode','') !~ '^[0-9]{5}$'
    OR coalesce(detail->'to_address'->>'streetAddress','')='' OR coalesce(detail->'to_address'->>'state','') !~ '^[A-Z]{2}$'
    OR coalesce(detail->'to_address'->>'city','')='' OR coalesce(detail->'to_address'->>'firstName','')=''
    OR coalesce(detail->>'checkout_charge','') !~ '^[0-9]+(\.[0-9]{1,2})?$'
    OR coalesce(detail->>'address_source','')='' THEN RAISE EXCEPTION 'Domestic address, source, checkout charge, service and measured dimensions/weight required'; END IF;
  END IF;
  UPDATE public.mp_shipping_boxes SET details=detail,service=detail->>'service',preparation='ready',version=version+1,quote=NULL,quote_requested=false WHERE id=b.id;
 ELSIF act='quote' THEN
  IF b.method<>'shipping' OR b.preparation<>'ready' OR b.postage<>'none' OR b.service NOT IN ('USPS_GROUND_ADVANTAGE','PRIORITY_MAIL','PRIORITY_MAIL_EXPRESS') THEN RAISE EXCEPTION 'Prepared shipping box without postage required'; END IF;
  UPDATE public.mp_shipping_boxes SET quote_requested=true,last_error=NULL WHERE id=b.id;
 ELSIF act='approve' THEN
  IF b.postage NOT IN ('none','approved') OR b.quote IS NULL OR (b.quote->>'expires_at')::timestamptz<now()
   OR (b.quote->>'version')::int<>b.version OR p->>'quote_id' IS DISTINCT FROM b.quote->>'id'
   OR p->>'amount' IS DISTINCT FROM b.quote->>'amount' OR p->>'service' IS DISTINCT FROM b.service
   OR p->>'reviewed_rate_difference' IS DISTINCT FROM 'true' THEN RAISE EXCEPTION 'Review fresh quote, service and actual amount before approval'; END IF;
  IF b.postage='approved' THEN RETURN jsonb_build_object('ok',true,'id',b.id,'duplicate',true); END IF;
  UPDATE public.mp_shipping_boxes SET postage='approved',approved_by=who,approved_at=now(),carrier='USPS' WHERE id=b.id;
 ELSIF act='manual' THEN
  IF b.postage='manual' AND (b.carrier,b.tracking,b.postage_amount)=(p->>'carrier',p->>'tracking',(p->>'amount')::numeric) THEN
   RETURN jsonb_build_object('ok',true,'id',b.id,'duplicate',true); END IF;
  IF b.postage<>'none' OR b.preparation<>'ready' OR b.method<>'shipping' OR coalesce(btrim(p->>'carrier'),'')=''
   OR coalesce(btrim(p->>'tracking'),'')='' OR coalesce(p->>'amount','') !~ '^[0-9]+(\.[0-9]{1,2})?$'
   OR coalesce(btrim(p->>'purchase_reference'),'')='' THEN RAISE EXCEPTION 'Prepared box and manual purchase receipt required'; END IF;
  UPDATE public.mp_shipping_boxes SET postage='manual',carrier=p->>'carrier',service=coalesce(nullif(p->>'service',''),service),tracking=p->>'tracking',postage_amount=(p->>'amount')::numeric,
   carrier_reference=p->>'purchase_reference' WHERE id=b.id;
  INSERT INTO public.mp_shipping_cost_events(reference,box_id,kind,amount,carrier_reference)
   VALUES(b.purchase_id::text,b.id,'postage',(p->>'amount')::numeric,p->>'purchase_reference');
 ELSIF act IN ('print','reprint') THEN
  IF b.postage<>'purchased' OR b.label_pdf IS NULL OR b.last_error IS NOT NULL OR b.handover_at IS NOT NULL THEN RAISE EXCEPTION 'Persisted valid label required'; END IF;
  IF EXISTS(SELECT 1 FROM public.mp_shipping_print_jobs j JOIN public.print_queue q ON q.nocopk=j.queue_id
    WHERE j.box_id=b.id AND q.print_status IN ('Queued','Printing')) THEN RAISE EXCEPTION 'Print already queued or in flight; inspect before reprint'; END IF;
  IF act='reprint' AND coalesce(btrim(p->>'reason'),'')='' THEN RAISE EXCEPTION 'Operator reprint reason required'; END IF;
  IF act='print' AND b.print_state<>'unqueued' THEN RAISE EXCEPTION 'Use deliberate reprint with reason'; END IF;
  INSERT INTO public.print_queue(print_id,source_kind,label_type,print_status,created_at)
   VALUES('SHIP-'||gen_random_uuid()::text,'shipping','Shipping_4x6','Queued',now()) RETURNING nocopk INTO qid;
  INSERT INTO public.mp_shipping_print_jobs(queue_id,box_id) VALUES(qid,b.id);
  UPDATE public.mp_shipping_boxes SET print_state='queued' WHERE id=b.id;
 ELSIF act='recover_print' THEN
  IF p->>'operator_confirmed_idle' IS DISTINCT FROM 'true' OR coalesce(btrim(p->>'reason'),'')='' THEN RAISE EXCEPTION 'Check printer idle and actual output, then record recovery reason'; END IF;
  IF NOT EXISTS (SELECT FROM public.mp_shipping_print_jobs j JOIN public.print_queue q ON q.nocopk=j.queue_id WHERE j.box_id=b.id AND j.artifact_id IS NULL AND q.print_status='Printing') THEN RAISE EXCEPTION 'No interrupted carrier print for this box'; END IF;
  UPDATE public.print_queue q SET print_status='Error',error_msg=p->>'reason' FROM public.mp_shipping_print_jobs j
   WHERE j.box_id=b.id AND j.artifact_id IS NULL AND q.nocopk=j.queue_id AND q.print_status='Printing';
  UPDATE public.mp_shipping_print_jobs SET result='failed' WHERE box_id=b.id AND artifact_id IS NULL AND result IS NULL AND token IS NOT NULL;
  UPDATE public.mp_shipping_boxes SET print_state='failed' WHERE id=b.id;
 ELSIF act='accept_variance' THEN
  IF b.postage<>'purchased' OR coalesce(btrim(p->>'reason'),'')='' THEN RAISE EXCEPTION 'Purchased label and variance review reason required'; END IF;
  UPDATE public.mp_shipping_boxes SET last_error=NULL WHERE id=b.id;
 ELSIF act='confirm_print' THEN
  IF b.print_state<>'submitted' THEN RAISE EXCEPTION 'Driver submission required; resolve failures first'; END IF;
  UPDATE public.mp_shipping_boxes SET print_state='confirmed' WHERE id=b.id;
 ELSIF act='handover' THEN
  IF b.handover_at IS NOT NULL THEN RETURN jsonb_build_object('ok',true,'id',b.id,'duplicate',true); END IF;
  IF b.preparation<>'ready' OR NOT EXISTS (SELECT FROM public.mp_shipping_box_units WHERE box_id=b.id) OR (b.method='shipping' AND (b.postage NOT IN ('purchased','manual')
    OR (b.postage='purchased' AND b.print_state<>'confirmed'))) OR coalesce(btrim(p->>'reason'),'')='' THEN
   RAISE EXCEPTION 'Ready package, valid postage, confirmed print and actual handover evidence required'; END IF;
  UPDATE public.mp_shipping_boxes SET handover_at=now(),delivery_note=p->>'reason' WHERE id=b.id;
  UPDATE public.mp_commerce_inventory_assignments assn SET handoff_at=now(),carrier=b.carrier,tracking_number=b.tracking,label_reference=b.carrier_reference
   FROM public.mp_shipping_box_units u WHERE u.box_id=b.id AND (assn.provider,assn.site_key,assn.reference)=(u.provider,u.site_key,u.assignment_reference);
  UPDATE public.mp_commerce_packages k SET method=b.method,tracking=jsonb_build_object('carrier',b.carrier,'service',b.service,'tracking_number',b.tracking,'label_status',b.postage)
   FROM public.mp_shipping_box_units u WHERE u.box_id=b.id AND (k.provider,k.site_key,k.reference)=(u.provider,u.site_key,u.assignment_reference);
  INSERT INTO public.mp_commerce_shipment_delivery(provider,site_key,movement_reference,target)
   SELECT u.provider,u.site_key,u.assignment_reference,t.target FROM public.mp_shipping_box_units u CROSS JOIN (VALUES('woo'),('erp')) t(target)
   WHERE u.box_id=b.id ON CONFLICT DO NOTHING;
 ELSIF act='delivered' THEN
  IF b.handover_at IS NULL OR coalesce(btrim(p->>'reason'),'')='' THEN RAISE EXCEPTION 'Actual handover and delivery/collection evidence required'; END IF;
  UPDATE public.mp_shipping_boxes SET delivered_at=coalesce(delivered_at,now()),delivery_note=p->>'reason' WHERE id=b.id;
 ELSIF act='note' THEN
  IF coalesce(btrim(p->>'reason'),'')='' THEN RAISE EXCEPTION 'Pickup confirmation, drop-off or exception note required'; END IF;
  UPDATE public.mp_shipping_boxes SET pickup_note=p->>'reason' WHERE id=b.id;
 ELSIF act='cancel' THEN
  IF b.handover_at IS NOT NULL OR b.postage<>'purchased' OR coalesce(btrim(p->>'reason'),'')='' THEN RAISE EXCEPTION 'Unused purchased label and cancellation reason required'; END IF;
  IF EXISTS(SELECT 1 FROM public.mp_shipping_print_jobs j JOIN public.print_queue q ON q.nocopk=j.queue_id WHERE j.box_id=b.id AND q.print_status='Printing') THEN
   RAISE EXCEPTION 'Resolve in-flight print before cancellation'; END IF;
  UPDATE public.print_queue q SET print_status='Error',error_msg='Label cancellation requested' FROM public.mp_shipping_print_jobs j WHERE j.box_id=b.id AND q.nocopk=j.queue_id AND q.print_status='Queued';
  UPDATE public.mp_shipping_boxes SET postage='cancel_requested' WHERE id=b.id;
 ELSIF act NOT IN ('create','units') THEN RAISE EXCEPTION 'Unsupported shipping action';
 END IF;
 INSERT INTO public.mp_shipping_audit(box_id,action,operator,detail) VALUES(b.id,act,who,p-'pdf_base64');
 RETURN jsonb_build_object('ok',true,'id',b.id);
END $$;

CREATE OR REPLACE FUNCTION public.mp_shipping_print(p jsonb) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER
SET search_path=pg_catalog,pg_temp AS $$
DECLARE job public.mp_shipping_print_jobs%ROWTYPE; b public.mp_shipping_boxes%ROWTYPE; claim_token uuid; pdf bytea; checksum text;
BEGIN
 PERFORM pg_advisory_xact_lock(520052);
 IF coalesce(p->>'daemon','')='' THEN RAISE EXCEPTION 'Daemon identity required'; END IF;
 IF p->>'action'='claim' THEN
  SELECT j.* INTO job FROM public.mp_shipping_print_jobs j JOIN public.print_queue q ON q.nocopk=j.queue_id
   JOIN public.mp_shipping_boxes bx ON bx.id=j.box_id WHERE q.print_status='Queued' AND (j.artifact_id IS NOT NULL OR (bx.postage='purchased' AND bx.last_error IS NULL))
   ORDER BY j.queue_id FOR UPDATE OF j,q SKIP LOCKED LIMIT 1;
  IF NOT FOUND THEN RETURN '{}'::jsonb; END IF;
  claim_token:=gen_random_uuid();
  UPDATE public.mp_shipping_print_jobs SET token=claim_token,claimed_by=p->>'daemon' WHERE queue_id=job.queue_id;
  UPDATE public.print_queue SET print_status='Printing',claimed_by=p->>'daemon',claimed_at=now() WHERE nocopk=job.queue_id;
  IF job.artifact_id IS NULL THEN
   UPDATE public.mp_shipping_boxes SET print_state='claimed' WHERE id=job.box_id RETURNING * INTO b;
   pdf:=b.label_pdf;
   checksum:=b.label_sha256;
  ELSE
   SELECT label_pdf,label_sha256 INTO STRICT pdf,checksum FROM public.mp_shipping_internal_labels WHERE id=job.artifact_id;
  END IF;
  RETURN jsonb_build_object('queue_id',job.queue_id,'token',claim_token,'pdf_base64',encode(pdf,'base64'),'sha256',checksum);
 END IF;
 SELECT * INTO STRICT job FROM public.mp_shipping_print_jobs WHERE queue_id=(p->>'queue_id')::bigint AND token=(p->>'token')::uuid AND claimed_by=p->>'daemon' FOR UPDATE;
 IF job.result IS NOT NULL THEN RETURN jsonb_build_object('ok',true,'duplicate',true); END IF;
 IF p->>'action' IS DISTINCT FROM 'result' OR coalesce(p->>'result','') NOT IN ('submitted','failed') THEN RAISE EXCEPTION 'Print result required'; END IF;
 UPDATE public.mp_shipping_print_jobs SET result=p->>'result' WHERE queue_id=job.queue_id;
 UPDATE public.print_queue SET print_status=CASE WHEN p->>'result'='submitted' THEN 'Printed' ELSE 'Error' END,
  error_msg=p->>'error',printed_by=p->>'daemon',printed_at=now() WHERE nocopk=job.queue_id;
 IF job.artifact_id IS NULL THEN
  UPDATE public.mp_shipping_boxes SET print_state=p->>'result' WHERE id=job.box_id;
 END IF;
 INSERT INTO public.mp_shipping_audit(box_id,action,operator,detail) VALUES(job.box_id,'print',p->>'daemon',p-'pdf_base64'-'token');
 RETURN jsonb_build_object('ok',true);
END $$;

CREATE OR REPLACE FUNCTION public.mp_shipping_guard_queue_retry() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
 IF OLD.source_kind='shipping' AND NEW.print_status='Queued' AND OLD.print_status IS DISTINCT FROM NEW.print_status THEN
  RAISE EXCEPTION 'Use the shipping attempt controls in Print Queue after inspecting physical output';
 END IF;
 RETURN NEW;
END $$;
CREATE OR REPLACE FUNCTION public.mp_print_queue_set_status(
  p_print_queue_ids bigint[],
  p_new_status text,
  p_operator text DEFAULT NULL,
  p_clear_error boolean DEFAULT false,
  p_reason text DEFAULT NULL,
  p_station text DEFAULT 'Print Queue'
)
RETURNS integer
LANGUAGE plpgsql
AS $function$
DECLARE
  v_ids bigint[];
  v_status text;
  v_operator text;
  v_station text;
  v_found_count integer;
  v_updated_count integer := 0;
  v_printing_ids text;
  v_event_id bigint;
  r record;
BEGIN
  v_ids := ARRAY(
    SELECT DISTINCT u.id
    FROM unnest(COALESCE(p_print_queue_ids, ARRAY[]::bigint[])) AS u(id)
    WHERE u.id IS NOT NULL
    ORDER BY u.id
  );

  IF COALESCE(cardinality(v_ids), 0) = 0 THEN
    RAISE EXCEPTION 'Select at least one print queue job.';
  END IF;

  IF EXISTS (SELECT FROM public.print_queue WHERE nocopk=ANY(v_ids) AND source_kind='shipping') THEN
    RAISE EXCEPTION 'Use shipping attempt controls for shipping jobs';
  END IF;

  CASE lower(BTRIM(COALESCE(p_new_status, '')))
    WHEN 'queued' THEN v_status := 'Queued';
    WHEN 'printed' THEN v_status := 'Printed';
    WHEN 'error' THEN v_status := 'Error';
    WHEN 'printing' THEN
      RAISE EXCEPTION 'Printing is daemon-controlled and cannot be assigned manually.';
    ELSE
      RAISE EXCEPTION 'Unsupported print status: %', COALESCE(p_new_status, '<blank>');
  END CASE;

  IF v_status = 'Error'
     AND NULLIF(BTRIM(COALESCE(p_reason, '')), '') IS NULL THEN
    RAISE EXCEPTION 'A reason is required when marking a print job Error.';
  END IF;

  v_operator := COALESCE(NULLIF(BTRIM(COALESCE(p_operator, '')), ''), 'system');
  v_station := COALESCE(NULLIF(BTRIM(COALESCE(p_station, '')), ''), 'Print Queue');

  /*
   * Lock the complete selection before validating or mutating any row.
   * Ordering the locks prevents avoidable deadlocks during multi-job actions.
   */
  FOR r IN
    SELECT pq.nocopk
    FROM public.print_queue pq
    WHERE pq.nocopk = ANY(v_ids)
    ORDER BY pq.nocopk
    FOR UPDATE
  LOOP
    NULL;
  END LOOP;

  SELECT COUNT(*)
  INTO v_found_count
  FROM public.print_queue pq
  WHERE pq.nocopk = ANY(v_ids);

  IF v_found_count <> cardinality(v_ids) THEN
    RAISE EXCEPTION 'One or more selected print queue jobs no longer exist.';
  END IF;

  SELECT STRING_AGG(
    COALESCE(NULLIF(pq.print_id, ''), pq.nocopk::text),
    ', ' ORDER BY pq.nocopk
  )
  INTO v_printing_ids
  FROM public.print_queue pq
  WHERE pq.nocopk = ANY(v_ids)
    AND lower(BTRIM(COALESCE(pq.print_status, ''))) = 'printing';

  IF v_printing_ids IS NOT NULL THEN
    RAISE EXCEPTION 'Cannot change jobs currently Printing: %', v_printing_ids;
  END IF;

  IF v_status = 'Queued'
     AND EXISTS (
       SELECT 1
       FROM public.print_queue pq
       WHERE pq.nocopk = ANY(v_ids)
         AND lower(BTRIM(COALESCE(pq.print_status, ''))) NOT IN ('printed', 'error')
     ) THEN
    RAISE EXCEPTION 'Only Printed or Error jobs may be requeued.';
  END IF;

  FOR r IN
    SELECT
      pq.nocopk,
      pq.print_id,
      pq.print_status,
      v.print_target,
      pq.source_kind,
      pq.label_type,
      pq.lot_id,
      pq.product_id,
      pq.run_id,
      pq.error_msg,
      pq.claimed_by,
      pq.claimed_at,
      pq.printed_by,
      pq.printed_at,
      pq.pdf_path
    FROM public.print_queue pq
    LEFT JOIN public.vc_print_queue v
      ON v.nocopk = pq.nocopk
    WHERE pq.nocopk = ANY(v_ids)
    ORDER BY pq.nocopk
  LOOP
    v_event_id := public.mp_events_insert(
      p_lot_id => r.lot_id,
      p_product_id => r.product_id,
      p_type => 'PrintQueueStatusChanged'::text,
      p_timestamp => localtimestamp,
      p_operator => v_operator,
      p_station => v_station,
      p_fields_json => jsonb_build_object(
        'print_queue_nocopk', r.nocopk,
        'print_id', r.print_id,
        'previous_status', r.print_status,
        'new_status', v_status,
        'print_target', r.print_target,
        'source_kind', r.source_kind,
        'label_type', r.label_type,
        'lot_id', r.lot_id,
        'product_id', r.product_id,
        'run_id', r.run_id,
        'previous_error_msg', r.error_msg,
        'previous_claimed_by', r.claimed_by,
        'previous_claimed_at', r.claimed_at,
        'previous_printed_by', r.printed_by,
        'previous_printed_at', r.printed_at,
        'previous_pdf_path', r.pdf_path,
        'clear_error', COALESCE(p_clear_error, false),
        'reason', NULLIF(BTRIM(COALESCE(p_reason, '')), '')
      )
    );

    IF v_event_id IS NULL THEN
      RAISE EXCEPTION 'Print queue audit event was not created for job %.', r.nocopk;
    END IF;

    IF r.lot_id IS NOT NULL THEN
      PERFORM public.mp_events_link_lot(v_event_id, r.lot_id);
    END IF;

    IF r.product_id IS NOT NULL THEN
      PERFORM public.mp_events_link_product(v_event_id, r.product_id);
    END IF;

    UPDATE public.print_queue
    SET
      print_status = v_status,
      claimed_by = NULL,
      claimed_at = NULL,
      printed_by = CASE
        WHEN v_status = 'Printed' THEN v_operator
        ELSE NULL
      END,
      printed_at = CASE
        WHEN v_status = 'Printed' THEN localtimestamp
        ELSE NULL
      END,
      pdf_path = CASE
        WHEN v_status = 'Printed' THEN pdf_path
        ELSE NULL
      END,
      error_msg = CASE
        WHEN v_status = 'Error' THEN BTRIM(p_reason)
        WHEN v_status = 'Printed' THEN NULL
        WHEN v_status = 'Queued' AND COALESCE(p_clear_error, false) THEN NULL
        ELSE error_msg
      END,
      nc_updated_at = localtimestamp
    WHERE nocopk = r.nocopk;

    v_updated_count := v_updated_count + 1;
  END LOOP;

  RETURN v_updated_count;
END;
$function$;
COMMIT;
