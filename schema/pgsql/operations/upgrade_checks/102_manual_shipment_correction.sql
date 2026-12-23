-- Return exactly one state for the installed migration.
WITH installed AS (
    SELECT to_regprocedure('public.mp_shipping_correct_manual(jsonb)') IS NOT NULL AS correct,
           to_regprocedure('public.mp_shipping_manual_carrier_issue(text,text)') IS NOT NULL AS issue,
           EXISTS (SELECT 1 FROM pg_trigger WHERE tgrelid = to_regclass('public.mp_shipping_boxes')
                   AND tgname = 'mp_shipping_guard_manual_carrier' AND tgenabled <> 'D') AS guarded
)
SELECT CASE
    WHEN to_regprocedure('public.mp_shipping_action(jsonb)') IS NULL THEN 'unknown'
    WHEN correct AND issue AND guarded THEN 'applied'
    WHEN NOT correct AND NOT issue AND NOT guarded THEN 'pending'
    ELSE 'unknown'
END
FROM installed;
