BEGIN;
DO $$
DECLARE original text; current_definition text;
BEGIN
  SELECT definition INTO STRICT original FROM public.mp_print_routing_065_backup;
  current_definition := pg_get_viewdef('public.vc_print_queue'::regclass, true);
  -- Migration 069 adds an independent shipping branch to the existing CASE.
  current_definition := replace(current_definition,
    $route$WHEN source_kind = 'shipping'::text THEN 'SHIPPING'::text$route$ || chr(10) || repeat(' ',12), '');
  IF current_definition <> replace(original, '''TRAYS''::text', '''ZEBRA''::text') THEN
    RAISE EXCEPTION 'Production route changed unrelated view expressions';
  END IF;
  IF position('''TRAYS''::text' IN current_definition)>0 THEN
    RAISE EXCEPTION 'Tray route still enabled';
  END IF;
  PERFORM * FROM public.vc_print_queue WHERE false;
END $$;
ROLLBACK;
