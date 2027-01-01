-- Preserve the production-reviewed legacy one-ounce dried mushroom overfill rule.
-- Forward-only; accepts the exact already-installed hotfix.
BEGIN;
SET LOCAL lock_timeout='10s';
SELECT pg_advisory_xact_lock(520052);
DO $$
DECLARE
 original_definition text;
 old_predicate text := 'abs(p.net_weight_g-s.size_value*28.349523125)<=0.5';
 new_predicate text := '(CASE
            WHEN s.pool_key::jsonb->>0 = ''MUSH-DRIED''
                 AND s.size_kind = ''oz''
                 AND s.size_value = 1
            THEN p.net_weight_g BETWEEN
                 s.size_value*28.349523125-0.5
                 AND s.size_value*28.349523125+2.0
            ELSE abs(p.net_weight_g-s.size_value*28.349523125)<=0.5
          END)';
BEGIN
 SELECT pg_get_functiondef('public.mp_inventory_units()'::regprocedure) INTO STRICT original_definition;
 IF strpos(original_definition,new_predicate)>0 THEN
   RAISE NOTICE 'Weight policy already installed';
   RETURN;
 END IF;
 IF (length(original_definition)-length(replace(original_definition,old_predicate,'')))/length(old_predicate)<>1 THEN
   RAISE EXCEPTION 'Expected exactly one legacy predicate; review installed source';
 END IF;
 EXECUTE replace(original_definition,old_predicate,new_predicate);
END $$;
COMMIT;
