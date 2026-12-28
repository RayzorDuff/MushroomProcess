-- #127 / Release B: Permanent ordinary production USPS shipping policy.
-- Replaces mandatory per-box shell scope rotation with a server-side durable policy
-- supporting all eligible prepared confirmed shipments while retaining explicit quote
-- approval, spend limits, administrative pause/drain, and restored-host fail-closed safety.
BEGIN;
SET LOCAL lock_timeout='10s';
SELECT pg_advisory_xact_lock(520052);

DO $$
DECLARE
    constraint_name text;
BEGIN
    IF to_regprocedure('public.mp_shipping_carrier_scope(jsonb)') IS NULL THEN
        RAISE EXCEPTION 'Install 078_shipping_carrier_scope.sql before permanent shipping policy';
    END IF;
    ALTER TABLE public.mp_shipping_carrier_config
        ADD COLUMN IF NOT EXISTS production_policy_mode text NOT NULL DEFAULT 'single_box'
            CHECK (production_policy_mode IN ('single_box', 'ordinary_production')),
        ADD COLUMN IF NOT EXISTS allowed_site_key text,
        ADD COLUMN IF NOT EXISTS max_box_postage_cents integer NOT NULL DEFAULT 5000
            CHECK (max_box_postage_cents BETWEEN 100 AND 50000),
        ADD COLUMN IF NOT EXISTS max_daily_postage_cents integer NOT NULL DEFAULT 25000
            CHECK (max_daily_postage_cents BETWEEN 100 AND 500000),
        ADD COLUMN IF NOT EXISTS paused boolean NOT NULL DEFAULT false,
        ADD COLUMN IF NOT EXISTS pause_reason text,
        ADD COLUMN IF NOT EXISTS policy_updated_at timestamptz,
        ADD COLUMN IF NOT EXISTS policy_updated_by text;

    -- Replace legacy single-box CHECK constraint from 072 with mode-aware policy constraint.
    FOR constraint_name IN
        SELECT conname FROM pg_constraint
        WHERE conrelid = 'public.mp_shipping_carrier_config'::regclass
          AND contype = 'c'
          AND pg_get_constraintdef(oid) LIKE '%production_box_id%'
    LOOP
        EXECUTE format('ALTER TABLE public.mp_shipping_carrier_config DROP CONSTRAINT %I', constraint_name);
    END LOOP;

    ALTER TABLE public.mp_shipping_carrier_config
        ADD CONSTRAINT mp_shipping_carrier_config_policy_chk CHECK (
            NOT enabled OR (
                environment IS NOT NULL AND (
                    environment = 'tem'
                    OR (production_policy_mode = 'single_box' AND production_box_id IS NOT NULL)
                    OR (production_policy_mode = 'ordinary_production'
                        AND allowed_site_key IS NOT NULL
                        AND production_box_id IS NULL)
                )
            )
        );
END $$;

CREATE TABLE IF NOT EXISTS public.mp_shipping_carrier_policy_audit (
    id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    action text NOT NULL,
    actor text NOT NULL,
    detail jsonb NOT NULL,
    created_at timestamptz NOT NULL DEFAULT now()
);
REVOKE ALL ON TABLE public.mp_shipping_carrier_policy_audit FROM PUBLIC;

CREATE OR REPLACE FUNCTION public.mp_shipping_daily_production_spend_cents() RETURNS bigint
LANGUAGE sql STABLE SET search_path=pg_catalog,pg_temp AS $$
    WITH box_spend AS (
        SELECT coalesce(sum(round(coalesce(b.postage_amount, (b.quote->>'amount')::numeric) * 100))::bigint, 0) AS cents
        FROM public.mp_shipping_boxes b
        WHERE b.carrier_environment = 'production'
          AND b.postage IN ('purchasing', 'uncertain', 'purchased', 'cancel_requested', 'refund_pending', 'cancelled', 'refunded')
          AND coalesce(b.approved_at, b.created_at) >= date_trunc('day', now() AT TIME ZONE 'UTC') AT TIME ZONE 'UTC'
    ),
    refunds AS (
        SELECT coalesce(sum(round(c.amount * 100))::bigint, 0) AS cents
        FROM public.mp_shipping_cost_events c
        JOIN public.mp_shipping_boxes b ON b.id = c.box_id
        WHERE c.carrier_environment = 'production'
          AND c.kind = 'refund'
          AND coalesce(b.approved_at, b.created_at) >= date_trunc('day', now() AT TIME ZONE 'UTC') AT TIME ZONE 'UTC'
    )
    SELECT greatest(0::bigint, (SELECT cents FROM box_spend) - (SELECT cents FROM refunds));
