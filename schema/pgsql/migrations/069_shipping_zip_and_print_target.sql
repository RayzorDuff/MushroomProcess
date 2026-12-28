-- #127. Requires 068 and does not replace the independent 067 carrier worker.
BEGIN;
SET LOCAL lock_timeout='10s';
SELECT pg_advisory_xact_lock(520052);

DO $migration$
DECLARE
 definition text;
 statement text;
 old_zip text := $old$ IF destination->>'state' !~ '^[A-Z]{2}$' OR destination->>'ZIPCode' !~ '^[0-9]{5}$' THEN
  RAISE EXCEPTION 'Enter a two-letter state and five-digit ZIP code';
 END IF;$old$;
 new_zip text := $new$ IF destination->>'state' !~ '^[A-Z]{2}$' THEN
  RAISE EXCEPTION 'Enter a two-letter state';
 END IF;
 IF jsonb_typeof(destination->'ZIPCode') IS DISTINCT FROM 'string'
    OR destination->>'ZIPCode' !~ '^[0-9]{5}(-[0-9]{4})?$' THEN
  RAISE EXCEPTION 'Enter a five-digit ZIP code or ZIP+4 (for example, 01234-0056)';
 END IF;$new$;
 duplicate_zip text := $old$    OR coalesce(detail->'to_address'->>'ZIPCode','') !~ '^[0-9]{5}$'$old$ || chr(10);
 old_pdf text := $old$left(concat_ws(' ',address->>'city',address->>'state',address->>'ZIPCode'),78)$old$;
 route_anchor text := $old$WHEN source_kind = 'steri_sheet'::text THEN$old$;
BEGIN
 definition := pg_get_functiondef('public.mp_shipping_validate_package(text,jsonb)'::regprocedure);
 statement := replace(definition, old_zip, new_zip);
 IF statement = definition THEN RAISE EXCEPTION 'Unexpected shipping validation definition'; END IF;
 EXECUTE statement;

 -- Preparation already calls the authoritative address validator for both methods.
 definition := pg_get_functiondef('public.mp_shipping_action(jsonb)'::regprocedure);
 statement := replace(definition, duplicate_zip, '');
 IF statement = definition THEN RAISE EXCEPTION 'Unexpected shipping preparation definition'; END IF;
 EXECUTE statement;

 -- Keep the ZIP together even when the city needs its own line.
 definition := pg_get_functiondef('public.mp_shipping_internal_pdf(public.mp_shipping_boxes,text)'::regprocedure);
 statement := replace(definition, old_pdf,
   $new$left(address->>'city',39), concat_ws(' ',address->>'state',address->>'ZIPCode')$new$);
 IF statement = definition THEN RAISE EXCEPTION 'Unexpected shipping label definition'; END IF;
 EXECUTE statement;

 -- This computed projection covers historical rows without editing the queue.
 definition := pg_get_viewdef('public.vc_print_queue'::regclass, true);
 IF (length(definition) - length(replace(definition, route_anchor, ''))) <> length(route_anchor) THEN
   RAISE EXCEPTION 'Unexpected print target projection';
 END IF;
 EXECUTE 'CREATE OR REPLACE VIEW public.vc_print_queue AS ' ||
   replace(definition, route_anchor, $new$WHEN source_kind = 'shipping'::text THEN 'SHIPPING'::text
            $new$ || route_anchor);
END
$migration$;
COMMIT;
