-- Keep generated business IDs unique when two rows share the same short suffix.
-- The generators in 001 and 021 build PREFIX-YYMMDD-<last four characters>, so one
-- day has only 65,536 values per table and a normal insert can fail its UNIQUE
-- constraint. Migration 062 corrected products only. Existing IDs never change and a
-- new ID keeps the short form unless that value is already in use.
BEGIN;
SET LOCAL lock_timeout = '10s';

CREATE TABLE IF NOT EXISTS public.mp_generated_id_101_backup (
  name text PRIMARY KEY, definition text NOT NULL, applied_definition text);
REVOKE ALL ON public.mp_generated_id_101_backup FROM PUBLIC;

DO $guard$
DECLARE r record; body text;
BEGIN
 FOR r IN SELECT * FROM (VALUES
  ('public.set_autogen_ids_item_recipe_components()', 'IRC-'),
  ('public.set_autogen_ids_lot_recipe_components()', 'LRC-'),
  ('public.set_autogen_ids_sterilization_runs()', 'RUN-'),
  ('public.set_autogen_ids_lots()', 'LOT-'),
  ('public.set_autogen_ids_events()', 'EVENT-'),
  ('public.set_autogen_ids_print_queue()', 'PRINT-'),
  ('public.set_autogen_ids_personnel_review_subjects()', 'SUBJ-'),
  ('public.set_autogen_ids_personnel_review_entries()', 'PRE-')
 ) AS g(name, prefix) LOOP
  IF to_regprocedure(r.name) IS NULL THEN
   RAISE EXCEPTION 'Install 001_tables.sql and 021_personnel_reviews.sql before 101: % is missing', r.name;
  END IF;
  SELECT prosrc INTO STRICT body FROM pg_proc WHERE oid = r.name::regprocedure;
  IF EXISTS (SELECT 1 FROM public.mp_generated_id_101_backup b WHERE b.name = r.name) THEN
   IF pg_get_functiondef(r.name::regprocedure) IS DISTINCT FROM
      (SELECT coalesce(b.applied_definition, b.definition) FROM public.mp_generated_id_101_backup b WHERE b.name = r.name) THEN
    RAISE EXCEPTION 'Later generated ID change requires review: %', r.name;
   END IF;
  ELSIF position(quote_literal(r.prefix) IN body) = 0 OR position('right(' IN body) = 0 THEN
   RAISE EXCEPTION 'Unknown installed ID generator requires review: %', r.name;
  ELSE
   INSERT INTO public.mp_generated_id_101_backup(name, definition)
   VALUES (r.name, pg_get_functiondef(r.name::regprocedure));
  END IF;
 END LOOP;
END $guard$;

-- Returns base, or base-<nocopk> when base is taken or may be about to be taken.
-- A concurrent uncommitted insert is invisible to the lookup, so a transaction that uses
-- the short form holds an advisory lock for it until commit. The lock is only tried,
-- never waited for: nearly every transaction writes events, and waiting here in
-- different table orders could deadlock. Hashing into 1024 slots per table bounds the
-- number of locks held by a bulk insert. Sharing a slot only lengthens an ID.
CREATE OR REPLACE FUNCTION public.mp_generated_business_id(
  p_table regclass, p_column name, p_base text, p_nocopk bigint) RETURNS text