$$;
REVOKE ALL ON FUNCTION public.mp_shipping_daily_production_spend_cents() FROM PUBLIC;

CREATE OR REPLACE FUNCTION public.mp_shipping_box_policy_allowed(
    b public.mp_shipping_boxes,
    c public.mp_shipping_carrier_config
) RETURNS boolean
LANGUAGE sql STABLE SET search_path=pg_catalog,pg_temp AS $$
    SELECT coalesce(
        c.enabled
        AND NOT c.paused
        AND (
            c.environment = 'tem'
            OR (
                c.environment = 'production'
                AND c.production_policy_mode = 'single_box'
                AND c.production_box_id = b.id
                AND coalesce(c.production_scope_expires_at > now(), true)
            )
            OR (
                c.environment = 'production'
                AND c.production_policy_mode = 'ordinary_production'
                AND b.provider = 'woocommerce'
                AND b.site_key = c.allowed_site_key
                AND b.method = 'shipping'
                AND b.preparation = 'ready'
                AND b.handover_at IS NULL
                AND EXISTS (SELECT FROM public.mp_shipping_box_units u WHERE u.box_id = b.id)
                AND EXISTS (
                    SELECT FROM public.mp_commerce_orders o
                    WHERE (o.provider, o.site_key, o.external_order_id) = (b.provider, b.site_key, b.external_order_id)
                      AND o.reservation_confirmed
                      AND o.status IN ('processing', 'completed')
                      AND o.snapshot->'refunds' = '[]'::jsonb
                )
            )
        ),
        false
    );
$$;
REVOKE ALL ON FUNCTION public.mp_shipping_box_policy_allowed(public.mp_shipping_boxes, public.mp_shipping_carrier_config) FROM PUBLIC;

CREATE OR REPLACE FUNCTION public.mp_shipping_carrier_enabled() RETURNS boolean
LANGUAGE sql STABLE SET search_path=pg_catalog,pg_temp AS $$
    SELECT EXISTS (
        SELECT FROM public.mp_shipping_carrier_config
        WHERE enabled
          AND NOT paused
          AND heartbeat_at > now() - interval '3 minutes'
          AND (
              environment <> 'production'
              OR production_policy_mode = 'ordinary_production'
              OR coalesce(production_scope_expires_at > now(), true)
          )
    );
$$;

CREATE OR REPLACE FUNCTION public.mp_shipping_guard_carrier_box() RETURNS trigger LANGUAGE plpgsql
SET search_path=pg_catalog,pg_temp AS $$
DECLARE
    cfg public.mp_shipping_carrier_config%ROWTYPE;
    quote_cents bigint;
