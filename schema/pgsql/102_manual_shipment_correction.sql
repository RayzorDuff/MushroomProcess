-- Manual postage: accept only carriers and tracking numbers that customer notifications can
-- use, and correct a mistaken entry with an audit record instead of a database edit.
-- mp_shipping_action, saved carrier purchases and cost events are unchanged. An amount of 0
-- was already valid for manual postage.
BEGIN;
SET LOCAL lock_timeout = '10s';
SELECT pg_advisory_xact_lock(520052);

DO $$ BEGIN
 IF to_regprocedure('public.mp_shipping_action(jsonb)') IS NULL
    OR to_regprocedure('public.mp_shipping_tracking_url(text,text)') IS NULL
    OR to_regprocedure('public.mp_shipping_box_milestone(public.mp_shipping_boxes)') IS NULL THEN
  RAISE EXCEPTION 'Install 091_method_specific_fulfillment_milestones.sql before 102';
 END IF;
END $$;

-- NULL when usable. The formats match RootedOps shipment_notifications.TRACKING_PATTERNS
-- and rootedops_mp_tracking_url in the WooCommerce plugin.
CREATE OR REPLACE FUNCTION public.mp_shipping_manual_carrier_issue(p_carrier text, p_tracking text) RETURNS text
LANGUAGE sql IMMUTABLE SET search_path = pg_catalog, pg_temp AS $$
 SELECT CASE
  WHEN coalesce(p_carrier, '') NOT IN ('USPS', 'UPS', 'FEDEX')
   THEN 'Choose USPS, UPS or FedEx. Customer notifications do not support other carriers'
  WHEN p_carrier = 'USPS' AND coalesce(p_tracking, '') !~ '^[A-Z0-9]{10,34}$'
   THEN 'USPS tracking must be 10 to 34 letters or digits'
  WHEN p_carrier = 'UPS' AND coalesce(p_tracking, '') !~ '^1Z[A-Z0-9]{16}$'
   THEN 'UPS tracking must be 1Z followed by 16 letters or digits'
  WHEN p_carrier = 'FEDEX' AND coalesce(p_tracking, '') !~ '^[0-9]{12,22}$'
   THEN 'FedEx tracking must be 12 to 22 digits'
 END;
$$;
REVOKE ALL ON FUNCTION public.mp_shipping_manual_carrier_issue(text, text) FROM PUBLIC;

-- Applies to every writer. Rows saved earlier stay as they are until someone changes them.
CREATE OR REPLACE FUNCTION public.mp_shipping_guard_manual_carrier() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE issue text;
BEGIN
 NEW.carrier := upper(btrim(NEW.carrier));
 NEW.tracking := upper(regexp_replace(NEW.tracking, '\s', '', 'g'));
 issue := public.mp_shipping_manual_carrier_issue(NEW.carrier, NEW.tracking);
 IF issue IS NOT NULL THEN RAISE EXCEPTION '%', issue; END IF;
 RETURN NEW;
END $$;
DROP TRIGGER IF EXISTS mp_shipping_guard_manual_carrier ON public.mp_shipping_boxes;
CREATE TRIGGER mp_shipping_guard_manual_carrier BEFORE UPDATE ON public.mp_shipping_boxes
FOR EACH ROW WHEN (NEW.postage = 'manual' AND (OLD.postage, OLD.carrier, OLD.tracking)
                   IS DISTINCT FROM (NEW.postage, NEW.carrier, NEW.tracking))
EXECUTE FUNCTION public.mp_shipping_guard_manual_carrier();

