\set ON_ERROR_STOP on
DO $$
DECLARE b uuid; base jsonb := '{"provider":"woocommerce","site_key":"danks.store","external_order_id":"320001","operator":"seed@example.com"}'; n integer;
BEGIN
 IF public.mp_commerce_receive_cash(base || '{"amount":"20.00","currency":"USD","cash_received":true}')->>'status' <> 'duplicate' THEN RAISE EXCEPTION 'Second receipt was not recognized'; END IF;
 SELECT count(*) INTO n FROM public.mp_commerce_cash_receipts WHERE external_order_id = '320001'; IF n <> 1 THEN RAISE EXCEPTION 'Receipts: %', n; END IF;
 SELECT id INTO b FROM public.mp_shipping_boxes WHERE external_order_id = '320001';
 PERFORM public.mp_shipping_action(base || jsonb_build_object('action','confirm_customer_collection','id',b,'reason','Collected'));
END $$;
\echo repeated receipt changed nothing; collection accepted after the receipt