BEGIN
    SELECT * INTO cfg FROM public.mp_shipping_carrier_config WHERE singleton;
    IF NEW.quote_requested AND NOT OLD.quote_requested THEN
        IF cfg.singleton IS NULL OR NOT public.mp_shipping_carrier_enabled()
           OR NOT public.mp_shipping_box_policy_allowed(NEW, cfg) THEN
            RAISE EXCEPTION 'Carrier quote worker is unavailable for this box';
        END IF;
    END IF;
    IF NEW.postage = 'approved' AND OLD.postage = 'none' THEN
        NEW.carrier_environment := NEW.quote->>'carrier_environment';
        IF NEW.carrier_environment IS NULL OR NEW.carrier_environment NOT IN ('tem', 'production')
           OR cfg.singleton IS NULL
           OR cfg.environment IS DISTINCT FROM NEW.carrier_environment
           OR NOT public.mp_shipping_carrier_enabled()
           OR NOT public.mp_shipping_box_policy_allowed(NEW, cfg) THEN
            RAISE EXCEPTION 'Fresh quote from the configured ready carrier worker required';
        END IF;
        IF NEW.carrier_environment = 'production' THEN
            quote_cents := round((NEW.quote->>'amount')::numeric * 100)::bigint;
            IF quote_cents > cfg.max_box_postage_cents THEN
                RAISE EXCEPTION 'Quoted postage exceeds configured per-package limit';
            END IF;
            IF public.mp_shipping_daily_production_spend_cents() + quote_cents > cfg.max_daily_postage_cents THEN
                RAISE EXCEPTION 'Quoted postage exceeds configured daily production spending limit';
            END IF;
        END IF;
    ELSIF NEW.postage = 'manual' AND OLD.postage = 'none' THEN
        NEW.carrier_environment := 'manual_actual';
    ELSIF NEW.carrier_environment IS DISTINCT FROM OLD.carrier_environment AND NOT
        (OLD.postage = 'approved' AND NEW.postage = 'none' AND NEW.carrier_environment = 'unknown') THEN
        RAISE EXCEPTION 'Carrier environment is immutable after the purchase claim';
    END IF;
    IF OLD.carrier_receipt IS NOT NULL AND
       (NEW.carrier_receipt, NEW.label_sha256, NEW.label_pdf, NEW.purchase_id, NEW.carrier_reference, NEW.tracking, NEW.postage_amount)
       IS DISTINCT FROM
       (OLD.carrier_receipt, OLD.label_sha256, OLD.label_pdf, OLD.purchase_id, OLD.carrier_reference, OLD.tracking, OLD.postage_amount) THEN
        RAISE EXCEPTION 'Saved carrier purchase evidence is immutable';
    END IF;
    IF OLD.handover_at IS NULL AND NEW.handover_at IS NOT NULL AND NEW.method = 'shipping'
       AND NOT ((NEW.postage = 'purchased' AND NEW.carrier_environment = 'production' AND NEW.carrier_receipt IS NOT NULL AND NEW.last_error IS NULL)
                OR (NEW.postage = 'manual' AND NEW.carrier_environment = 'manual_actual')) THEN
        RAISE EXCEPTION 'Production postage or evidenced manual postage required for handover';
    END IF;
    RETURN NEW;
END $$;

CREATE OR REPLACE FUNCTION public.mp_shipping_worker_scoped_impl(p jsonb) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER
SET search_path=pg_catalog,pg_temp AS $$
DECLARE
    b public.mp_shipping_boxes%ROWTYPE;
    act text := p->>'action';
    bytes bytea;
    q jsonb;
    env text := p->>'environment';
    cfg public.mp_shipping_carrier_config%ROWTYPE;
    quote_cents bigint;
