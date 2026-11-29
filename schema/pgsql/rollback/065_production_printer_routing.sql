BEGIN;
DO $$
DECLARE original text; expected text;
BEGIN
  SELECT definition INTO STRICT original FROM public.mp_print_routing_065_backup WHERE singleton;
  expected := replace(original, '''TRAYS''::text', '''ZEBRA''::text');
  IF pg_get_viewdef('public.vc_print_queue'::regclass, true) <> expected THEN
    RAISE EXCEPTION 'View changed after migration; refusing rollback over later changes';
  END IF;
  EXECUTE 'CREATE OR REPLACE VIEW public.vc_print_queue AS ' || original;
END $$;
DROP TABLE public.mp_print_routing_065_backup;
COMMIT;