LANGUAGE plpgsql VOLATILE SET search_path = pg_catalog, pg_temp AS $$
DECLARE candidate text := p_base; attempt integer := 0; taken boolean;
BEGIN
 taken := NOT pg_try_advisory_xact_lock(520101,
   hashtext(p_table::text || '.' || p_column) # (hashtext(p_base) & 1023));
 LOOP
  IF NOT taken THEN
   EXECUTE format('SELECT EXISTS (SELECT 1 FROM %s WHERE %I = $1 AND nocopk IS DISTINCT FROM $2)', p_table, p_column)
    INTO taken USING candidate, p_nocopk;
  END IF;
  IF NOT taken THEN RETURN candidate; END IF;
  IF p_nocopk IS NULL THEN RAISE EXCEPTION 'Primary identity required to generate a unique % for %', p_column, p_table; END IF;
  attempt := attempt + 1;
  IF attempt > 32 THEN RAISE EXCEPTION 'Generated % for % requires explicit review', p_column, p_table; END IF;
  candidate := p_base || '-' || p_nocopk::text || CASE WHEN attempt = 1 THEN '' ELSE '-' || attempt::text END;
  taken := false;
 END LOOP;
END $$;
REVOKE ALL ON FUNCTION public.mp_generated_business_id(regclass, name, text, bigint) FROM PUBLIC;

-- SECURITY DEFINER because restricted writers can insert (for example into events)
-- without permission to read the table. Trigger functions cannot be called directly.
CREATE OR REPLACE FUNCTION public.set_autogen_ids_item_recipe_components() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
BEGIN
 IF NEW.nocouuid IS NULL THEN NEW.nocouuid := gen_random_uuid(); END IF;
 IF NEW.nc_created_at IS NULL THEN NEW.nc_created_at := now(); END IF;
 IF TG_OP = 'UPDATE' THEN NEW.nc_updated_at := now(); END IF;
 IF NEW.component_id IS NULL OR NEW.component_id = '' THEN
  NEW.component_id := public.mp_generated_business_id('public.item_recipe_components', 'component_id',
    'IRC-' || to_char(NEW.nc_created_at::timestamp, 'YYMMDD') || '-' ||
    right(coalesce(nullif(NEW.airtable_id::text, ''), replace(NEW.nocouuid::text, '-', ''), NEW.nocopk::text), 4), NEW.nocopk);
 END IF;
 RETURN NEW;
END $$;

CREATE OR REPLACE FUNCTION public.set_autogen_ids_lot_recipe_components() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
BEGIN
 IF NEW.nocouuid IS NULL THEN NEW.nocouuid := gen_random_uuid(); END IF;
 IF NEW.nc_created_at IS NULL THEN NEW.nc_created_at := now(); END IF;
 IF TG_OP = 'UPDATE' THEN NEW.nc_updated_at := now(); END IF;
 IF NEW.lot_recipe_component_id IS NULL OR NEW.lot_recipe_component_id = '' THEN
  NEW.lot_recipe_component_id := public.mp_generated_business_id('public.lot_recipe_components', 'lot_recipe_component_id',
    'LRC-' || to_char(NEW.nc_created_at::timestamp, 'YYMMDD') || '-' ||
    right(coalesce(nullif(NEW.airtable_id::text, ''), replace(NEW.nocouuid::text, '-', ''), NEW.nocopk::text), 4), NEW.nocopk);
 END IF;
 RETURN NEW;
END $$;

CREATE OR REPLACE FUNCTION public.set_autogen_ids_sterilization_runs() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
BEGIN
 IF NEW.nocouuid IS NULL THEN NEW.nocouuid := gen_random_uuid(); END IF;
 IF NEW.nc_created_at IS NULL THEN NEW.nc_created_at := now(); END IF;
 IF TG_OP = 'UPDATE' THEN NEW.nc_updated_at := now(); END IF;
 IF NEW.steri_run_id IS NULL OR NEW.steri_run_id = '' THEN
  NEW.steri_run_id := public.mp_generated_business_id('public.sterilization_runs', 'steri_run_id',
    'RUN-' || to_char(NEW.nc_created_at::timestamp, 'YYMMDD') || '-' ||
    right(coalesce(nullif(NEW.airtable_id::text, ''), replace(NEW.nocouuid::text, '-', ''), NEW.nocopk::text), 4), NEW.nocopk);
 END IF;
 RETURN NEW;
END $$;

CREATE OR REPLACE FUNCTION public.set_autogen_ids_lots() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
BEGIN
 IF NEW.nocouuid IS NULL THEN NEW.nocouuid := gen_random_uuid(); END IF;
 IF NEW.nc_created_at IS NULL THEN NEW.nc_created_at := now(); END IF;
 IF TG_OP = 'UPDATE' THEN NEW.nc_updated_at := now(); END IF;
 IF NEW.lot_id IS NULL OR NEW.lot_id = '' THEN
  NEW.lot_id := public.mp_generated_business_id('public.lots', 'lot_id',
    'LOT-' || to_char(NEW.nc_created_at::timestamp, 'YYMMDD') || '-' ||
    right(coalesce(nullif(NEW.airtable_id::text, ''), replace(NEW.nocouuid::text, '-', ''), NEW.nocopk::text), 4), NEW.nocopk);
 END IF;
 RETURN NEW;
END $$;

CREATE OR REPLACE FUNCTION public.set_autogen_ids_events() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
BEGIN
 IF NEW.nocouuid IS NULL THEN NEW.nocouuid := gen_random_uuid(); END IF;
 IF NEW.nc_created_at IS NULL THEN NEW.nc_created_at := now(); END IF;
 IF TG_OP = 'UPDATE' THEN NEW.nc_updated_at := now(); END IF;
 IF NEW.event_id IS NULL OR NEW.event_id = '' THEN
  NEW.event_id := public.mp_generated_business_id('public.events', 'event_id',
    'EVENT-' || to_char(NEW.nc_created_at::timestamp, 'YYMMDD') || '-' ||
    right(coalesce(nullif(NEW.airtable_id::text, ''), replace(NEW.nocouuid::text, '-', ''), NEW.nocopk::text), 4), NEW.nocopk);
 END IF;
 RETURN NEW;
END $$;

CREATE OR REPLACE FUNCTION public.set_autogen_ids_print_queue() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
BEGIN
 IF NEW.nocouuid IS NULL THEN NEW.nocouuid := gen_random_uuid(); END IF;
 IF NEW.nc_created_at IS NULL THEN NEW.nc_created_at := now(); END IF;
 IF TG_OP = 'UPDATE' THEN NEW.nc_updated_at := now(); END IF;
 IF NEW.print_id IS NULL OR NEW.print_id = '' THEN
  NEW.print_id := public.mp_generated_business_id('public.print_queue', 'print_id',
    'PRINT-' || to_char(NEW.nc_created_at::timestamp, 'YYMMDD') || '-' ||
    right(coalesce(nullif(NEW.airtable_id::text, ''), replace(NEW.nocouuid::text, '-', ''), NEW.nocopk::text), 4), NEW.nocopk);
 END IF;
 RETURN NEW;
END $$;

CREATE OR REPLACE FUNCTION public.set_autogen_ids_personnel_review_subjects()
RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp
AS $$
BEGIN
  IF NEW.nocouuid IS NULL THEN
    NEW.nocouuid := gen_random_uuid();
  END IF;

  IF NEW.nc_created_at IS NULL THEN
    NEW.nc_created_at := now();
  END IF;

  NEW.nc_updated_at := now();

  IF NEW.subject_code IS NULL OR btrim(NEW.subject_code) = '' THEN
    NEW.subject_code := public.mp_generated_business_id('public.personnel_review_subjects', 'subject_code',
      'SUBJ-' || to_char(NEW.nc_created_at::timestamp, 'YYMMDD') || '-' ||
      right(coalesce(nullif(NEW.airtable_id::text, ''), replace(NEW.nocouuid::text, '-', ''), NEW.nocopk::text), 4), NEW.nocopk);
  END IF;

  IF NEW.appsmith_email IS NOT NULL THEN
    NEW.appsmith_email := lower(btrim(NEW.appsmith_email));
  END IF;

  IF NEW.appsmith_name IS NOT NULL THEN
    NEW.appsmith_name := btrim(NEW.appsmith_name);
  END IF;

  IF NEW.full_name IS NOT NULL THEN
    NEW.full_name := btrim(NEW.full_name);
  END IF;

  RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION public.set_autogen_ids_personnel_review_entries()
RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp
AS $$
BEGIN
  IF NEW.nocouuid IS NULL THEN
    NEW.nocouuid := gen_random_uuid();
  END IF;

  IF NEW.nc_created_at IS NULL THEN
    NEW.nc_created_at := now();
  END IF;

  NEW.nc_updated_at := now();

  IF NEW.entry_ts IS NULL THEN
    NEW.entry_ts := now();
  END IF;

  IF NEW.observed_on IS NULL THEN
    NEW.observed_on := CURRENT_DATE;
  END IF;

  IF NEW.entry_code IS NULL OR btrim(NEW.entry_code) = '' THEN
    NEW.entry_code := public.mp_generated_business_id('public.personnel_review_entries', 'entry_code',
      'PRE-' || to_char(NEW.nc_created_at::timestamp, 'YYMMDD') || '-' ||
      right(coalesce(nullif(NEW.airtable_id::text, ''), replace(NEW.nocouuid::text, '-', ''), NEW.nocopk::text), 4), NEW.nocopk);
  END IF;

  IF NEW.entered_by IS NOT NULL THEN
    NEW.entered_by := btrim(NEW.entered_by);
  END IF;

  RETURN NEW;
END;
$$;

UPDATE public.mp_generated_id_101_backup SET applied_definition = pg_get_functiondef(name::regprocedure);
COMMIT;