BEGIN
    IF env IS NULL OR env NOT IN ('tem', 'production') THEN
        RAISE EXCEPTION 'Explicit carrier environment required';
    END IF;
    SELECT * INTO cfg FROM public.mp_shipping_carrier_config WHERE singleton;
    IF act IN ('next', 'heartbeat', 'quote') AND
       (cfg.enabled IS DISTINCT FROM true OR cfg.environment IS DISTINCT FROM env) THEN
        RAISE EXCEPTION 'Carrier worker disabled or environment mismatch';
    END IF;
    IF act = 'heartbeat' THEN
        UPDATE public.mp_shipping_carrier_config SET heartbeat_at = clock_timestamp()
        WHERE singleton AND enabled AND environment = env;
        RETURN jsonb_build_object('ok', true);
    END IF;
    IF act = 'next' THEN
        IF cfg.paused THEN
            -- While paused, do not claim new quotes or purchases, but still process pending cancellations.
            SELECT * INTO b FROM public.mp_shipping_boxes
            WHERE postage = 'cancel_requested' AND carrier_environment = env
            ORDER BY created_at FOR UPDATE SKIP LOCKED LIMIT 1;
        ELSE
            SELECT * INTO b FROM public.mp_shipping_boxes bx
            WHERE (
                (bx.quote_requested AND bx.postage = 'none' AND bx.preparation = 'ready' AND bx.method = 'shipping'
                 AND public.mp_shipping_box_policy_allowed(bx, cfg))
                OR (bx.postage = 'approved' AND bx.carrier_environment = env
                    AND public.mp_shipping_box_policy_allowed(bx, cfg))
                OR (bx.postage = 'cancel_requested' AND bx.carrier_environment = env)
            )
            ORDER BY bx.created_at FOR UPDATE SKIP LOCKED LIMIT 1;
        END IF;
        IF NOT FOUND THEN RETURN '{}'::jsonb; END IF;
        IF b.postage = 'approved' THEN
            PERFORM 1 FROM public.mp_commerce_orders o
            WHERE (o.provider, o.site_key, o.external_order_id) = (b.provider, b.site_key, b.external_order_id) FOR UPDATE;
            IF NOT EXISTS (
                SELECT 1 FROM public.mp_commerce_orders o
                WHERE (o.provider, o.site_key, o.external_order_id) = (b.provider, b.site_key, b.external_order_id)
                  AND o.reservation_confirmed AND o.status IN ('processing', 'completed')
                  AND o.snapshot->'refunds' = '[]'::jsonb
            ) THEN
                UPDATE public.mp_shipping_boxes SET postage = 'none', carrier_environment = 'unknown',
                    quote = NULL, last_error = 'Order changed; review required' WHERE id = b.id;
                RETURN '{}'::jsonb;
            END IF;
            IF b.preparation <> 'ready' OR b.method <> 'shipping' OR b.approved_at IS NULL
               OR b.quote->>'carrier_environment' IS DISTINCT FROM env
               OR (b.quote->>'version')::integer IS DISTINCT FROM b.version
               OR b.quote->>'service' IS DISTINCT FROM b.service
               OR b.quote->>'expires_at' IS NULL OR (b.quote->>'expires_at')::timestamptz <= now() THEN
                UPDATE public.mp_shipping_boxes SET postage = 'none', carrier_environment = 'unknown',
                    quote = NULL, last_error = 'Quote expired; quote and approve again' WHERE id = b.id;
                RETURN '{}'::jsonb;
            END IF;
            IF env = 'production' THEN
                quote_cents := round((b.quote->>'amount')::numeric * 100)::bigint;
                IF quote_cents > cfg.max_box_postage_cents THEN
                    UPDATE public.mp_shipping_boxes SET postage = 'none', carrier_environment = 'unknown',
                        last_error = 'Quoted postage exceeds configured per-package limit' WHERE id = b.id;
                    RETURN '{}'::jsonb;
                END IF;
                IF public.mp_shipping_daily_production_spend_cents() + quote_cents > cfg.max_daily_postage_cents THEN
                    UPDATE public.mp_shipping_boxes SET postage = 'none', carrier_environment = 'unknown',
                        last_error = 'Quoted postage exceeds configured daily production spending limit' WHERE id = b.id;
                    RETURN '{}'::jsonb;
                END IF;
            END IF;
            UPDATE public.mp_shipping_boxes SET postage = 'purchasing' WHERE id = b.id;
        ELSIF b.postage = 'cancel_requested' THEN
            UPDATE public.mp_shipping_boxes SET postage = 'refund_pending' WHERE id = b.id;
        ELSE
            UPDATE public.mp_shipping_boxes SET quote_requested = false, quote_claim_id = gen_random_uuid()
            WHERE id = b.id RETURNING * INTO b;
        END IF;
        RETURN to_jsonb(b) - 'label_pdf' - 'carrier_receipt';
    END IF;
    SELECT * INTO STRICT b FROM public.mp_shipping_boxes WHERE id = (p->>'id')::uuid FOR UPDATE;
    IF act = 'quote' AND env = 'production' AND NOT public.mp_shipping_box_policy_allowed(b, cfg) THEN
        RAISE EXCEPTION 'Production box is outside the authorized policy';
    END IF;
    IF (act NOT IN ('quote', 'error') OR b.postage <> 'none') AND b.carrier_environment IS DISTINCT FROM env THEN
        RAISE EXCEPTION 'Carrier operation environment mismatch';
    END IF;
    IF act <> 'inspect' AND p->>'purchase_id' IS DISTINCT FROM b.purchase_id::text THEN
        RAISE EXCEPTION 'Carrier operation identity mismatch';
    END IF;
    IF act = 'inspect' THEN
        RETURN to_jsonb(b) - 'label_pdf' - 'carrier_receipt';
    ELSIF act = 'quote' THEN
        IF b.postage <> 'none' OR b.version IS DISTINCT FROM (p->>'version')::int OR b.preparation <> 'ready'
           OR b.quote_requested OR b.quote_claim_id IS NULL
           OR p->>'quote_claim_id' IS DISTINCT FROM b.quote_claim_id::text THEN
            RAISE EXCEPTION 'Stale quote';
        END IF;
        q := p->'quote';
        IF coalesce(q->>'amount', '') !~ '^[0-9]+(\.[0-9]{1,2})?$' OR coalesce(q->>'id', '') = ''
           OR q->>'service' IS DISTINCT FROM b.service THEN
            RAISE EXCEPTION 'Invalid carrier quote';
        END IF;
        UPDATE public.mp_shipping_boxes
        SET quote = q || jsonb_build_object('version', b.version, 'carrier_environment', env,
                                            'expires_at', now() + interval '10 minutes'),
            quote_claim_id = NULL, last_error = NULL
        WHERE id = b.id;
    ELSIF act = 'purchased' THEN
        IF b.postage = 'purchased' AND p->>'purchase_id' = b.purchase_id::text AND p->>'tracking' = b.tracking
           AND (p->>'amount')::numeric = b.postage_amount AND p->>'carrier_reference' = b.carrier_reference
           AND p->'carrier_receipt' = b.carrier_receipt
           AND encode(public.digest(decode(p->>'pdf_base64', 'base64'), 'sha256'), 'hex') = b.label_sha256 THEN
            RETURN jsonb_build_object('ok', true, 'duplicate', true);
        END IF;
        IF b.postage NOT IN ('purchasing', 'uncertain') OR p->>'purchase_id' IS DISTINCT FROM b.purchase_id::text THEN
            RAISE EXCEPTION 'Purchase identity/state mismatch';
        END IF;
        bytes := decode(p->>'pdf_base64', 'base64');
        IF bytes IS NULL OR jsonb_typeof(p->'carrier_receipt') IS DISTINCT FROM 'object'
           OR p->'carrier_receipt'->>'trackingNumber' IS DISTINCT FROM p->>'tracking'
           OR (p->'carrier_receipt'->>'postage')::numeric IS DISTINCT FROM (p->>'amount')::numeric
           OR length(bytes) > 2097152 OR substring(bytes FROM 1 FOR 5) <> decode('255044462d', 'hex')
           OR coalesce(p->>'tracking', '') = '' OR coalesce(p->>'carrier_reference', '') = ''
           OR coalesce(p->>'amount', '') !~ '^[0-9]+(\.[0-9]{1,2})?$' THEN
            RAISE EXCEPTION 'Valid persisted PDF and carrier receipt required';
        END IF;
        UPDATE public.mp_shipping_boxes
        SET postage = 'purchased', carrier = 'USPS', tracking = p->>'tracking',
            carrier_reference = p->>'carrier_reference', postage_amount = (p->>'amount')::numeric,
            carrier_receipt = p->'carrier_receipt', label_pdf = bytes,
            label_sha256 = encode(public.digest(bytes, 'sha256'), 'hex'),
            last_error = CASE WHEN (p->>'amount')::numeric <> (b.quote->>'amount')::numeric
                              THEN 'Carrier charged a different amount; review before printing' ELSE NULL END
        WHERE id = b.id;
        INSERT INTO public.mp_shipping_cost_events(reference, box_id, kind, amount, carrier_reference)
        VALUES (b.purchase_id::text, b.id, 'postage', (p->>'amount')::numeric, p->>'carrier_reference')
        ON CONFLICT DO NOTHING;
    ELSIF act = 'cancelled' THEN
        IF b.postage = 'cancelled' AND p->>'status' = 'CANCELED' THEN
            RETURN jsonb_build_object('ok', true, 'duplicate', true);
        END IF;
        IF b.postage <> 'refund_pending' THEN RAISE EXCEPTION 'Cancellation not pending'; END IF;
        IF p->>'status' = 'CANCELED' THEN
            UPDATE public.mp_shipping_boxes SET postage = 'cancelled' WHERE id = b.id;
        ELSE
            UPDATE public.mp_shipping_boxes
            SET last_error = 'Refund pending carrier confirmation',
                refund_reference = coalesce(p->>'disputeId', refund_reference)
            WHERE id = b.id;
        END IF;
    ELSIF act = 'refund_confirmed' THEN
        IF b.postage NOT IN ('refund_pending', 'cancelled', 'refunded') OR coalesce(p->>'carrier_reference', '') = ''
           OR (p->>'amount')::numeric IS DISTINCT FROM b.postage_amount THEN
            RAISE EXCEPTION 'Confirmed full carrier refund evidence required';
        END IF;
        INSERT INTO public.mp_shipping_cost_events(reference, box_id, kind, amount, carrier_reference)
        VALUES (b.purchase_id::text || ':refund', b.id, 'refund', b.postage_amount, p->>'carrier_reference')
        ON CONFLICT DO NOTHING;
        UPDATE public.mp_shipping_boxes SET postage = 'refunded' WHERE id = b.id;
    ELSIF act = 'error' THEN
        IF b.postage = 'none' AND (b.quote_claim_id IS NULL OR p->>'quote_claim_id' IS DISTINCT FROM b.quote_claim_id::text) THEN
            RETURN jsonb_build_object('ok', true, 'stale', true);
        END IF;
        UPDATE public.mp_shipping_boxes
        SET last_error = CASE WHEN postage = 'purchased' THEN last_error ELSE left(p->>'error', 500) END,
            postage = CASE WHEN postage = 'purchasing' THEN 'uncertain' ELSE postage END
        WHERE id = b.id;
    ELSE
        RAISE EXCEPTION 'Unsupported worker action';
    END IF;
    INSERT INTO public.mp_shipping_audit(box_id, action, operator, detail)
    VALUES (b.id, act, 'carrier-worker', p - 'pdf_base64' - 'carrier_receipt');
    RETURN jsonb_build_object('ok', true);
