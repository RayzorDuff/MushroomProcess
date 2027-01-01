-- Bounded carrier scope administration. Does not start or stop the host worker.
BEGIN;
ALTER TABLE public.mp_shipping_carrier_config ADD COLUMN production_scope_expires_at timestamptz;

CREATE OR REPLACE FUNCTION public.mp_shipping_carrier_enabled() RETURNS boolean
LANGUAGE sql STABLE SET search_path=pg_catalog,pg_temp AS $$
    SELECT EXISTS (
        SELECT FROM public.mp_shipping_carrier_config WHERE enabled
            AND heartbeat_at > now() - interval '3 minutes'
            AND (environment <> 'production' OR coalesce(production_scope_expires_at > now(), true))
    );
$$;

ALTER FUNCTION public.mp_shipping_worker(jsonb) RENAME TO mp_shipping_worker_scoped_impl;
CREATE FUNCTION public.mp_shipping_worker(p jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
DECLARE expires timestamptz;
BEGIN
    IF p->>'action' = 'next' THEN
        -- Serialize a new claim with the scope administrator. The existing
        -- callback must still be able to save a receipt after a drain.
        SELECT production_scope_expires_at INTO expires
        FROM public.mp_shipping_carrier_config WHERE singleton FOR SHARE;
        IF p->>'environment' = 'production' AND expires <= clock_timestamp() THEN
            RETURN '{}'::jsonb;
        END IF;
    END IF;
    RETURN public.mp_shipping_worker_scoped_impl(p);
END $$;

REVOKE ALL ON FUNCTION public.mp_shipping_worker(jsonb) FROM PUBLIC;
DO $$
DECLARE acl record;
BEGIN
    FOR acl IN
        SELECT a.grantee, a.is_grantable
        FROM pg_proc p
        CROSS JOIN LATERAL aclexplode(p.proacl) a
        WHERE p.oid = 'public.mp_shipping_worker_scoped_impl(jsonb)'::regprocedure
          AND a.privilege_type = 'EXECUTE' AND a.grantee <> p.proowner
    LOOP
        IF acl.grantee <> 0 THEN
            EXECUTE format('GRANT EXECUTE ON FUNCTION public.mp_shipping_worker(jsonb) TO %I%s',
                pg_get_userbyid(acl.grantee), CASE WHEN acl.is_grantable THEN ' WITH GRANT OPTION' ELSE '' END);
            EXECUTE format('REVOKE EXECUTE ON FUNCTION public.mp_shipping_worker_scoped_impl(jsonb) FROM %I',
                pg_get_userbyid(acl.grantee));
        END IF;
    END LOOP;
END $$;
REVOKE ALL ON FUNCTION public.mp_shipping_worker_scoped_impl(jsonb) FROM PUBLIC;

CREATE FUNCTION public.mp_shipping_carrier_scope(p jsonb) RETURNS jsonb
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
            'environment', cfg.environment, 'expires_at', cfg.production_scope_expires_at,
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
REVOKE ALL ON FUNCTION public.mp_shipping_carrier_scope(jsonb) FROM PUBLIC;
COMMIT;
