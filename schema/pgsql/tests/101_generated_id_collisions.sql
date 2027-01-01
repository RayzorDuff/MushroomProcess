\set ON_ERROR_STOP on
-- Rows that share a day and a four-character suffix must all insert with unique IDs.
BEGIN;
DO $$
DECLARE r record; ids text[]; old_id text; kept text;
BEGIN
 FOR r IN SELECT * FROM (VALUES
   ('item_recipe_components','component_id','IRC-'), ('lot_recipe_components','lot_recipe_component_id','LRC-'),
   ('sterilization_runs','steri_run_id','RUN-'), ('lots','lot_id','LOT-'), ('events','event_id','EVENT-'),
   ('print_queue','print_id','PRINT-'), ('products','product_id','PROD-')) AS t(tbl, col, prefix)
 LOOP
  -- One statement, five rows: the shape that failed in CI.
  EXECUTE format($q$WITH added AS (INSERT INTO public.%I(nocouuid, nc_created_at)
    SELECT (lpad(to_hex(n), 8, '0') || '-0000-4000-8000-00000000c101')::uuid, '2099-02-03T12:00:00' FROM generate_series(1, 5) n
    RETURNING nocopk, %I AS id) SELECT array_agg(id ORDER BY nocopk) FROM added$q$, r.tbl, r.col) INTO ids;
  IF (SELECT count(DISTINCT i) FROM unnest(ids) i) <> 5 THEN RAISE EXCEPTION '% IDs not unique: %', r.tbl, ids; END IF;
  IF ids[1] <> r.prefix || '990203-c101' THEN RAISE EXCEPTION '% short form changed: %', r.tbl, ids[1]; END IF;
  IF EXISTS (SELECT 1 FROM unnest(ids[2:]) i WHERE i !~ ('^' || r.prefix || '990203-c101-[0-9]+$')) THEN
   RAISE EXCEPTION '% collision form unexpected: %', r.tbl, ids; END IF;
  -- An update never changes an assigned ID, including the original of a collision.
  EXECUTE format('UPDATE public.%I SET nc_created_at = nc_created_at WHERE %I = $1 RETURNING %I', r.tbl, r.col, r.col)
   INTO kept USING ids[1];
  IF kept IS DISTINCT FROM ids[1] THEN RAISE EXCEPTION '% ID changed on update', r.tbl; END IF;
  -- An explicitly supplied ID is kept.
  EXECUTE format('INSERT INTO public.%I(%I) VALUES ($1) RETURNING %I', r.tbl, r.col, r.col)
   INTO old_id USING r.prefix || 'EXPLICIT-101';
  IF old_id <> r.prefix || 'EXPLICIT-101' THEN RAISE EXCEPTION '% explicit ID changed', r.tbl; END IF;
 END LOOP;
END $$;

DO $$
DECLARE subjects bigint[]; codes text[];
BEGIN
 WITH added AS (INSERT INTO public.personnel_review_subjects(nocouuid, nc_created_at, full_name)
  SELECT (lpad(to_hex(n), 8, '0') || '-0000-4000-8000-00000000c101')::uuid, '2099-02-03T12:00:00', '  Synthetic 101 ' || n
  FROM generate_series(1, 3) n RETURNING nocopk, subject_code)
 SELECT array_agg(nocopk ORDER BY nocopk), array_agg(subject_code ORDER BY nocopk) INTO subjects, codes FROM added;
 IF codes[1] <> 'SUBJ-990203-c101' OR (SELECT count(DISTINCT c) FROM unnest(codes) c) <> 3 THEN
  RAISE EXCEPTION 'Subject codes not unique: %', codes; END IF;
 IF NOT EXISTS (SELECT 1 FROM public.personnel_review_subjects WHERE nocopk = subjects[1] AND full_name = 'Synthetic 101 1') THEN
  RAISE EXCEPTION 'Subject name normalisation lost'; END IF;
END $$;

-- A writer that can insert but not read (the API role shape used for events) must
-- still get a unique ID, and nobody can call the helper directly.
CREATE ROLE mp_101_writer;
GRANT USAGE ON SCHEMA public TO mp_101_writer;
GRANT INSERT ON public.events TO mp_101_writer;
GRANT SELECT, INSERT, DELETE ON public._m2m_events_lots_lot_id, public._m2m_events_products_product_id TO mp_101_writer;
DO $$ BEGIN
 EXECUTE 'GRANT USAGE ON SEQUENCE ' || pg_get_serial_sequence('public.events', 'nocopk') || ' TO mp_101_writer';
END $$;
SET ROLE mp_101_writer;
INSERT INTO public.events(nocouuid, nc_created_at) VALUES ('00000009-0000-4000-8000-00000000c101', '2099-02-03T12:00:00');
DO $$ BEGIN
 BEGIN
  PERFORM public.mp_generated_business_id('public.events', 'event_id', 'EVENT-990203-c101', 1);
  RAISE EXCEPTION 'restricted writer reached the helper';
 EXCEPTION WHEN insufficient_privilege THEN NULL; END;
END $$;
RESET ROLE;
DO $$ BEGIN
 IF (SELECT count(*) FROM public.events WHERE event_id LIKE 'EVENT-990203-c101%') <> 6 THEN
  RAISE EXCEPTION 'restricted insert missing'; END IF;
END $$;
ROLLBACK;

-- Reapplying is a no-op, and a later generator change is not silently overwritten.
\ir ../migrations/archive/v1.5.0/101_generated_id_collisions.sql