END $$;

CREATE OR REPLACE FUNCTION public.mp_shipping_worker(p jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
DECLARE
    cfg public.mp_shipping_carrier_config%ROWTYPE;
BEGIN
    IF p->>'action' = 'next' THEN
        SELECT * INTO cfg FROM public.mp_shipping_carrier_config WHERE singleton FOR SHARE;
        IF p->>'environment' = 'production'
           AND cfg.production_policy_mode = 'single_box'
           AND cfg.production_scope_expires_at <= clock_timestamp() THEN
            RETURN '{}'::jsonb;
        END IF;
    END IF;
    RETURN public.mp_shipping_worker_scoped_impl(p);
END $$;

CREATE OR REPLACE FUNCTION public.mp_shipping_list(p jsonb) RETURNS jsonb LANGUAGE sql STABLE SECURITY DEFINER
SET search_path=pg_catalog,pg_temp AS $$
 SELECT jsonb_build_object(
   'carrier_enabled', public.mp_shipping_carrier_enabled(),
   'carrier_readiness', (
     SELECT jsonb_build_object(
       'environment', environment,
       'configured', enabled,
       'policy_mode', production_policy_mode,
       'allowed_site_key', allowed_site_key,
       'paused', paused,
       'pause_reason', pause_reason,
       'max_box_postage_cents', max_box_postage_cents,
       'max_daily_postage_cents', max_daily_postage_cents,
       'daily_spend_cents', public.mp_shipping_daily_production_spend_cents(),
       'worker_heartbeat_at', heartbeat_at
     )
     FROM public.mp_shipping_carrier_config WHERE singleton
   ),
   'assignments', (
     SELECT coalesce(jsonb_agg(to_jsonb(a) || public.mp_shipping_unit_display(a) || jsonb_build_object('box_id', u.box_id)), '[]')
     FROM public.mp_commerce_inventory_assignments a
     LEFT JOIN public.mp_shipping_box_units u
       ON (a.provider, a.site_key, a.reference) = (u.provider, u.site_key, u.assignment_reference)
     WHERE a.site_key = p->>'site_key' AND a.external_order_id = p->>'external_order_id' AND a.handoff_at IS NULL
   ),
   'boxes', coalesce(jsonb_agg(to_jsonb(b) - 'label_pdf' - 'label_sha256' - 'carrier_receipt' - 'quote_claim_id' ||
     jsonb_build_object(
       'carrier_scope_allowed', coalesce((SELECT public.mp_shipping_box_policy_allowed(b, c)
         FROM public.mp_shipping_carrier_config c WHERE c.singleton), false),
       'quote_processing', b.quote_claim_id IS NOT NULL AND b.postage = 'none'
         AND b.preparation = 'ready' AND NOT b.quote_requested AND b.last_error IS NULL,
       'carrier_artifact', b.label_pdf IS NOT NULL,
       'print_pending', EXISTS (
         SELECT FROM public.mp_shipping_print_jobs j JOIN public.print_queue q ON q.nocopk = j.queue_id
         WHERE j.box_id = b.id AND q.print_status IN ('Queued', 'Printing')
       ),
       'units', (
         SELECT coalesce(jsonb_agg(public.mp_shipping_unit_display(a) || jsonb_build_object('product_code', a.product_code)), '[]')
         FROM public.mp_shipping_box_units u
         JOIN public.mp_commerce_inventory_assignments a
           ON (a.provider, a.site_key, a.reference) = (u.provider, u.site_key, u.assignment_reference)
         WHERE u.box_id = b.id
       ),
       'internal_print', (
         SELECT jsonb_build_object('kind', f.kind, 'status', q.print_status)
         FROM public.mp_shipping_internal_labels f
         JOIN public.mp_shipping_print_jobs j ON j.artifact_id = f.id
         JOIN public.print_queue q ON q.nocopk = j.queue_id
         WHERE f.box_id = b.id ORDER BY j.queue_id DESC LIMIT 1
       ),
       'costs', (SELECT coalesce(jsonb_agg(to_jsonb(c)), '[]') FROM public.mp_shipping_cost_events c WHERE c.box_id = b.id),
       'audit', (SELECT coalesce(jsonb_agg(to_jsonb(a) ORDER BY a.id DESC), '[]') FROM public.mp_shipping_audit a WHERE a.box_id = b.id),
       'sync', (
         SELECT coalesce(jsonb_agg(to_jsonb(d)), '[]')
         FROM public.mp_shipping_box_units u
         JOIN public.mp_commerce_shipment_delivery d
           ON (u.provider, u.site_key, u.assignment_reference) = (d.provider, d.site_key, d.movement_reference)
         WHERE u.box_id = b.id
       )
     ) ORDER BY b.created_at DESC), '[]')
 )
 FROM public.mp_shipping_boxes b
 WHERE b.site_key = p->>'site_key'
   AND (coalesce(p->>'external_order_id', '') = '' OR b.external_order_id = p->>'external_order_id');
$$;

CREATE OR REPLACE FUNCTION public.mp_shipping_carrier_policy(p jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
DECLARE
    cfg public.mp_shipping_carrier_config%ROWTYPE;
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
    INSERT INTO public.mp_shipping_carrier_config(singleton, enabled)
    VALUES (true, false) ON CONFLICT (singleton) DO NOTHING;

    IF act = 'status' THEN
        SELECT * INTO cfg FROM public.mp_shipping_carrier_config WHERE singleton;
        SELECT count(*) INTO in_flight FROM public.mp_shipping_boxes
        WHERE carrier_environment = 'production' AND postage IN ('purchasing', 'uncertain', 'refund_pending');
        RETURN jsonb_build_object(
            'enabled', cfg.enabled,
            'environment', cfg.environment,
            'policy_mode', cfg.production_policy_mode,
            'allowed_site_key', cfg.allowed_site_key,
            'paused', cfg.paused,
            'pause_reason', cfg.pause_reason,
            'max_box_postage_cents', cfg.max_box_postage_cents,
            'max_daily_postage_cents', cfg.max_daily_postage_cents,
            'daily_spend_cents', public.mp_shipping_daily_production_spend_cents(),
            'heartbeat_at', cfg.heartbeat_at,
            'ready', public.mp_shipping_carrier_enabled(),
            'production_box_id', cfg.production_box_id,
            'in_flight_recovery_count', in_flight
        );
    END IF;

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

-- Preserve mp_shipping_carrier_scope compatibility by resetting policy_mode on arm.
CREATE OR REPLACE FUNCTION public.mp_shipping_carrier_scope(p jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
DECLARE cfg public.mp_shipping_carrier_config%ROWTYPE;
        box public.mp_shipping_boxes%ROWTYPE;
        action text := p->>'action';
        deadline timestamptz;
        reason text := nullif(btrim(p->>'reason'), '');
BEGIN
    IF action IS NULL OR action NOT IN ('status', 'arm', 'drain') THEN
        RAISE EXCEPTION 'Choose status, arm or drain';
    END IF;
    IF action <> 'status' AND (reason IS NULL OR length(reason) > 256) THEN
        RAISE EXCEPTION 'A reviewed scope or drain reference is required';
    END IF;
    IF action = 'status' THEN
        SELECT * INTO cfg FROM public.mp_shipping_carrier_config WHERE singleton;
        SELECT * INTO box FROM public.mp_shipping_boxes WHERE id = cfg.production_box_id;
        RETURN jsonb_build_object('scope', cfg.production_box_id, 'enabled', cfg.enabled,
            'environment', cfg.environment, 'policy_mode', cfg.production_policy_mode,
            'expires_at', cfg.production_scope_expires_at,
            'ready', public.mp_shipping_carrier_enabled(),
            'postage', box.postage);
    END IF;
    INSERT INTO public.mp_shipping_carrier_config(singleton, enabled)
        VALUES (true, false) ON CONFLICT (singleton) DO NOTHING;
    SELECT * INTO STRICT cfg FROM public.mp_shipping_carrier_config WHERE singleton FOR UPDATE;
    IF action = 'arm' THEN
        deadline := (p->>'expires_at')::timestamptz;
        IF cfg.enabled OR cfg.production_box_id IS NOT NULL OR deadline IS NULL
            OR deadline <= clock_timestamp() OR deadline > clock_timestamp() + interval '24 hours' THEN
            RAISE EXCEPTION 'Drain old scope and choose an expiry within 24 hours';
        END IF;
        SELECT * INTO STRICT box FROM public.mp_shipping_boxes WHERE id = (p->>'id')::uuid FOR UPDATE;
        IF (box.provider, box.site_key, box.external_order_id)
                IS DISTINCT FROM ('woocommerce'::text, 'danks.store'::text, p->>'order_id')
            OR box.method <> 'shipping' OR box.preparation <> 'ready' OR box.postage <> 'none'
            OR box.quote_requested OR box.quote_claim_id IS NOT NULL
            OR NOT EXISTS (
                SELECT FROM public.mp_commerce_orders o
                WHERE (o.provider,o.site_key,o.external_order_id)=(box.provider,box.site_key,box.external_order_id)
                  AND o.reservation_confirmed AND o.status IN ('processing','completed')
                  AND o.snapshot->'refunds' = '[]'::jsonb
            ) THEN
            RAISE EXCEPTION 'Current prepared confirmed Woo shipment without carrier work required';
        END IF;
        UPDATE public.mp_shipping_carrier_config SET enabled=true, environment='production',
            production_policy_mode='single_box', paused=false, pause_reason=NULL,
            production_box_id=box.id, heartbeat_at=NULL, production_scope_expires_at=deadline WHERE singleton;
    ELSE
        IF cfg.environment IS DISTINCT FROM 'production' OR cfg.production_box_id IS NULL
            OR cfg.production_box_id IS DISTINCT FROM (p->>'id')::uuid THEN
            RAISE EXCEPTION 'Drain requires the exact active production box';
        END IF;
        SELECT * INTO STRICT box FROM public.mp_shipping_boxes WHERE id = cfg.production_box_id FOR UPDATE;
        IF box.postage IN ('none', 'approved') THEN
            UPDATE public.mp_shipping_boxes SET quote_requested=false, quote_claim_id=NULL,
                quote=NULL, postage='none', carrier_environment='unknown',
                approved_at=NULL, approved_by=NULL WHERE id=box.id;
        END IF;
        UPDATE public.mp_shipping_carrier_config SET enabled=false, environment=NULL, production_box_id=NULL,
            heartbeat_at=NULL, production_scope_expires_at=NULL WHERE singleton;
    END IF;
    INSERT INTO public.mp_shipping_audit(box_id, action, operator, detail)
        VALUES (box.id, 'carrier_scope_' || action, session_user,
                jsonb_build_object('reason', reason, 'expires_at', deadline, 'postage_at_action', box.postage));
    RETURN jsonb_build_object('scope', box.id, 'enabled', action = 'arm',
        'expires_at', deadline, 'carrier_recovery_required', box.postage IN ('purchasing','uncertain','refund_pending'));
END $$;

COMMIT;
