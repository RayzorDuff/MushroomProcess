-- Return exactly one state for the installed migration.
WITH installed AS (
    SELECT (SELECT count(*) FROM pg_proc WHERE pronamespace = 'public'::regnamespace AND proname IN (
                'mp_packing_slips_immutable', 'mp_packing_slip_installation', 'mp_packing_slip_render', 'mp_packing_slip_payment',
                'mp_packing_slip_save', 'mp_packing_slip_open', 'mp_packing_slip_printing', 'mp_packing_slip_order_ready',
                'mp_packing_slip_worker', 'mp_packing_slip_print', 'mp_packing_slip', 'mp_packing_slip_configure',
                'mp_pdf_width', 'mp_pdf_text', 'mp_pdf_wrap', 'mp_pdf_letter')) AS routines,
           num_nonnulls(to_regclass('public.mp_packing_slip_settings'), to_regclass('public.mp_packing_slip_requests'),
                        to_regclass('public.mp_packing_slips'), to_regclass('public.mp_packing_slip_jobs')) AS tables,
           (SELECT count(*) FROM pg_trigger WHERE tgenabled = 'O'
              AND tgname IN ('mp_packing_slips_immutable', 'mp_packing_slip_order_ready')) AS triggers
)
SELECT CASE
    WHEN to_regclass('public.mp_commerce_cash_deferrals') IS NULL OR to_regclass('public.mp_shipping_box_units') IS NULL THEN 'unknown'
    WHEN routines = 0 AND tables = 0 AND triggers = 0 THEN 'pending'
    WHEN routines = 16 AND tables = 4 AND triggers = 2 THEN 'applied'
    ELSE 'unknown'
END
FROM installed;
