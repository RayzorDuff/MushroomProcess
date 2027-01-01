-- Return exactly one state for the installed migration.
WITH installed AS (
    SELECT (SELECT count(*) FROM pg_proc WHERE pronamespace = 'public'::regnamespace AND proname IN (
                'mp_jpeg_clean', 'mp_delivery_photo', 'mp_delivery_photo_bind', 'mp_delivery_photo_immutable', 'mp_delivery_photo_purge')) AS routines,
           num_nonnulls(to_regclass('public.mp_delivery_photos'), to_regclass('public.mp_delivery_photos_one_current')) AS relations,
           (SELECT count(*) FROM pg_trigger WHERE tgenabled = 'O'
              AND tgname IN ('mp_delivery_photo_bind', 'mp_delivery_photo_immutable')) AS triggers
)
SELECT CASE
    WHEN to_regclass('public.mp_shipping_boxes') IS NULL THEN 'unknown'
    WHEN routines = 0 AND relations = 0 AND triggers = 0 THEN 'pending'
    WHEN routines = 5 AND relations = 2 AND triggers = 2 THEN 'applied'
    ELSE 'unknown'
END
FROM installed;
