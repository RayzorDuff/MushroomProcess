-- #166: USPS tracking persistence, provider-neutral carrier custody & delivery evidence,
-- non-regressive state transitions, historical reconciliation, and restricted tracking worker RPC.
-- Independent of postage purchase authority (mp_shipping_carrier_config.enabled/paused).
BEGIN;
SET LOCAL lock_timeout='10s';
SELECT pg_advisory_xact_lock(520052);

DO $$
BEGIN
    IF to_regprocedure('public.mp_shipping_carrier_policy(jsonb)') IS NULL THEN
        RAISE EXCEPTION 'Install 088_shipping_policy_readonly_and_roles.sql before 089_usps_tracking_and_custody.sql';
    END IF;
    IF to_regclass('public.mp_carrier_pickups') IS NULL THEN
        RAISE EXCEPTION 'Install 086_production_carrier_pickup.sql before 089_usps_tracking_and_custody.sql';
    END IF;
END $$;

ALTER TABLE public.mp_shipping_boxes
    ADD COLUMN IF NOT EXISTS handover_recorded_at timestamptz,
    ADD COLUMN IF NOT EXISTS handover_occurred_at timestamptz,
    ADD COLUMN IF NOT EXISTS handover_occurred_date date,
    ADD COLUMN IF NOT EXISTS handover_time_precision text
        CHECK (handover_time_precision IN ('exact', 'date_only', 'recorded_only')),
    ADD COLUMN IF NOT EXISTS handover_timezone text,
    ADD COLUMN IF NOT EXISTS handover_source text
        CHECK (handover_source IN ('manual_operator', 'usps_tracking')),
    ADD COLUMN IF NOT EXISTS handover_evidence_ref text,
    ADD COLUMN IF NOT EXISTS delivered_recorded_at timestamptz,
    ADD COLUMN IF NOT EXISTS delivered_occurred_at timestamptz,
    ADD COLUMN IF NOT EXISTS delivered_occurred_date date,
    ADD COLUMN IF NOT EXISTS delivered_time_precision text
        CHECK (delivered_time_precision IN ('exact', 'date_only', 'recorded_only')),
    ADD COLUMN IF NOT EXISTS delivered_timezone text,
    ADD COLUMN IF NOT EXISTS delivered_source text
        CHECK (delivered_source IN ('manual_operator', 'usps_tracking')),
    ADD COLUMN IF NOT EXISTS delivered_evidence_ref text,
    ADD COLUMN IF NOT EXISTS tracking_status text NOT NULL DEFAULT 'none'
        CHECK (tracking_status IN (
            'none', 'label_created', 'pre_advice', 'pickup_scheduled',
            'carrier_accepted', 'in_transit', 'out_for_delivery',
            'delivered', 'delivery_exception', 'return_to_sender', 'unknown'
        )),
    ADD COLUMN IF NOT EXISTS tracking_status_detail text,
    ADD COLUMN IF NOT EXISTS tracking_last_event_at timestamptz,
    ADD COLUMN IF NOT EXISTS tracking_last_event_date date,
    ADD COLUMN IF NOT EXISTS tracking_last_polled_at timestamptz,
    ADD COLUMN IF NOT EXISTS tracking_next_poll_at timestamptz,
    ADD COLUMN IF NOT EXISTS tracking_poll_attempts integer NOT NULL DEFAULT 0,
    ADD COLUMN IF NOT EXISTS tracking_last_error text,
    ADD COLUMN IF NOT EXISTS tracking_historical_reconciled boolean NOT NULL DEFAULT false;

-- Backfill provenance for already-confirmed manual handovers/deliveries without
-- modifying existing handover_at, delivered_at, or operator delivery_note evidence.
UPDATE public.mp_shipping_boxes
SET handover_recorded_at = coalesce(handover_recorded_at, handover_at),
    handover_source = coalesce(handover_source, 'manual_operator'),
    handover_time_precision = coalesce(handover_time_precision, 'recorded_only')
