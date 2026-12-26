\set ON_ERROR_STOP on
DO $$
DECLARE
  b uuid;
  base jsonb := '{"provider":"woocommerce","site_key":"danks.store","external_order_id":"320001","operator":"seed@example.com"}';
  n integer;
  v_status text;
  v_began timestamp without time zone;
  v_batch_count integer;
  v_batch_lot_count integer;
  v_unauth_blocked boolean := false;
BEGIN
  -- 1. Cash order assertions (#320 / 109)
  IF public.mp_commerce_receive_cash(base || '{"amount":"20.00","currency":"USD","cash_received":true}')->>'status' <> 'duplicate' THEN
    RAISE EXCEPTION 'Second receipt was not recognized';
  END IF;
  SELECT count(*) INTO n FROM public.mp_commerce_cash_receipts WHERE external_order_id = '320001';
  IF n <> 1 THEN RAISE EXCEPTION 'Receipts: %', n; END IF;
  SELECT id INTO b FROM public.mp_shipping_boxes WHERE external_order_id = '320001';
  PERFORM public.mp_shipping_action(base || jsonb_build_object('action','confirm_customer_collection','id',b,'reason','Collected'));

  -- 2. Lifecycle reconciliation & harvest correction assertions (#208 / 110)
  FOR v_status, v_began IN
    SELECT status, beganfruiting_at FROM public.lots WHERE lot_id IN ('LOT-REH-REC1', 'LOT-REH-HARV1', 'LOT-REH-HARVQR')
  LOOP
    IF v_status <> 'Fruiting' OR v_began IS NOT NULL THEN
      RAISE EXCEPTION 'Corrected lot must have status=Fruiting and beganfruiting_at=NULL (got %, %)', v_status, v_began;
    END IF;
  END LOOP;

  SELECT status INTO v_status FROM public.lots WHERE lot_id = 'LOT-REH-REC2';
  IF v_status <> 'Colonizing' THEN
    RAISE EXCEPTION 'Declined lot LOT-REH-REC2 must remain Colonizing (got %)', v_status;
  END IF;

  SELECT count(*) INTO n FROM public.mp_lot_lifecycle_state_corrections
  WHERE lot_id IN ('LOT-REH-REC1', 'LOT-REH-HARV1', 'LOT-REH-HARVQR')
    AND actual_transition_time_known = false
    AND actual_transition_at IS NULL;
  IF n <> 3 THEN
    RAISE EXCEPTION 'Expected 3 audited unknown-time lifecycle corrections, got %', n;
  END IF;

  IF EXISTS (
    SELECT 1 FROM public.events e JOIN public.lots l ON l.nocopk = e.lot_id
    WHERE l.lot_id IN ('LOT-REH-REC1', 'LOT-REH-HARV1', 'LOT-REH-HARVQR')
      AND lower(e.type) IN ('fruitingstart', 'fullycolonized')
  ) THEN
    RAISE EXCEPTION 'Lifecycle correction fabricated FruitingStart or FullyColonized event';
  END IF;

  -- Lifecycle correction alone must NOT create harvest events, products, print jobs, or payment records
  IF EXISTS (
    SELECT 1 FROM public.events e JOIN public.lots l ON l.nocopk = e.lot_id
    WHERE l.lot_id IN ('LOT-REH-REC1', 'LOT-REH-HARVQR') AND lower(e.type) = 'harvest'
  ) THEN
    RAISE EXCEPTION 'Lifecycle correction alone created a Harvest event';
  END IF;
  IF EXISTS (
    SELECT 1 FROM public._m2m_products_lots_origin_lots m JOIN public.lots l ON l.nocopk = m.lots_id
    WHERE l.lot_id IN ('LOT-REH-REC1', 'LOT-REH-HARVQR')
  ) THEN
    RAISE EXCEPTION 'Lifecycle correction alone created a Product';
  END IF;

  -- 3. Multi-lot harvest provenance assertions (#102 / 107)
  SELECT count(*) INTO v_batch_count FROM public.mp_harvest_batches;
  SELECT count(*) INTO v_batch_lot_count FROM public.mp_harvest_batch_lots;
  IF v_batch_count <> 1 OR v_batch_lot_count <> 2 THEN
    RAISE EXCEPTION 'Expected 1 multi-lot harvest batch with 2 lots, got batches=%, batch_lots=%', v_batch_count, v_batch_lot_count;
  END IF;

  -- 4. Application Settings write & audit history assertions (#91 / 108)
  IF public.mp_setting_get_integer('forecasting.history_window_days', -1) <> 120 THEN
    RAISE EXCEPTION 'Expected forecasting.history_window_days = 120 after Settings UI save';
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM public.application_setting_history
    WHERE setting_key = 'forecasting.history_window_days'
      AND action = 'set'
      AND changed_by = 'ro320-admin@example.com'
      AND change_reason = 'Rehearsal settings edit'
  ) THEN
    RAISE EXCEPTION 'Missing Settings UI audit history entry';
  END IF;
END $$;

-- 5. Verify unauthorized operator refusal under the non-owner Appsmith role
SET LOCAL ROLE ro320_app;
DO $$
DECLARE v_refused boolean := false;
BEGIN
  BEGIN
    PERFORM public.mp_settings_admin_action(jsonb_build_object(
      'action', 'set',
      'setting_key', 'forecasting.history_window_days',
      'value_json', '60'::jsonb,
      'operator', 'ro320-op@example.com',
      'reason', 'Unauthorized attempt'
    ));
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM ILIKE '%not authorized%' THEN v_refused := true; END IF;
  END;
  IF NOT v_refused THEN
    RAISE EXCEPTION 'Unauthorized operator write to application_settings was not refused';
  END IF;
END $$;
RESET ROLE;

\echo repeated receipt changed nothing; collection accepted; 107/108/109/110 combined DB invariants verified
