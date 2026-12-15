-- #168: Make mp_shipping_carrier_policy('{"action":"status"}') genuinely read-only.
-- Move status dispatch ahead of the singleton INSERT so read-only transactions and
-- standbys succeed even when the singleton row has not yet been initialized.
BEGIN;
SET LOCAL lock_timeout='10s';
SELECT pg_advisory_xact_lock(520052);

DO $$
BEGIN
    IF to_regprocedure('public.mp_shipping_carrier_policy(jsonb)') IS NULL THEN
        RAISE EXCEPTION 'Install 085_production_shipping_policy.sql before 088_shipping_policy_readonly_and_roles.sql';
    END IF;
END $$;

CREATE OR REPLACE FUNCTION public.mp_shipping_carrier_policy(p jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
DECLARE
    cfg public.mp_shipping_carrier_config%ROWTYPE;
    cfg_found boolean;
    act text := p->>'action';
    reason text := nullif(btrim(p->>'reason'), '');
    site text := nullif(btrim(p->>'site_key'), '');
    box_limit integer;
    daily_limit integer;
    in_flight bigint;
BEGIN
    IF act IS NULL OR act NOT IN ('status', 'enable_ordinary', 'update_limits', 'pause', 'resume', 'drain') THEN
        RAISE EXCEPTION 'Choose status, enable_ordinary, update_limits, pause, resume or drain';
    END IF;
    IF act <> 'status' AND (reason IS NULL OR length(reason) > 256) THEN
        RAISE EXCEPTION 'A reviewed administrative reason is required';
    END IF;

    IF act = 'status' THEN
        SELECT * INTO cfg FROM public.mp_shipping_carrier_config WHERE singleton;
        cfg_found := FOUND;
        SELECT count(*) INTO in_flight FROM public.mp_shipping_boxes
        WHERE carrier_environment = 'production' AND postage IN ('purchasing', 'uncertain', 'refund_pending');
        RETURN jsonb_build_object(
            'initialized', cfg_found,
            'enabled', coalesce(cfg.enabled, false),
            'environment', cfg.environment,
            'policy_mode', coalesce(cfg.production_policy_mode, 'single_box'),
            'allowed_site_key', cfg.allowed_site_key,
            'paused', coalesce(cfg.paused, false),
            'pause_reason', cfg.pause_reason,
            'max_box_postage_cents', coalesce(cfg.max_box_postage_cents, 5000),
            'max_daily_postage_cents', coalesce(cfg.max_daily_postage_cents, 25000),
            'daily_spend_cents', public.mp_shipping_daily_production_spend_cents(),
            'heartbeat_at', cfg.heartbeat_at,
            'ready', public.mp_shipping_carrier_enabled(),
            'production_box_id', cfg.production_box_id,
            'in_flight_recovery_count', in_flight
        );
    END IF;

    INSERT INTO public.mp_shipping_carrier_config(singleton, enabled)
    VALUES (true, false) ON CONFLICT (singleton) DO NOTHING;

    SELECT * INTO STRICT cfg FROM public.mp_shipping_carrier_config WHERE singleton FOR UPDATE;

    IF act = 'enable_ordinary' THEN
        IF site IS DISTINCT FROM 'danks.store' THEN
            RAISE EXCEPTION 'Ordinary production shipping requires reviewed production site_key danks.store';
        END IF;
        box_limit := coalesce((p->>'max_box_postage_cents')::integer, cfg.max_box_postage_cents, 5000);
        daily_limit := coalesce((p->>'max_daily_postage_cents')::integer, cfg.max_daily_postage_cents, 25000);
        IF box_limit NOT BETWEEN 100 AND 50000 OR daily_limit NOT BETWEEN box_limit AND 500000 THEN
            RAISE EXCEPTION 'Spending limits out of bounds (per-box 100..50000 cents, daily >= per-box up to 500000 cents)';
        END IF;
        UPDATE public.mp_shipping_carrier_config
        SET enabled = true,
            environment = 'production',
            production_policy_mode = 'ordinary_production',
            allowed_site_key = site,
            production_box_id = NULL,
            production_scope_expires_at = NULL,
            max_box_postage_cents = box_limit,
            max_daily_postage_cents = daily_limit,
            paused = false,
            pause_reason = NULL,
            policy_updated_at = clock_timestamp(),
            policy_updated_by = session_user
        WHERE singleton;
    ELSIF act = 'update_limits' THEN
        box_limit := coalesce((p->>'max_box_postage_cents')::integer, cfg.max_box_postage_cents);
        daily_limit := coalesce((p->>'max_daily_postage_cents')::integer, cfg.max_daily_postage_cents);
        IF box_limit NOT BETWEEN 100 AND 50000 OR daily_limit NOT BETWEEN box_limit AND 500000 THEN
            RAISE EXCEPTION 'Spending limits out of bounds';
        END IF;
        UPDATE public.mp_shipping_carrier_config
        SET max_box_postage_cents = box_limit,
            max_daily_postage_cents = daily_limit,
            policy_updated_at = clock_timestamp(),
            policy_updated_by = session_user
        WHERE singleton;
    ELSIF act = 'pause' THEN
        UPDATE public.mp_shipping_carrier_config
        SET paused = true,
            pause_reason = reason,
            policy_updated_at = clock_timestamp(),
            policy_updated_by = session_user
        WHERE singleton;
    ELSIF act = 'resume' THEN
        IF NOT cfg.enabled THEN
            RAISE EXCEPTION 'Enable shipping policy before resuming';
        END IF;
        UPDATE public.mp_shipping_carrier_config
        SET paused = false,
            pause_reason = NULL,
            policy_updated_at = clock_timestamp(),
            policy_updated_by = session_user
        WHERE singleton;
    ELSIF act = 'drain' THEN
        -- Clear pending unpurchased quote requests and approvals; preserve all purchased/in-flight evidence.
        UPDATE public.mp_shipping_boxes
        SET quote_requested = false, quote_claim_id = NULL, quote = NULL,
            postage = 'none', carrier_environment = 'unknown', approved_at = NULL, approved_by = NULL
        WHERE postage IN ('none', 'approved') AND (quote_requested OR quote_claim_id IS NOT NULL OR postage = 'approved');
        UPDATE public.mp_shipping_carrier_config
        SET enabled = false,
            paused = true,
            pause_reason = reason,
            production_box_id = NULL,
            production_scope_expires_at = NULL,
            heartbeat_at = NULL,
            policy_updated_at = clock_timestamp(),
            policy_updated_by = session_user
        WHERE singleton;
    END IF;

    INSERT INTO public.mp_shipping_carrier_policy_audit(action, actor, detail)
    VALUES (act, session_user, jsonb_strip_nulls(jsonb_build_object(
        'reason', reason, 'site_key', site, 'max_box_postage_cents', box_limit, 'max_daily_postage_cents', daily_limit
    )));

    SELECT * INTO cfg FROM public.mp_shipping_carrier_config WHERE singleton;
    SELECT count(*) INTO in_flight FROM public.mp_shipping_boxes
    WHERE carrier_environment = 'production' AND postage IN ('purchasing', 'uncertain', 'refund_pending');
    RETURN jsonb_build_object(
        'ok', true,
        'action', act,
        'enabled', cfg.enabled,
        'environment', cfg.environment,
        'policy_mode', cfg.production_policy_mode,
        'paused', cfg.paused,
        'max_box_postage_cents', cfg.max_box_postage_cents,
        'max_daily_postage_cents', cfg.max_daily_postage_cents,
        'carrier_recovery_required', in_flight > 0,
        'in_flight_recovery_count', in_flight
    );
END $$;
REVOKE ALL ON FUNCTION public.mp_shipping_carrier_policy(jsonb) FROM PUBLIC;

COMMIT;
