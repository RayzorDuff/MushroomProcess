-- Isolated regression test for 108_application_settings.sql (#91).
-- Synthetic fixtures only; rolls back all changes.
\set ON_ERROR_STOP on
BEGIN;

CREATE FUNCTION pg_temp.assert_fails(p_sql text, p_pattern text)
RETURNS void
LANGUAGE plpgsql
AS $$
BEGIN
  BEGIN
    EXECUTE p_sql;
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM NOT LIKE p_pattern THEN
      RAISE EXCEPTION 'Expected error matching "%", got "%"', p_pattern, SQLERRM;
    END IF;
    RETURN;
  END;
  RAISE EXCEPTION 'Expected failure matching "%", but statement succeeded: %', p_pattern, p_sql;
END;
$$;

DO $test_settings$
DECLARE
  v_admin_email text := 'settings.admin.synthetic@example.test';
  v_other_email text := 'operator.readonly.synthetic@example.test';
  v_subject_id bigint;
  v_res jsonb;
  v_list jsonb;
  v_hist jsonb;
  v_ver bigint;
  v_hist_count_before integer;
  v_hist_count_after integer;
BEGIN
  -- 1. Verify initial seeded settings exist across all required domains and types.
  IF (SELECT count(*) FROM public.application_settings) < 17 THEN
    RAISE EXCEPTION 'Expected at least 17 seeded application_settings rows';
  END IF;

  -- Verify all 6 QR context interfaces and all 5 forecasting settings are registered.
  IF (SELECT count(*) FROM public.application_settings WHERE setting_key IN (
    'system.cultivation_operating_timezone',
    'forecasting.enabled',
    'forecasting.colonization_min_observations',
    'forecasting.first_flush_min_observations',
    'forecasting.minimum_confidence_to_display',
    'forecasting.history_window_days',
    'qr_context.harvest',
    'qr_context.lots',
    'qr_context.products',
    'qr_context.inoculate',
    'qr_context.spawn_to_bulk',
    'qr_context.draw_syringes',
    'commerce.default_provider',
    'payments.default_processor',
    'printing.qr_resolver_base_url',
    'printing.default_label_width_in',
    'printing.default_label_height_in'
  )) <> 17 THEN
    RAISE EXCEPTION 'Missing one or more required seeded setting keys';
  END IF;

  -- Verify implemented vs prospective distinction.
  IF (SELECT implementation_status FROM public.application_settings WHERE setting_key = 'system.cultivation_operating_timezone') <> 'implemented' THEN
    RAISE EXCEPTION 'system.cultivation_operating_timezone must be marked implemented';
  END IF;
  -- Migration 121 (#90) implements the Forecasting group and re-registers those
  -- keys as implemented; every other group seeded here stays prospective until
  -- its own feature lands.
  IF (SELECT count(*) FROM public.application_settings
      WHERE setting_group IN ('QR Context', 'Commerce', 'Payments', 'Printing')
        AND implementation_status <> 'prospective') <> 0 THEN
    RAISE EXCEPTION 'Prospective settings must be explicitly marked prospective';
  END IF;
  IF (SELECT count(*) FROM public.application_settings
      WHERE setting_group = 'Forecasting'
        AND implementation_status <> CASE
              WHEN to_regprocedure('public.mp_forecast_duration(bigint,text,timestamp without time zone)') IS NULL
              THEN 'prospective' ELSE 'implemented' END) <> 0 THEN
    RAISE EXCEPTION 'Forecasting settings must follow whether migration 121 is installed';
  END IF;

  -- 2. Typed getters for existing settings and safe fallback for missing optional settings.
  IF public.mp_setting_get_boolean('forecasting.enabled', false) IS DISTINCT FROM true THEN
    RAISE EXCEPTION 'Unexpected forecasting.enabled value';
  END IF;
  IF public.mp_setting_get_integer('forecasting.colonization_min_observations', 99) IS DISTINCT FROM 1 THEN
    RAISE EXCEPTION 'Unexpected forecasting.colonization_min_observations value';
  END IF;
  IF public.mp_setting_get_numeric('printing.default_label_width_in', 0) IS DISTINCT FROM 4.0 THEN
    RAISE EXCEPTION 'Unexpected printing.default_label_width_in value';
  END IF;
  IF public.mp_setting_get_text('system.cultivation_operating_timezone', 'UTC') IS DISTINCT FROM 'America/Denver' THEN
    RAISE EXCEPTION 'Unexpected system.cultivation_operating_timezone value';
  END IF;
  IF public.mp_setting_get_json('qr_context.harvest', '{}'::jsonb) IS DISTINCT FROM '{"grouping_dimensions":["strain_id"]}'::jsonb THEN
    RAISE EXCEPTION 'Unexpected qr_context.harvest value';
  END IF;

  -- Missing optional settings safely return caller defaults (or NULL).
  IF public.mp_setting_get_boolean('optional.missing_bool', false) IS DISTINCT FROM false
     OR public.mp_setting_get_boolean('optional.missing_bool') IS NOT NULL
     OR public.mp_setting_get_integer('optional.missing_int', 42) IS DISTINCT FROM 42
     OR public.mp_setting_get_numeric('optional.missing_num', 12.5) IS DISTINCT FROM 12.5
     OR public.mp_setting_get_text('optional.missing_text', 'safe-default') IS DISTINCT FROM 'safe-default'
     OR public.mp_setting_get_json('optional.missing_json', '{"grouping_dimensions":["strain_id"]}'::jsonb)
        IS DISTINCT FROM '{"grouping_dimensions":["strain_id"]}'::jsonb THEN
    RAISE EXCEPTION 'Missing optional settings did not fall back safely';
  END IF;

  -- Wrong-type getter fails loudly.
  PERFORM pg_temp.assert_fails(
    $$SELECT public.mp_setting_get_boolean('forecasting.history_window_days', false)$$,
    '%has type integer, not boolean%'
  );
  PERFORM pg_temp.assert_fails(
    $$SELECT public.mp_setting_get_integer('printing.default_label_width_in', 4)$$,
    '%has type numeric, not integer%'
  );

  -- 3. Secret-key and malformed-key rejection at registration.
  PERFORM pg_temp.assert_fails(
    $$SELECT public.mp_setting_register('commerce.api_key', 'Commerce', 'Bad', 'Bad', 'text', '"x"'::jsonb)$$,
    '%Secret or credential keys are forbidden%'
  );
  PERFORM pg_temp.assert_fails(
    $$SELECT public.mp_setting_register('printing.nocodb_token', 'Printing', 'Bad', 'Bad', 'text', '"x"'::jsonb)$$,
    '%Secret or credential keys are forbidden%'
  );
  PERFORM pg_temp.assert_fails(
    $$SELECT public.mp_setting_register('payments.client_secret', 'Payments', 'Bad', 'Bad', 'text', '"x"'::jsonb)$$,
    '%Secret or credential keys are forbidden%'
  );
  PERFORM pg_temp.assert_fails(
    $$SELECT public.mp_setting_register('NotNamespaced', 'System', 'Bad', 'Bad', 'text', '"x"'::jsonb)$$,
    '%Invalid namespaced setting_key%'
  );

  -- 4. Authorization boundary: fail-closed by default, linked to personnel subject.
  INSERT INTO public.personnel_review_subjects (full_name, active, role_title, appsmith_email, appsmith_name, can_login)
  VALUES ('Synthetic Settings Admin', true, 'Administrator', v_admin_email, 'settingsadmin', true)
  RETURNING nocopk INTO v_subject_id;

  -- Unlisted operator (even with an active personnel subject) cannot write.
  IF public.mp_setting_has_permission(v_admin_email, 'settings.write') THEN
    RAISE EXCEPTION 'Unlisted operator should not have settings.write';
  END IF;
  PERFORM pg_temp.assert_fails(
    format($$SELECT public.mp_setting_set('forecasting.enabled', 'false'::jsonb, %L)$$, v_admin_email),
    '%not authorized to modify application settings%'
  );
  PERFORM pg_temp.assert_fails(
    format($$SELECT public.mp_setting_set('forecasting.enabled', 'false'::jsonb, %L)$$, v_other_email),
    '%not authorized to modify application settings%'
  );
  PERFORM pg_temp.assert_fails(
    $$SELECT public.mp_setting_set('forecasting.enabled', 'false'::jsonb, '')$$,
    '%authenticated operator identity is required%'
  );
  PERFORM pg_temp.assert_fails(
    $$SELECT public.mp_setting_set('forecasting.enabled', 'false'::jsonb, 'system')$$,
    '%not authorized to modify application settings%'
  );
  PERFORM pg_temp.assert_fails(
    $$SELECT public.mp_setting_grant_admin('system', 'test')$$,
    '%concrete operator identity%'
  );

  -- Grant settings.write explicitly via DB-owner helper.
  v_res := public.mp_setting_grant_admin('  Settings Admin <' || upper(v_admin_email) || '> ', 'dba-test', 'Synthetic test grant');
  IF (v_res->>'operator') <> v_admin_email OR (v_res->>'subject_id')::bigint IS DISTINCT FROM v_subject_id THEN
    RAISE EXCEPTION 'Unexpected grant result: %', v_res;
  END IF;
  IF NOT public.mp_setting_has_permission(v_admin_email, 'settings.write') THEN
    RAISE EXCEPTION 'Granted admin should have settings.write';
  END IF;

  -- Deactivating the linked personnel subject immediately revokes write access.
  UPDATE public.personnel_review_subjects SET active = false WHERE nocopk = v_subject_id;
  IF public.mp_setting_has_permission(v_admin_email, 'settings.write') THEN
    RAISE EXCEPTION 'Deactivated personnel subject must lose settings.write';
  END IF;
  PERFORM pg_temp.assert_fails(
    format($$SELECT public.mp_setting_set('forecasting.enabled', 'false'::jsonb, %L)$$, v_admin_email),
    '%not authorized to modify application settings%'
  );
  UPDATE public.personnel_review_subjects SET active = true WHERE nocopk = v_subject_id;

  -- 5. Read-only settings cannot be edited or reset even by an authorized admin.
  PERFORM pg_temp.assert_fails(
    format($$SELECT public.mp_setting_set('system.cultivation_operating_timezone', '"UTC"'::jsonb, %L)$$, v_admin_email),
    '%is read-only%'
  );
  PERFORM pg_temp.assert_fails(
    format($$SELECT public.mp_setting_reset('system.cultivation_operating_timezone', %L)$$, v_admin_email),
    '%is read-only%'
  );
  PERFORM pg_temp.assert_fails(
    format($$SELECT public.mp_setting_set('payments.default_processor', '"moov"'::jsonb, %L)$$, v_admin_email),
    '%is read-only%'
  );
  PERFORM pg_temp.assert_fails(
    format($$SELECT public.mp_setting_set('unknown.setting_key', 'true'::jsonb, %L)$$, v_admin_email),
    '%Unknown application setting%'
  );

  -- 6. Validation across every supported setting type.
  -- Boolean
  PERFORM pg_temp.assert_fails(
    format($$SELECT public.mp_setting_set('forecasting.enabled', '"true"'::jsonb, %L)$$, v_admin_email),
    '%Expected a boolean value%'
  );
  v_res := public.mp_setting_set('forecasting.enabled', 'false'::jsonb, v_admin_email, 'Disable during test');
  IF NOT (v_res->>'changed')::boolean OR public.mp_setting_get_boolean('forecasting.enabled') IS DISTINCT FROM false THEN
    RAISE EXCEPTION 'Boolean update failed: %', v_res;
  END IF;

  -- No-op update does not increment version or add history.
  SELECT count(*) INTO v_hist_count_before FROM public.application_setting_history WHERE setting_key = 'forecasting.enabled';
  v_res := public.mp_setting_set('forecasting.enabled', 'false'::jsonb, v_admin_email, 'No-op');
  SELECT count(*) INTO v_hist_count_after FROM public.application_setting_history WHERE setting_key = 'forecasting.enabled';
  IF (v_res->>'changed')::boolean OR v_hist_count_before <> v_hist_count_after THEN
    RAISE EXCEPTION 'No-op update should not change state or append history: %', v_res;
  END IF;

  -- Integer (type + min/max bounds)
  PERFORM pg_temp.assert_fails(
    format($$SELECT public.mp_setting_set('forecasting.minimum_confidence_to_display', '50.5'::jsonb, %L)$$, v_admin_email),
    '%Expected a whole integer value%'
  );
  PERFORM pg_temp.assert_fails(
    format($$SELECT public.mp_setting_set('forecasting.minimum_confidence_to_display', '"50"'::jsonb, %L)$$, v_admin_email),
    '%Expected a whole integer value%'
  );
  PERFORM pg_temp.assert_fails(
    format($$SELECT public.mp_setting_set('forecasting.minimum_confidence_to_display', '-1'::jsonb, %L)$$, v_admin_email),
    '%below the minimum allowed value%'
  );
  PERFORM pg_temp.assert_fails(
    format($$SELECT public.mp_setting_set('forecasting.minimum_confidence_to_display', '101'::jsonb, %L)$$, v_admin_email),
    '%exceeds the maximum allowed value%'
  );
  v_res := public.mp_setting_set('forecasting.minimum_confidence_to_display', '65'::jsonb, v_admin_email, 'Require 65%');
  IF public.mp_setting_get_integer('forecasting.minimum_confidence_to_display') <> 65 THEN
    RAISE EXCEPTION 'Integer update failed';
  END IF;

  -- Numeric (decimal + bounds)
  PERFORM pg_temp.assert_fails(
    format($$SELECT public.mp_setting_set('printing.default_label_width_in', '"4.25"'::jsonb, %L)$$, v_admin_email),
    '%Expected a numeric value%'
  );
  PERFORM pg_temp.assert_fails(
    format($$SELECT public.mp_setting_set('printing.default_label_width_in', '0.5'::jsonb, %L)$$, v_admin_email),
    '%below the minimum allowed value%'
  );
  PERFORM pg_temp.assert_fails(
    format($$SELECT public.mp_setting_set('printing.default_label_width_in', '12.0'::jsonb, %L)$$, v_admin_email),
    '%exceeds the maximum allowed value%'
  );
  v_res := public.mp_setting_set('printing.default_label_width_in', '4.25'::jsonb, v_admin_email, 'Slightly wider');
  IF public.mp_setting_get_numeric('printing.default_label_width_in') <> 4.25 THEN
    RAISE EXCEPTION 'Numeric update failed';
  END IF;

  -- Text with URL schema validation
  PERFORM pg_temp.assert_fails(
    format($$SELECT public.mp_setting_set('printing.qr_resolver_base_url', '""'::jsonb, %L)$$, v_admin_email),
    '%cannot be blank%'
  );
  PERFORM pg_temp.assert_fails(
    format($$SELECT public.mp_setting_set('printing.qr_resolver_base_url', '"javascript:alert(1)"'::jsonb, %L)$$, v_admin_email),
    '%URL must use an allowed scheme%'
  );
  PERFORM pg_temp.assert_fails(
    format($$SELECT public.mp_setting_set('printing.qr_resolver_base_url', '"https://user:pass@qr.example/r"'::jsonb, %L)$$, v_admin_email),
    '%embedded credentials%'
  );
  v_res := public.mp_setting_set('printing.qr_resolver_base_url', '"https://qr.staging.example/r"'::jsonb, v_admin_email, 'Staging URL test');
  IF public.mp_setting_get_text('printing.qr_resolver_base_url') <> 'https://qr.staging.example/r' THEN
    RAISE EXCEPTION 'Text update failed';
  END IF;

  -- Allowed values (select)
  PERFORM pg_temp.assert_fails(
    format($$SELECT public.mp_setting_set('commerce.default_provider', '"shopify"'::jsonb, %L)$$, v_admin_email),
    '%not in allowed_values%'
  );
  v_res := public.mp_setting_set('commerce.default_provider', '"ecwid"'::jsonb, v_admin_email, 'Test allowed select');
  IF public.mp_setting_get_text('commerce.default_provider') <> 'ecwid' THEN
    RAISE EXCEPTION 'Allowed values update failed';
  END IF;

  -- Structured JSON (QR Context allowlisted grouping dimensions)
  PERFORM pg_temp.assert_fails(
    format($$SELECT public.mp_setting_set('qr_context.harvest', '{"grouping_dimensions":["location_id"]}'::jsonb, %L)$$, v_admin_email),
    '%must include mandatory value "strain_id"%'
  );
  PERFORM pg_temp.assert_fails(
    format($$SELECT public.mp_setting_set('qr_context.harvest', '{"grouping_dimensions":["strain_id","rack"]}'::jsonb, %L)$$, v_admin_email),
    '%not in the allowlist%'
  );
  PERFORM pg_temp.assert_fails(
    format($$SELECT public.mp_setting_set('qr_context.harvest', '{"grouping_dimensions":["strain_id","strain_id"]}'::jsonb, %L)$$, v_admin_email),
    '%duplicate value%'
  );
  PERFORM pg_temp.assert_fails(
    format($$SELECT public.mp_setting_set('qr_context.harvest', '{"grouping_dimensions":["strain_id"],"sql":"1=1"}'::jsonb, %L)$$, v_admin_email),
    '%Unknown JSON property%'
  );
  v_res := public.mp_setting_set(
    'qr_context.harvest',
    '{"grouping_dimensions":["strain_id","location_id"]}'::jsonb,
    v_admin_email,
    'Group Harvest scan candidates by strain and room'
  );
  IF public.mp_setting_get_json('qr_context.harvest') <> '{"grouping_dimensions":["strain_id","location_id"]}'::jsonb THEN
    RAISE EXCEPTION 'Structured JSON update failed';
  END IF;

  -- 7. Optimistic concurrency check (stale expected_version rejected).
  SELECT version INTO v_ver FROM public.application_settings WHERE setting_key = 'forecasting.minimum_confidence_to_display';
  PERFORM pg_temp.assert_fails(
    format($$SELECT public.mp_setting_set('forecasting.minimum_confidence_to_display', '70'::jsonb, %L, 'stale', %s)$$, v_admin_email, v_ver - 1),
    '%modified concurrently%'
  );
  v_res := public.mp_settings_admin_action(jsonb_build_object(
    'action', 'set',
    'setting_key', 'forecasting.minimum_confidence_to_display',
    'value_json', 70,
    'operator', v_admin_email,
    'reason', 'Update with matching expected_version',
    'expected_version', v_ver
  ));
  IF NOT (v_res->>'changed')::boolean OR (v_res->>'version')::bigint <> v_ver + 1 THEN
    RAISE EXCEPTION 'Expected version update failed: %', v_res;
  END IF;

  -- 8. Idempotent re-registration preserves admin-selected value_json and version.
  SELECT version INTO v_ver FROM public.application_settings WHERE setting_key = 'forecasting.minimum_confidence_to_display';
  v_res := public.mp_setting_register(
    'forecasting.minimum_confidence_to_display',
    'Forecasting',
    'Minimum confidence to display (%)',
    'Updated description from later migration',
    'integer',
    '10'::jsonb,
    NULL, 0, 100, NULL, true, false, 40, 'implemented', 'migration 109'
  );
  IF (v_res->>'action') <> 'preserved'
     OR public.mp_setting_get_integer('forecasting.minimum_confidence_to_display') <> 70
     OR (SELECT default_value_json FROM public.application_settings WHERE setting_key = 'forecasting.minimum_confidence_to_display') <> '10'::jsonb
     OR (SELECT implementation_status FROM public.application_settings WHERE setting_key = 'forecasting.minimum_confidence_to_display') <> 'implemented'
     OR (SELECT version FROM public.application_settings WHERE setting_key = 'forecasting.minimum_confidence_to_display') <> v_ver THEN
    RAISE EXCEPTION 'Re-registration failed to preserve admin value or update metadata: %', v_res;
  END IF;

  -- Re-registration refuses incompatible value_type change.
  PERFORM pg_temp.assert_fails(
    $$SELECT public.mp_setting_register('forecasting.minimum_confidence_to_display', 'Forecasting', 'X', 'X', 'text', '"10"'::jsonb)$$,
    '%Cannot change value_type%'
  );

  -- 9. Reset-to-default restores default_value_json and records audit history.
  v_res := public.mp_settings_admin_action(jsonb_build_object(
    'action', 'reset',
    'setting_key', 'forecasting.minimum_confidence_to_display',
    'operator', v_admin_email,
    'reason', 'Restore updated default',
    'expected_version', v_ver
  ));
  IF NOT (v_res->>'reset')::boolean
     OR public.mp_setting_get_integer('forecasting.minimum_confidence_to_display') <> 10 THEN
    RAISE EXCEPTION 'Reset-to-default failed: %', v_res;
  END IF;

  -- Second reset is a safe no-op.
  v_res := public.mp_setting_reset('forecasting.minimum_confidence_to_display', v_admin_email);
  IF (v_res->>'changed')::boolean OR (v_res->>'reset')::boolean THEN
    RAISE EXCEPTION 'Second reset should be a no-op: %', v_res;
  END IF;

  -- 10. History audit trail & append-only enforcement.
  v_hist := public.mp_settings_admin_history('forecasting.minimum_confidence_to_display', 20);
  IF jsonb_array_length(v_hist->'history') < 4
     OR (v_hist->'history'->0->>'action') <> 'reset'
     OR (v_hist->'history'->0->>'changed_by') <> v_admin_email
     OR (v_hist->'history'->0->'old_value_json') <> '70'::jsonb
     OR (v_hist->'history'->0->'new_value_json') <> '10'::jsonb THEN
    RAISE EXCEPTION 'Unexpected history payload: %', v_hist;
  END IF;

  IF (SELECT changed_by_subject_id FROM public.application_setting_history
      WHERE setting_key = 'forecasting.minimum_confidence_to_display'
      ORDER BY history_id DESC LIMIT 1) IS DISTINCT FROM v_subject_id THEN
    RAISE EXCEPTION 'History changed_by_subject_id did not link to personnel_review_subjects';
  END IF;

  PERFORM pg_temp.assert_fails(
    $$UPDATE public.application_setting_history SET change_reason = 'tampered' WHERE history_id = (SELECT max(history_id) FROM public.application_setting_history)$$,
    '%append-only audit history%'
  );
  PERFORM pg_temp.assert_fails(
    $$DELETE FROM public.application_setting_history WHERE history_id = (SELECT max(history_id) FROM public.application_setting_history)$$,
    '%append-only audit history%'
  );

  -- 11. Admin list RPC reflects groups, operator permissions, and modified flag.
  v_list := public.mp_settings_admin_list(v_admin_email, 'QR Context', 'harvest');
  IF NOT (v_list->>'can_write')::boolean
     OR jsonb_array_length(v_list->'settings') <> 1
     OR NOT (v_list->'settings'->0->>'is_modified')::boolean THEN
    RAISE EXCEPTION 'Unexpected admin list payload: %', v_list;
  END IF;

  -- Revoke admin permission and verify write is blocked again.
  PERFORM public.mp_setting_revoke_admin(v_admin_email);
  v_list := public.mp_settings_admin_list(v_admin_email, NULL, NULL);
  IF (v_list->>'can_write')::boolean THEN
    RAISE EXCEPTION 'Revoked operator should have can_write=false';
  END IF;
  PERFORM pg_temp.assert_fails(
    format($$SELECT public.mp_setting_set('forecasting.enabled', 'true'::jsonb, %L)$$, v_admin_email),
    '%not authorized to modify application settings%'
  );
END
$test_settings$;

-- 12. Restricted PostgreSQL role isolation test (no direct table writes, no PUBLIC
-- SECURITY DEFINER leak, and least-privilege API grant behavior).
DO $test_role_isolation$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'mp_settings_test_unpriv') THEN
    CREATE ROLE mp_settings_test_unpriv NOLOGIN NOINHERIT;
  END IF;

  GRANT USAGE ON SCHEMA public TO mp_settings_test_unpriv;
  PERFORM public.mp_setting_grant_admin('role.admin.synthetic@example.test', 'dba-test', 'Role test');

  -- Before explicit API grants, an unprivileged role has zero access via PUBLIC.
  IF has_table_privilege('mp_settings_test_unpriv', 'public.application_settings', 'SELECT')
     OR has_table_privilege('mp_settings_test_unpriv', 'public.application_settings', 'UPDATE')
     OR has_table_privilege('mp_settings_test_unpriv', 'public.application_setting_history', 'INSERT')
     OR has_table_privilege('mp_settings_test_unpriv', 'public.mp_setting_administrators', 'INSERT') THEN
    RAISE EXCEPTION 'Unprivileged role must not have direct table privileges on settings tables';
  END IF;

  IF has_function_privilege('mp_settings_test_unpriv', 'public.mp_setting_get_text(text,text)', 'EXECUTE')
     OR has_function_privilege('mp_settings_test_unpriv', 'public.mp_setting_set(text,jsonb,text,text,bigint)', 'EXECUTE')
     OR has_function_privilege('mp_settings_test_unpriv', 'public.mp_settings_admin_action(jsonb)', 'EXECUTE')
     OR has_function_privilege('mp_settings_test_unpriv', 'public.mp_setting_grant_admin(text,text,text)', 'EXECUTE')
     OR has_function_privilege('mp_settings_test_unpriv', 'public.mp_setting_revoke_admin(text)', 'EXECUTE')
     OR has_function_privilege('mp_settings_test_unpriv', 'public.mp_setting_register(text,text,text,text,text,jsonb,jsonb,numeric,numeric,jsonb,boolean,boolean,integer,text,text)', 'EXECUTE') THEN
    RAISE EXCEPTION 'SECURITY DEFINER settings routines must not be executable via PUBLIC';
  END IF;

  -- Existing restricted service roles must never inherit settings privileges.
  IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'mp_shipping_operator')
     AND has_function_privilege('mp_shipping_operator', 'public.mp_settings_admin_action(jsonb)', 'EXECUTE') THEN
    RAISE EXCEPTION 'mp_shipping_operator must not inherit settings privileges';
  END IF;
  IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'mp_catalog_operator')
     AND has_function_privilege('mp_catalog_operator', 'public.mp_settings_admin_action(jsonb)', 'EXECUTE') THEN
    RAISE EXCEPTION 'mp_catalog_operator must not inherit settings privileges';
  END IF;
  IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'mp_stock_publisher')
     AND has_function_privilege('mp_stock_publisher', 'public.mp_settings_admin_action(jsonb)', 'EXECUTE') THEN
    RAISE EXCEPTION 'mp_stock_publisher must not inherit settings privileges';
  END IF;

  -- Apply the same least-privilege API grants as schema/pgsql/ops/settings_role_grants.sql.
  GRANT EXECUTE ON FUNCTION
    public.mp_setting_has_permission(text, text),
    public.mp_setting_get_boolean(text, boolean),
    public.mp_setting_get_integer(text, integer),
    public.mp_setting_get_numeric(text, numeric),
    public.mp_setting_get_text(text, text),
    public.mp_setting_get_json(text, jsonb),
    public.mp_setting_set(text, jsonb, text, text, bigint),
    public.mp_setting_reset(text, text, text, bigint),
    public.mp_settings_admin_list(text, text, text),
    public.mp_settings_admin_history(text, integer),
    public.mp_settings_admin_action(jsonb)
  TO mp_settings_test_unpriv;
