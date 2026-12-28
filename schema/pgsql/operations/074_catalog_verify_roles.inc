DO $$
DECLARE
  catalog_role pg_roles%ROWTYPE;
  expected record;
  fn_oid regprocedure;
  tax_fn regprocedure;
  vis_fn regprocedure;
  extra_fns oid[];
BEGIN
  FOR expected IN SELECT * FROM (VALUES
    ('mp_catalog_operator', 'public.mp_catalog_operator(jsonb)'),
    ('mp_catalog_worker',   'public.mp_catalog_worker(jsonb)')
  ) AS roles(name, fn_sig) LOOP
    SELECT * INTO STRICT catalog_role FROM pg_roles WHERE rolname = expected.name;
    IF catalog_role.rolsuper OR catalog_role.rolcreatedb OR catalog_role.rolcreaterole
       OR catalog_role.rolreplication OR catalog_role.rolbypassrls
       OR EXISTS (SELECT FROM pg_auth_members WHERE member = catalog_role.oid OR roleid = catalog_role.oid) THEN
      RAISE EXCEPTION 'Unexpected role attributes or membership for %', expected.name;
    END IF;

    fn_oid := expected.fn_sig::regprocedure;
    IF NOT has_function_privilege(catalog_role.oid, fn_oid, 'EXECUTE') THEN
      RAISE EXCEPTION 'Missing expected EXECUTE privilege for % on %', expected.name, expected.fn_sig;
    END IF;

    tax_fn := CASE WHEN expected.name = 'mp_catalog_operator'
      THEN to_regprocedure('public.mp_catalog_tax_status(bigint)')
      ELSE to_regprocedure('public.mp_catalog_tax_worker(jsonb)') END;
    IF tax_fn IS NOT NULL AND NOT has_function_privilege(catalog_role.oid, tax_fn, 'EXECUTE') THEN
      RAISE EXCEPTION 'Missing tax readback capability for %', expected.name;
    END IF;

    -- 094 catalog visibility: operator RPC for the operator, worker RPC for the worker.
    vis_fn := CASE WHEN expected.name = 'mp_catalog_operator'
      THEN to_regprocedure('public.mp_catalog_visibility(jsonb)')
      ELSE to_regprocedure('public.mp_catalog_visibility_worker(jsonb)') END;
    IF vis_fn IS NOT NULL AND NOT has_function_privilege(catalog_role.oid, vis_fn, 'EXECUTE') THEN
      RAISE EXCEPTION 'Missing catalog visibility capability for %', expected.name;
    END IF;

    -- 115/116 product families and liquid culture specifications: operator only.
    extra_fns := CASE WHEN expected.name = 'mp_catalog_operator' THEN array_remove(ARRAY[
      to_regprocedure('public.mp_product_family(jsonb)')::oid, to_regprocedure('public.mp_lc_admin(jsonb)')::oid], NULL)
      ELSE '{}'::oid[] END;

    IF has_schema_privilege(catalog_role.oid, 'public', 'CREATE') OR EXISTS (
      SELECT FROM pg_proc p
      WHERE p.prosecdef AND p.prorettype NOT IN ('trigger'::regtype, 'event_trigger'::regtype)
        AND has_schema_privilege(catalog_role.oid, p.pronamespace, 'USAGE')
        AND has_function_privilege(catalog_role.oid, p.oid, 'EXECUTE')
        AND p.oid IS DISTINCT FROM fn_oid
        AND p.oid IS DISTINCT FROM tax_fn
        AND p.oid IS DISTINCT FROM vis_fn
        AND p.oid <> ALL (extra_fns)
    ) THEN
      RAISE EXCEPTION 'Unexpected schema creation or privileged routine access for %', expected.name;
    END IF;

    IF EXISTS (
      SELECT FROM pg_class
      WHERE relnamespace = 'public'::regnamespace
        AND CASE
          WHEN relkind IN ('r', 'p', 'v', 'm', 'f') THEN
            has_table_privilege(catalog_role.oid, oid, 'SELECT, INSERT, UPDATE, DELETE, TRUNCATE, REFERENCES, TRIGGER')
            OR has_any_column_privilege(catalog_role.oid, oid, 'SELECT, INSERT, UPDATE, REFERENCES')
          WHEN relkind = 'S' THEN
            has_sequence_privilege(catalog_role.oid, oid, 'USAGE, SELECT, UPDATE')
          ELSE false
        END
    ) THEN
      RAISE EXCEPTION 'Unexpected direct relation privilege for %', expected.name;
    END IF;
  END LOOP;

  -- Confirm shipping roles (if provisioned) cannot execute catalog functions
  IF EXISTS (SELECT FROM pg_roles WHERE rolname = 'mp_shipping_operator') THEN
    IF has_function_privilege('mp_shipping_operator', 'public.mp_catalog_operator(jsonb)', 'EXECUTE')
       OR has_function_privilege('mp_shipping_operator', 'public.mp_catalog_worker(jsonb)', 'EXECUTE')
       OR (to_regprocedure('public.mp_catalog_visibility(jsonb)') IS NOT NULL
           AND (has_function_privilege('mp_shipping_operator', 'public.mp_catalog_visibility(jsonb)', 'EXECUTE')
                OR has_function_privilege('mp_shipping_operator', 'public.mp_catalog_visibility_worker(jsonb)', 'EXECUTE'))) THEN
      RAISE EXCEPTION 'Shipping operator must not have catalog privileges';
    END IF;
  END IF;
  IF EXISTS (SELECT FROM pg_roles WHERE rolname = 'mp_shipping_worker') THEN
    IF has_function_privilege('mp_shipping_worker', 'public.mp_catalog_operator(jsonb)', 'EXECUTE')
       OR has_function_privilege('mp_shipping_worker', 'public.mp_catalog_worker(jsonb)', 'EXECUTE')
       OR (to_regprocedure('public.mp_catalog_visibility(jsonb)') IS NOT NULL
           AND (has_function_privilege('mp_shipping_worker', 'public.mp_catalog_visibility(jsonb)', 'EXECUTE')
                OR has_function_privilege('mp_shipping_worker', 'public.mp_catalog_visibility_worker(jsonb)', 'EXECUTE'))) THEN
      RAISE EXCEPTION 'Shipping worker must not have catalog privileges';
    END IF;
  END IF;
END $$;
