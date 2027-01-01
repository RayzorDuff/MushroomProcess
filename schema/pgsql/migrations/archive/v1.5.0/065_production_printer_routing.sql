-- #127: preserve the installed view and label fields; change only tray routing.
BEGIN;
CREATE TABLE IF NOT EXISTS public.mp_print_routing_065_backup (
  singleton boolean PRIMARY KEY DEFAULT true CHECK (singleton),
  definition text NOT NULL
);
REVOKE ALL ON public.mp_print_routing_065_backup FROM PUBLIC;
DO $$
DECLARE original text; updated text;
BEGIN
  original := pg_get_viewdef('public.vc_print_queue'::regclass, true);
  IF NOT EXISTS (SELECT 1 FROM public.mp_print_routing_065_backup) THEN
    IF (length(original)-length(replace(original, '''TRAYS''::text', ''))) / length('''TRAYS''::text') <> 1 THEN
      RAISE EXCEPTION 'Unexpected tray routing definition; inspect vc_print_queue before migrating';
    END IF;
    INSERT INTO public.mp_print_routing_065_backup VALUES (true, original);
    updated := replace(original, '''TRAYS''::text', '''ZEBRA''::text');
    EXECUTE 'CREATE OR REPLACE VIEW public.vc_print_queue AS ' || updated;
  ELSIF position('''TRAYS''::text' IN original) > 0 THEN
    RAISE EXCEPTION 'Routing changed after migration; refusing to overwrite';
  END IF;
END $$;
COMMIT;
