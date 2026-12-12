-- A retry after the confirmation committed returns the existing receipt.
BEGIN;
SET LOCAL lock_timeout = '10s';
SELECT pg_advisory_xact_lock(520052);
DO $$
DECLARE
 definition text := pg_get_functiondef('public.mp_shipping_action(jsonb)'::regprocedure);
 anchor constant text := $old$ ELSIF act='confirm_print' THEN
  IF b.print_state<>'submitted' THEN$old$;
 replacement constant text := $new$ ELSIF act='confirm_print' THEN
  IF b.print_state='confirmed' THEN
   RETURN jsonb_build_object('ok',true,'id',b.id,'duplicate',true);
  END IF;
  IF b.print_state<>'submitted' THEN$new$;
BEGIN
 IF strpos(definition,replacement)>0 THEN RETURN; END IF;
 IF length(definition)-length(replace(definition,anchor,''))<>length(anchor) THEN
  RAISE EXCEPTION 'Unexpected shipping confirmation definition';
 END IF;
 -- Keep the existing box lock and latest-attempt check ahead of the retry.
 EXECUTE replace(definition,anchor,replacement);
END $$;
COMMIT;