END
$test_role_isolation$;

SET LOCAL ROLE mp_settings_test_unpriv;
DO $test_as_unpriv$
DECLARE
  v_res jsonb;
  v_blocked boolean := false;
BEGIN
  -- Can read via typed getters and admin list RPC.
  IF public.mp_setting_get_text('system.cultivation_operating_timezone', '') <> 'America/Denver' THEN
    RAISE EXCEPTION 'Unprivileged role getter failed';
  END IF;

  -- Unauthorized operator identity is still blocked at API boundary.
  BEGIN
    PERFORM public.mp_setting_set('forecasting.enabled', 'false'::jsonb, 'unauthorized@example.test');
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM LIKE '%not authorized to modify application settings%' THEN
      v_blocked := true;
    ELSE
      RAISE;
    END IF;
  END;
  IF NOT v_blocked THEN
    RAISE EXCEPTION 'Unauthorized operator was not blocked under restricted role';
  END IF;

  -- Direct table write is blocked by table privileges.
  v_blocked := false;
  BEGIN
    UPDATE public.application_settings SET value_json = 'false'::jsonb WHERE setting_key = 'forecasting.enabled';
  EXCEPTION WHEN insufficient_privilege THEN
    v_blocked := true;
  END;
  IF NOT v_blocked THEN
    RAISE EXCEPTION 'Direct table UPDATE was not blocked for restricted role';
  END IF;

  -- Authorized operator identity succeeds through SECURITY DEFINER API boundary
  -- (flips forecasting.enabled from false set in test 6 back to true).
  v_res := public.mp_setting_set('forecasting.enabled', 'true'::jsonb, 'role.admin.synthetic@example.test', 'Role API write');
  IF NOT (v_res->>'changed')::boolean OR public.mp_setting_get_boolean('forecasting.enabled', false) IS DISTINCT FROM true THEN
    RAISE EXCEPTION 'Authorized API write failed under unprivileged role: %', v_res;
  END IF;
END
$test_as_unpriv$;
RESET ROLE;

ROLLBACK;
