\set ON_ERROR_STOP on
BEGIN;
DO $$
DECLARE
  postal jsonb;
  details jsonb := '{"to_address":{"firstName":"Test","lastName":"Recipient","streetAddress":"100 Example St","city":"Example","state":"MA"}}';
  legacy_id bigint;
BEGIN
  FOREACH postal IN ARRAY ARRAY['"80000"'::jsonb,'"01234"'::jsonb,'"01234-0056"'::jsonb] LOOP
    PERFORM public.mp_shipping_validate_package('local_delivery',
      jsonb_set(details, '{to_address,ZIPCode}', postal));
  END LOOP;
  FOREACH postal IN ARRAY ARRAY['"0123"'::jsonb,'"01234-005"'::jsonb,'"012340056"'::jsonb,
                                '"01234 0056"'::jsonb,'12345'::jsonb] LOOP
    BEGIN
      PERFORM public.mp_shipping_validate_package('local_delivery',
        jsonb_set(details, '{to_address,ZIPCode}', postal));
      RAISE data_exception USING MESSAGE='Malformed ZIP accepted';
    EXCEPTION WHEN raise_exception THEN
      IF SQLERRM NOT LIKE '%five-digit ZIP code or ZIP+4%' THEN RAISE; END IF;
    END;
  END LOOP;

  -- Legacy rows do not need an associated shipping attempt to project their target.
  INSERT INTO public.print_queue(print_id,source_kind,label_type,print_status,claimed_by)
    VALUES ('069-legacy-shipping','shipping','Shipping_4x6','Printed','shipping')
    RETURNING nocopk INTO legacy_id;
  IF NOT EXISTS (SELECT FROM public.vc_print_queue WHERE nocopk=legacy_id
       AND print_target='SHIPPING' AND print_status='Printed' AND claimed_by='shipping') THEN
    RAISE EXCEPTION 'Legacy shipping target or history did not project correctly';
  END IF;
  INSERT INTO public.print_queue(print_id,source_kind,label_type,print_status)
  VALUES ('069-production','product','Production','Queued'),('069-steri','steri_sheet','Steri_Sheet','Queued');
  IF (SELECT count(*) FROM public.vc_print_queue WHERE print_id IN ('069-production','069-steri')
      AND print_target='ZEBRA')<>2 THEN
    RAISE EXCEPTION 'Existing production queue projection changed';
  END IF;
END $$;
ROLLBACK;