WHERE handover_at IS NOT NULL
  AND (handover_recorded_at IS NULL OR handover_source IS NULL OR handover_time_precision IS NULL);

UPDATE public.mp_shipping_boxes
SET delivered_recorded_at = coalesce(delivered_recorded_at, delivered_at),
    delivered_source = coalesce(delivered_source, 'manual_operator'),
    delivered_time_precision = coalesce(delivered_time_precision, 'recorded_only')
WHERE delivered_at IS NOT NULL
  AND (delivered_recorded_at IS NULL OR delivered_source IS NULL OR delivered_time_precision IS NULL);

CREATE TABLE IF NOT EXISTS public.mp_shipping_tracking_events (
    id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    box_id uuid NOT NULL REFERENCES public.mp_shipping_boxes,
    carrier text NOT NULL,
    tracking_number text NOT NULL,
    carrier_event_id text NOT NULL,
    event_code text,
    event_type text,
    status_category text,
    normalized_status text NOT NULL CHECK (normalized_status IN (
        'label_created', 'pre_advice', 'pickup_scheduled',
        'carrier_accepted', 'in_transit', 'out_for_delivery',
        'delivered', 'delivery_exception', 'return_to_sender', 'unknown'
    )),
    occurred_at timestamptz,
    occurred_date date,
    time_precision text NOT NULL CHECK (time_precision IN ('exact', 'date_only', 'unknown')),
    event_timezone text,
    location text,
    source text NOT NULL CHECK (source IN (
        'usps_tracking_v3r2', 'usps_tracking_v3', 'usps_tracking_synthetic', 'manual_operator'
    )),
    recorded_at timestamptz NOT NULL DEFAULT now(),
    raw_summary jsonb NOT NULL DEFAULT '{}'::jsonb,
    UNIQUE (box_id, carrier_event_id)
);

CREATE INDEX IF NOT EXISTS mp_shipping_tracking_events_box_idx
    ON public.mp_shipping_tracking_events (box_id, coalesce(occurred_at, recorded_at) DESC, id DESC);

REVOKE ALL ON TABLE public.mp_shipping_tracking_events FROM PUBLIC;

CREATE OR REPLACE FUNCTION public.mp_shipping_tracking_rank(status text) RETURNS integer
LANGUAGE sql IMMUTABLE SET search_path=pg_catalog,pg_temp AS $$
    SELECT CASE status
        WHEN 'label_created' THEN 10
        WHEN 'pre_advice' THEN 15
        WHEN 'pickup_scheduled' THEN 20
        WHEN 'carrier_accepted' THEN 30
        WHEN 'in_transit' THEN 40
        WHEN 'out_for_delivery' THEN 50
        WHEN 'delivery_exception' THEN 55
        WHEN 'delivered' THEN 60
        WHEN 'return_to_sender' THEN 65
        ELSE 0
    END;
$$;
REVOKE ALL ON FUNCTION public.mp_shipping_tracking_rank(text) FROM PUBLIC;

CREATE OR REPLACE FUNCTION public.mp_shipping_tracking_url(carrier text, tracking_number text) RETURNS text
LANGUAGE sql IMMUTABLE SET search_path=pg_catalog,pg_temp AS $$
    SELECT CASE
        WHEN nullif(btrim(tracking_number), '') IS NULL THEN NULL
        WHEN upper(coalesce(carrier, 'USPS')) = 'USPS' THEN
            'https://tools.usps.com/go/TrackConfirmAction?tLabels=' || btrim(tracking_number)
        WHEN upper(coalesce(carrier, '')) = 'UPS' THEN
            'https://www.ups.com/track?tracknum=' || btrim(tracking_number)
        WHEN upper(coalesce(carrier, '')) = 'FEDEX' THEN
            'https://www.fedex.com/fedextrack/?trknbr=' || btrim(tracking_number)
        ELSE NULL
    END;
$$;
REVOKE ALL ON FUNCTION public.mp_shipping_tracking_url(text, text) FROM PUBLIC;

