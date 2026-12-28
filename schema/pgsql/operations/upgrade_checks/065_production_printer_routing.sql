-- State of 065_production_printer_routing: applied, pending, or unknown (partial or divergent; investigate).
SELECT CASE
  WHEN to_regclass('public.mp_print_routing_065_backup_pkey') IS NOT NULL AND
    to_regclass('public.mp_print_routing_065_backup') IS NOT NULL THEN 'applied'
  WHEN NOT (to_regclass('public.mp_print_routing_065_backup_pkey') IS NOT NULL) AND
    NOT (to_regclass('public.mp_print_routing_065_backup') IS NOT NULL) THEN 'pending'
  ELSE 'unknown' END;