CREATE OR REPLACE FUNCTION public.mp_shipping_correct_manual(p jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
 who text := nullif(btrim(p->>'operator'), '');
 why text := nullif(btrim(p->>'reason'), '');
 new_carrier text := upper(btrim(coalesce(p->>'carrier', '')));
 new_tracking text := upper(regexp_replace(coalesce(p->>'tracking', ''), '\s', '', 'g'));
 new_service text;
 b public.mp_shipping_boxes%ROWTYPE;
 issue text;
 requeued bigint := 0;
BEGIN
 IF who IS NULL THEN RAISE EXCEPTION 'Authenticated operator required'; END IF;
 IF why IS NULL THEN RAISE EXCEPTION 'Enter the reason for the correction'; END IF;
 PERFORM pg_advisory_xact_lock(520052);
 SELECT * INTO STRICT b FROM public.mp_shipping_boxes
  WHERE id = (p->>'id')::uuid AND site_key = p->>'site_key' FOR UPDATE;
 IF b.method <> 'shipping' OR b.postage <> 'manual' THEN
  RAISE EXCEPTION 'Only manually recorded postage can be corrected. Purchased labels are fixed carrier evidence';
 END IF;
 new_service := coalesce(nullif(btrim(p->>'service'), ''), b.service);
 IF (b.carrier, b.tracking, b.service) IS NOT DISTINCT FROM (new_carrier, new_tracking, new_service) THEN
  RETURN jsonb_build_object('ok', true, 'id', b.id, 'duplicate', true, 'milestone', public.mp_shipping_box_milestone(b));
 END IF;
 IF NOT (p ? 'expected_carrier' AND p ? 'expected_tracking')
    OR b.carrier IS DISTINCT FROM p->>'expected_carrier' OR b.tracking IS DISTINCT FROM p->>'expected_tracking' THEN
  RAISE EXCEPTION 'Shipment changed. Reload and review the correction again';
 END IF;
 issue := public.mp_shipping_manual_carrier_issue(new_carrier, new_tracking);
 IF issue IS NOT NULL THEN RAISE EXCEPTION '%', issue; END IF;
 -- Carrier scans prove the saved number belonged to a real parcel. They cannot be moved to another number.
 IF EXISTS (SELECT 1 FROM public.mp_shipping_tracking_events e WHERE e.box_id = b.id)
    OR b.handover_source = 'usps_tracking' OR b.delivered_source = 'usps_tracking' THEN
  RAISE EXCEPTION 'The carrier has already reported scans for this tracking number. Ask an administrator to review it';
 END IF;
 IF EXISTS (SELECT 1 FROM public.mp_shipping_boxes o WHERE o.carrier = new_carrier AND o.tracking = new_tracking AND o.id <> b.id) THEN
  RAISE EXCEPTION 'Another box already uses this tracking number';
 END IF;

 UPDATE public.mp_shipping_boxes
 SET carrier = new_carrier, tracking = new_tracking, service = new_service,
     tracking_status = 'none', tracking_status_detail = NULL, tracking_last_polled_at = NULL,
     tracking_next_poll_at = NULL, tracking_poll_attempts = 0, tracking_last_error = NULL
 WHERE id = b.id;

 -- After handover the package copy exists and WooCommerce may show the old number.
 -- WooCommerce receives the same movement again with new tracking. Stock, ERPNext and
 -- the postage amount do not change.
 IF b.handover_at IS NOT NULL THEN
  UPDATE public.mp_commerce_inventory_assignments assn
  SET carrier = new_carrier, tracking_number = new_tracking
  FROM public.mp_shipping_box_units u
  WHERE u.box_id = b.id AND (assn.provider, assn.site_key, assn.reference) = (u.provider, u.site_key, u.assignment_reference);
  UPDATE public.mp_commerce_packages k
  SET tracking = coalesce(k.tracking, '{}'::jsonb) || jsonb_build_object(
    'carrier', new_carrier, 'service', new_service, 'tracking_number', new_tracking,
    'tracking_url', public.mp_shipping_tracking_url(new_carrier, new_tracking))
  FROM public.mp_shipping_box_units u
  WHERE u.box_id = b.id AND (k.provider, k.site_key, k.reference) = (u.provider, u.site_key, u.assignment_reference);
  UPDATE public.mp_commerce_shipment_delivery d SET delivered_at = NULL, last_error = NULL
  FROM public.mp_shipping_box_units u
  WHERE u.box_id = b.id AND d.target = 'woo'
    AND (d.provider, d.site_key, d.movement_reference) = (u.provider, u.site_key, u.assignment_reference);
  GET DIAGNOSTICS requeued = ROW_COUNT;
 END IF;

 INSERT INTO public.mp_shipping_audit(box_id, action, operator, detail)
 VALUES (b.id, 'correct_manual', who, jsonb_build_object(
   'reason', why, 'woo_updates_queued', requeued,
   'before', jsonb_build_object('carrier', b.carrier, 'service', b.service, 'tracking', b.tracking),
   'after', jsonb_build_object('carrier', new_carrier, 'service', new_service, 'tracking', new_tracking)));
 SELECT * INTO b FROM public.mp_shipping_boxes WHERE id = b.id;
 RETURN jsonb_build_object('ok', true, 'id', b.id, 'woo_updates_queued', requeued,
                           'milestone', public.mp_shipping_box_milestone(b));
END $$;
REVOKE ALL ON FUNCTION public.mp_shipping_correct_manual(jsonb) FROM PUBLIC;

-- The roles that can already record manual postage can correct it.
DO $$
DECLARE r record;
BEGIN
 FOR r IN SELECT DISTINCT g.rolname FROM pg_proc f, aclexplode(f.proacl) acl JOIN pg_roles g ON g.oid = acl.grantee
  WHERE f.oid = 'public.mp_shipping_action(jsonb)'::regprocedure AND acl.privilege_type = 'EXECUTE' AND acl.grantee <> f.proowner
 LOOP
  EXECUTE format('GRANT EXECUTE ON FUNCTION public.mp_shipping_correct_manual(jsonb) TO %I', r.rolname);
 END LOOP;
END $$;
COMMIT;