-- Restricted tracking worker RPC. Completely decoupled from postage purchase authority
-- (mp_shipping_carrier_config.enabled / paused does NOT block tracking retrieval).
CREATE OR REPLACE FUNCTION public.mp_shipping_tracking_worker(p jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
DECLARE
    act text := p->>'action';
    env text := p->>'environment';
    lim integer := least(greatest(coalesce((p->>'limit')::integer, 25), 1), 35);
    historical boolean := coalesce((p->>'historical_reconciliation')::boolean, false);
    suppress_woo_sync boolean := coalesce((p->>'suppress_woo_sync')::boolean, false);
    site text := nullif(btrim(p->>'site_key'), '');
    order_filter text[];
    box_filter uuid[];
    b public.mp_shipping_boxes%ROWTYPE;
    ev jsonb;
    ev_id text;
    ev_status text;
    ev_precision text;
    ev_occurred_at timestamptz;
    ev_occurred_date date;
    ev_tz text;
    ev_source text;
    inserted_count integer := 0;
    best_event public.mp_shipping_tracking_events%ROWTYPE;
    custody_event public.mp_shipping_tracking_events%ROWTYPE;
    delivered_event public.mp_shipping_tracking_events%ROWTYPE;
    has_best boolean := false;
    has_custody boolean := false;
    has_delivered boolean := false;
    next_status text;
    next_detail text;
    custody_established boolean := false;
    delivery_established boolean := false;
    preserved_manual_handover boolean := false;
    preserved_manual_delivery boolean := false;
    order_eligible boolean := false;
    effective_handover_at timestamptz;
    effective_delivered_at timestamptz;
    next_poll timestamptz;
    backoff_minutes integer;
BEGIN
    IF env IS NULL OR env NOT IN ('tem', 'production') THEN
        RAISE EXCEPTION 'Explicit carrier environment (tem or production) required';
    END IF;

    IF act = 'candidates' THEN
        IF p ? 'order_ids' AND jsonb_typeof(p->'order_ids') = 'array' THEN
            SELECT array_agg(value) INTO order_filter FROM jsonb_array_elements_text(p->'order_ids');
        END IF;
        IF p ? 'box_ids' AND jsonb_typeof(p->'box_ids') = 'array' THEN
            SELECT array_agg(value::uuid) INTO box_filter FROM jsonb_array_elements_text(p->'box_ids');
        END IF;

        RETURN jsonb_build_object(
            'environment', env,
            'candidates', coalesce((
                SELECT jsonb_agg(jsonb_build_object(
                    'id', bx.id,
                    'site_key', bx.site_key,
                    'external_order_id', bx.external_order_id,
                    'reference', bx.reference,
                    'carrier', bx.carrier,
                    'carrier_environment', bx.carrier_environment,
                    'tracking', bx.tracking,
                    'postage', bx.postage,
                    'print_state', bx.print_state,
                    'mailing_date', bx.details->>'mailing_date',
                    'destination_zip', left(coalesce(bx.details->'to_address'->>'ZIPCode', ''), 5),
                    'handover_at', bx.handover_at,
                    'delivered_at', bx.delivered_at,
                    'tracking_status', bx.tracking_status
                ) ORDER BY coalesce(bx.tracking_last_polled_at, '1970-01-01'::timestamptz), bx.created_at)
                FROM (
                    SELECT b0.*
                    FROM public.mp_shipping_boxes b0
                    WHERE b0.method = 'shipping'
                      AND upper(coalesce(b0.carrier, '')) = 'USPS'
                      AND nullif(btrim(b0.tracking), '') IS NOT NULL
                      AND b0.postage IN ('purchased', 'manual')
                      AND (
                          (env = 'production' AND b0.carrier_environment IN ('production', 'manual_actual'))
                          OR (env = 'tem' AND b0.carrier_environment = 'tem')
                      )
                      AND (b0.postage = 'manual' OR b0.print_state = 'confirmed' OR b0.handover_at IS NOT NULL)
                      AND b0.last_error IS NULL
                      AND (site IS NULL OR b0.site_key = site)
                      AND (order_filter IS NULL OR b0.external_order_id = ANY(order_filter))
                      AND (box_filter IS NULL OR b0.id = ANY(box_filter))
                      AND (
                          historical
                          OR (
                              b0.delivered_at IS NULL
                              AND b0.tracking_status NOT IN ('delivered', 'return_to_sender')
                              AND (b0.tracking_next_poll_at IS NULL OR b0.tracking_next_poll_at <= now())
                          )
                      )
                    ORDER BY coalesce(b0.tracking_last_polled_at, '1970-01-01'::timestamptz), b0.created_at
                    LIMIT lim
                ) bx
            ), '[]'::jsonb)
        );
    END IF;

    PERFORM pg_advisory_xact_lock(520052);
    SELECT * INTO STRICT b FROM public.mp_shipping_boxes WHERE id = (p->>'box_id')::uuid FOR UPDATE;

    IF (env = 'production' AND b.carrier_environment NOT IN ('production', 'manual_actual'))
       OR (env = 'tem' AND b.carrier_environment IS DISTINCT FROM 'tem') THEN
        RAISE EXCEPTION 'Tracking environment mismatch for box % (carrier_environment=%)', b.id, b.carrier_environment;
    END IF;
    IF b.tracking IS DISTINCT FROM nullif(btrim(p->>'tracking_number'), '') THEN
        RAISE EXCEPTION 'Tracking number mismatch for box %', b.id;
    END IF;
    IF b.postage NOT IN ('purchased', 'manual') THEN
        RAISE EXCEPTION 'Only purchased or manual shipments can record carrier tracking';
    END IF;

    IF act = 'error' THEN
        backoff_minutes := least(360, 5 * (2 ^ least(b.tracking_poll_attempts, 6))::integer);
        UPDATE public.mp_shipping_boxes
        SET tracking_last_polled_at = now(),
            tracking_poll_attempts = tracking_poll_attempts + 1,
            tracking_last_error = left(coalesce(nullif(btrim(p->>'error'), ''), 'USPS tracking poll failed'), 500),
            tracking_next_poll_at = now() + make_interval(mins => backoff_minutes)
        WHERE id = b.id;
        INSERT INTO public.mp_shipping_audit(box_id, action, operator, detail)
        VALUES (b.id, 'tracking_error', 'usps-tracking-worker', jsonb_build_object(
            'environment', env,
            'error', left(coalesce(nullif(btrim(p->>'error'), ''), 'USPS tracking poll failed'), 500),
            'error_kind', p->>'error_kind',
            'attempts', b.tracking_poll_attempts + 1,
            'next_poll_minutes', backoff_minutes
        ));
        RETURN jsonb_build_object('ok', true, 'recorded_error', true, 'next_poll_minutes', backoff_minutes);
    END IF;

    IF act <> 'record' THEN
        RAISE EXCEPTION 'Unsupported tracking worker action: %', coalesce(act, '<null>');
    END IF;

    IF jsonb_typeof(p->'events') IS DISTINCT FROM 'array' THEN
        RAISE EXCEPTION 'Tracking events array required';
    END IF;

    ev_source := coalesce(nullif(btrim(p->>'source'), ''), 'usps_tracking_v3r2');
    IF ev_source NOT IN ('usps_tracking_v3r2', 'usps_tracking_v3', 'usps_tracking_synthetic') THEN
        RAISE EXCEPTION 'Invalid tracking event source: %', ev_source;
    END IF;

    FOR ev IN SELECT value FROM jsonb_array_elements(p->'events') LOOP
        ev_id := nullif(btrim(ev->>'carrier_event_id'), '');
        ev_status := nullif(btrim(ev->>'normalized_status'), '');
        ev_precision := coalesce(nullif(btrim(ev->>'time_precision'), ''), 'unknown');
        IF ev_id IS NULL OR ev_status IS NULL THEN
            RAISE EXCEPTION 'Each tracking event requires carrier_event_id and normalized_status';
        END IF;
        ev_occurred_at := CASE WHEN nullif(btrim(ev->>'occurred_at'), '') IS NOT NULL
                               THEN (ev->>'occurred_at')::timestamptz ELSE NULL END;
        ev_occurred_date := CASE WHEN nullif(btrim(ev->>'occurred_date'), '') IS NOT NULL
                                 THEN (ev->>'occurred_date')::date ELSE NULL END;
        ev_tz := nullif(btrim(ev->>'event_timezone'), '');

        INSERT INTO public.mp_shipping_tracking_events(
            box_id, carrier, tracking_number, carrier_event_id,
            event_code, event_type, status_category, normalized_status,
            occurred_at, occurred_date, time_precision, event_timezone,
            location, source, raw_summary
        )
        VALUES (
            b.id, coalesce(b.carrier, 'USPS'), b.tracking, ev_id,
            nullif(btrim(ev->>'event_code'), ''),
            nullif(btrim(ev->>'event_type'), ''),
            nullif(btrim(ev->>'status_category'), ''),
            ev_status,
            ev_occurred_at, ev_occurred_date, ev_precision, ev_tz,
            nullif(btrim(ev->>'location'), ''),
            ev_source,
            coalesce(ev->'raw_summary', '{}'::jsonb)
        )
        ON CONFLICT (box_id, carrier_event_id) DO NOTHING;
        IF FOUND THEN
            inserted_count := inserted_count + 1;
        END IF;
    END LOOP;

    -- Determine highest-ranked non-regressive status across all persisted events for this box.
    SELECT * INTO best_event
    FROM public.mp_shipping_tracking_events
    WHERE box_id = b.id
    ORDER BY public.mp_shipping_tracking_rank(normalized_status) DESC,
             coalesce(occurred_at, recorded_at) DESC,
             id DESC
    LIMIT 1;
    has_best := FOUND;

    -- Earliest physical carrier custody proof (never label_created, pre_advice, pickup_scheduled, or unknown).
    SELECT * INTO custody_event
    FROM public.mp_shipping_tracking_events
    WHERE box_id = b.id
      AND normalized_status IN ('carrier_accepted', 'in_transit', 'out_for_delivery', 'delivered')
    ORDER BY (normalized_status <> 'carrier_accepted'),
             coalesce(occurred_at, recorded_at) ASC,
             id ASC
    LIMIT 1;
    has_custody := FOUND;

    -- Earliest verified delivery proof.
    SELECT * INTO delivered_event
    FROM public.mp_shipping_tracking_events
    WHERE box_id = b.id
      AND normalized_status = 'delivered'
    ORDER BY coalesce(occurred_at, recorded_at) ASC, id ASC
    LIMIT 1;
    has_delivered := FOUND;

    next_status := b.tracking_status;
    next_detail := b.tracking_status_detail;
    IF has_best THEN
        IF public.mp_shipping_tracking_rank(best_event.normalized_status) > public.mp_shipping_tracking_rank(b.tracking_status)
           OR (public.mp_shipping_tracking_rank(best_event.normalized_status) = public.mp_shipping_tracking_rank(b.tracking_status)
               AND best_event.normalized_status = b.tracking_status) THEN
            next_status := best_event.normalized_status;
            next_detail := left(concat_ws(' · ',
                nullif(btrim(best_event.event_type), ''),
                nullif(btrim(best_event.location), '')
            ), 300);
        END IF;
    END IF;

    -- Establish carrier custody from actual USPS evidence without overwriting existing manual custody.
    IF has_custody THEN
        IF b.handover_at IS NOT NULL THEN
            preserved_manual_handover := (b.handover_source = 'manual_operator');
        ELSE
            SELECT EXISTS (
                SELECT 1
                FROM public.mp_commerce_orders o
                WHERE (o.provider, o.site_key, o.external_order_id) = (b.provider, b.site_key, b.external_order_id)
                  AND o.reservation_confirmed
                  AND o.status IN ('processing', 'completed')
                  AND o.snapshot->'refunds' = '[]'::jsonb
            ) AND EXISTS (
                SELECT 1 FROM public.mp_shipping_box_units u WHERE u.box_id = b.id
            ) AND (
                b.postage = 'manual' OR (b.postage = 'purchased' AND b.print_state = 'confirmed')
            ) INTO order_eligible;

            IF order_eligible THEN
                effective_handover_at := coalesce(custody_event.occurred_at, now());
                UPDATE public.mp_shipping_boxes
                SET handover_at = effective_handover_at,
                    handover_recorded_at = now(),
                    handover_occurred_at = custody_event.occurred_at,
                    handover_occurred_date = custody_event.occurred_date,
                    handover_time_precision = CASE
                        WHEN custody_event.time_precision IN ('exact', 'date_only') THEN custody_event.time_precision
                        ELSE 'recorded_only'
                    END,
                    handover_timezone = custody_event.event_timezone,
                    handover_source = 'usps_tracking',
                    handover_evidence_ref = custody_event.carrier_event_id,
                    delivery_note = coalesce(
                        nullif(btrim(delivery_note), ''),
                        left(concat_ws(' · ',
                            'USPS tracking custody',
                            coalesce(custody_event.event_type, custody_event.normalized_status),
                            custody_event.location
                        ), 300)
                    ),
                    tracking_historical_reconciled = tracking_historical_reconciled OR historical
                WHERE id = b.id
                RETURNING * INTO b;

                UPDATE public.mp_commerce_inventory_assignments assn
                SET handoff_at = coalesce(assn.handoff_at, effective_handover_at),
                    carrier = coalesce(assn.carrier, b.carrier),
                    tracking_number = coalesce(assn.tracking_number, b.tracking),
                    label_reference = coalesce(assn.label_reference, b.carrier_reference)
                FROM public.mp_shipping_box_units u
                WHERE u.box_id = b.id
                  AND (assn.provider, assn.site_key, assn.reference) = (u.provider, u.site_key, u.assignment_reference)
                  AND assn.handoff_at IS NULL;

                UPDATE public.mp_commerce_packages k
                SET method = b.method,
                    tracking = jsonb_build_object(
                        'carrier', b.carrier,
                        'service', b.service,
                        'tracking_number', b.tracking,
                        'label_status', b.postage,
                        'tracking_url', public.mp_shipping_tracking_url(b.carrier, b.tracking),
                        'historical_reconciliation', historical
                    )
                FROM public.mp_shipping_box_units u
                WHERE u.box_id = b.id
                  AND (k.provider, k.site_key, k.reference) = (u.provider, u.site_key, u.assignment_reference);

                INSERT INTO public.mp_commerce_shipment_delivery(provider, site_key, movement_reference, target)
                SELECT u.provider, u.site_key, u.assignment_reference, t.target
                FROM public.mp_shipping_box_units u
                CROSS JOIN (VALUES ('woo'), ('erp')) t(target)
                WHERE u.box_id = b.id
                  AND (NOT suppress_woo_sync OR t.target <> 'woo')
                ON CONFLICT DO NOTHING;

                custody_established := true;
            END IF;
        END IF;
    END IF;

    -- Establish delivery from verified USPS delivery scan without overwriting prior delivery evidence.
    IF has_delivered THEN
        IF b.delivered_at IS NOT NULL THEN
            preserved_manual_delivery := (b.delivered_source = 'manual_operator');
        ELSIF b.handover_at IS NOT NULL THEN
            effective_delivered_at := coalesce(delivered_event.occurred_at, now());
            UPDATE public.mp_shipping_boxes
            SET delivered_at = effective_delivered_at,
                delivered_recorded_at = now(),
                delivered_occurred_at = delivered_event.occurred_at,
                delivered_occurred_date = delivered_event.occurred_date,
                delivered_time_precision = CASE
                    WHEN delivered_event.time_precision IN ('exact', 'date_only') THEN delivered_event.time_precision
                    ELSE 'recorded_only'
                END,
                delivered_timezone = delivered_event.event_timezone,
                delivered_source = 'usps_tracking',
                delivered_evidence_ref = delivered_event.carrier_event_id,
                delivery_note = coalesce(
                    nullif(btrim(delivery_note), ''),
                    left(concat_ws(' · ',
                        'USPS delivered',
                        delivered_event.event_type,
                        delivered_event.location
                    ), 300)
                ),
                tracking_historical_reconciled = tracking_historical_reconciled OR historical
            WHERE id = b.id
            RETURNING * INTO b;
            delivery_established := true;
        END IF;
    END IF;

    next_poll := CASE
        WHEN next_status IN ('delivered', 'return_to_sender') OR b.delivered_at IS NOT NULL THEN NULL
        WHEN next_status IN ('out_for_delivery', 'delivery_exception') THEN now() + interval '15 minutes'
        WHEN next_status IN ('carrier_accepted', 'in_transit') THEN now() + interval '30 minutes'
        ELSE now() + interval '15 minutes'
    END;

    UPDATE public.mp_shipping_boxes
    SET tracking_status = next_status,
        tracking_status_detail = coalesce(next_detail, tracking_status_detail),
        tracking_last_event_at = CASE
            WHEN has_best AND best_event.occurred_at IS NOT NULL
                 AND (tracking_last_event_at IS NULL OR best_event.occurred_at >= tracking_last_event_at)
            THEN best_event.occurred_at
            ELSE tracking_last_event_at
        END,
        tracking_last_event_date = CASE
            WHEN has_best AND best_event.occurred_date IS NOT NULL
                 AND (tracking_last_event_date IS NULL OR best_event.occurred_date >= tracking_last_event_date)
            THEN best_event.occurred_date
            ELSE tracking_last_event_date
        END,
        tracking_last_polled_at = now(),
        tracking_next_poll_at = next_poll,
        tracking_poll_attempts = 0,
        tracking_last_error = NULL,
        tracking_historical_reconciled = tracking_historical_reconciled OR (historical AND (custody_established OR delivery_established))
    WHERE id = b.id;

    IF inserted_count > 0 OR custody_established OR delivery_established OR next_status IS DISTINCT FROM b.tracking_status THEN
        INSERT INTO public.mp_shipping_audit(box_id, action, operator, detail)
        VALUES (b.id, 'tracking_update', 'usps-tracking-worker', jsonb_strip_nulls(jsonb_build_object(
            'environment', env,
            'source', ev_source,
            'events_inserted', inserted_count,
            'tracking_status', next_status,
            'custody_established', custody_established,
            'delivery_established', delivery_established,
            'preserved_manual_handover', CASE WHEN preserved_manual_handover THEN true ELSE NULL END,
            'preserved_manual_delivery', CASE WHEN preserved_manual_delivery THEN true ELSE NULL END,
            'historical_reconciliation', CASE WHEN historical THEN true ELSE NULL END
        )));
    END IF;

    RETURN jsonb_build_object(
        'ok', true,
        'box_id', b.id,
        'events_inserted', inserted_count,
        'tracking_status', next_status,
        'custody_established', custody_established,
        'delivery_established', delivery_established,
        'preserved_manual_handover', preserved_manual_handover,
        'preserved_manual_delivery', preserved_manual_delivery
    );
END $$;
REVOKE ALL ON FUNCTION public.mp_shipping_tracking_worker(jsonb) FROM PUBLIC;

DO $$
BEGIN
    IF EXISTS (SELECT FROM pg_roles WHERE rolname = 'mp_shipping_worker') THEN
        GRANT EXECUTE ON FUNCTION public.mp_shipping_tracking_worker(jsonb) TO mp_shipping_worker;
    END IF;
END $$;

COMMIT;
